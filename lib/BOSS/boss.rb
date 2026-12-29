# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'rexml/document'
require 'fileutils'
require 'BOSS/baseline_error'
require 'BOSS/baseline_report'
require 'BOSS/buildingsync_reader/buildingsync_reader'
require 'BOSS/osw_arg_populator'
require 'BOSS/external_measure_repo_manager'
require 'BOSS/baseline_hvac_planner'

require 'openstudio/common_measures'
require 'openstudio/model_articulation'
require 'openstudio/ee_measures'

module BOSS
  class Boss
    # Parts require_detailed accepts: each must be built from the file's data, or the write fails.
    DETAILED_PARTS = ['hvac'].freeze
    # Parts BOSS can't build from the file's data yet. They are refused up front, and move to
    # DETAILED_PARTS as their measures land.
    NOT_YET_DETAILED_PARTS = ['lighting', 'plug_loads', 'windows', 'schedules', 'infiltration', 'envelope',
                              'service_hot_water'].freeze

    # Writes DIR/baseline/in.osw and DIR/baseline/baseline_report.json (BaselineReport), after
    # removing any earlier pair. If it fails after the option and output folder checks,
    # it writes only the report, with outcome 'failed', and raises: BaselineError for expected
    # failures, anything else as it was raised.
    # @param xml_file_path [String]
    # @param output_dir [String]
    # @param epw_file_path [String] if provided, full/path/to/my.epw
    # @param standard_to_be_used [String] 'ASHRAE90.1' or 'CaliforniaTitle24'
    # @param require_detailed [Array<String>] parts that must be built from the file's data (accepted
    #   today: 'hvac', which raises instead of falling back to create_typical HVAC); comma-separated
    #   values are split
    # @param allow_approximations [Boolean] allow HVAC records BOSS accepts by policy or as an
    #   approximation (logged at WARN); false keeps their blocking status
    # @yieldparam report [Hash] the written report (symbol keys), when a block is given
    # @return [String] the in.osw path
    class << self
    def write_baseline_osw(xml_file_path, output_dir, epw_file_path, standard_to_be_used, require_detailed: [],
                           allow_approximations: true)
      require_detailed = required_detailed_parts(require_detailed)
      if ![ASHRAE90_1, CA_TITLE24].include?(standard_to_be_used)
        raise BaselineError.new("Unknown standard '#{standard_to_be_used}'; use #{ASHRAE90_1} or #{CA_TITLE24}", stage: 'options')
      end

      osw_path = File.join(output_dir, 'baseline', 'in.osw')
      report_path = BaselineReport.path(output_dir)
      [output_dir, File.dirname(osw_path)].each do |dir|
        next if !File.exist?(dir) || File.directory?(dir)

        raise BaselineError.new("Output folder '#{dir}' is an existing file; give -o a folder", stage: 'options')
      end
      # Both are generated; an older pair would describe another input or other settings.
      FileUtils.rm_f([osw_path, report_path])

      input = BaselineReport.input_entry(xml_file_path)
      settings = { standard_version: standard_to_be_used, template: nil, epw_path: epw_file_path && File.expand_path(epw_file_path),
                   require_detailed:, allow_approximations: }
      hvac_plan = nil
      begin
        # check file exists
        raise BaselineError.new("File '#{xml_file_path}' does not exist", stage: 'input') if !File.exist?(xml_file_path)

        # open file and prepare to read it
        bsync_reader = begin
          bsync_doc = REXML::Document.new(File.read(xml_file_path), ignore_whitespace_nodes: :all)
          BOSS::BuildingSyncReader.new(bsync_doc, epw_file_path, standard_to_be_used)
        rescue StandardError => e
          raise BaselineError.new("Could not read '#{xml_file_path}' as a BuildingSync file: #{e.class}: #{e.message}", stage: 'input')
        end

        hvac_plan = plan_baseline_hvac(bsync_reader, allow_approximations:)
        # Planning has looked the template up already, so this doesn't raise.
        settings[:template] = BOSS.quietly { bsync_reader.get_standard_template }
        if require_detailed.include?('hvac') && !hvac_plan.topology?
          reasons = hvac_plan.messages.map { |message| "  - #{message}" }
          raise BaselineError.new('Detailed HVAC required (--require-detailed hvac), but the baseline would use create_typical HVAC ' \
                                  "because:\n#{reasons.join("\n")}", stage: 'hvac_plan')
        end
        baseline_osw = build_baseline_osw(bsync_reader, hvac_plan:)

        # write to file
        FileUtils.mkdir_p(File.dirname(osw_path))
        File.write(osw_path, JSON.pretty_generate(baseline_osw))
        # in.osw counts as written only with its report, so a report that can't be written fails the write.
        report = BaselineReport.build('written', input:, settings:, hvac_plan:)
        BaselineReport.write!(report_path, report)
      rescue StandardError => e
        FileUtils.rm_f(osw_path)
        written = BaselineReport.write(report_path, BaselineReport.build('failed', input:, settings:, hvac_plan:, error: e))
        e.report_path = written if e.is_a?(BaselineError)
        raise
      end
      yield report if block_given?
      osw_path
    end

    # Runs DIR/baseline/in.osw, only if DIR/baseline/baseline_report.json says the last
    # write_baseline_osw into DIR wrote it.
    # @param osw_dir [String] the output folder given to write_baseline_osw
    # @return [Array<String>] the runner's failure messages
    def run_baseline_osw(osw_dir)
      baseline_osw_path = runnable_baseline_osw(osw_dir)
      runner = OpenStudio::Extension::Runner.new(dirname = Dir.pwd, bundle_without = [], options = { run_simulations: true, verbose: false, num_parallel: 7, max_datapoints: Float::INFINITY })

      # run the baseline osm
      return runner.run_osws([baseline_osw_path])
    end

      private

    def plan_baseline_hvac(bsync_reader, allow_approximations: true)
      hvac_systems = bsync_reader.get_hvac_systems_xml
      # The create_bar and create_typical populate blocks log these lookups; keep them out of the log
      # here, so planning prints only its own block. The planner logs the building type and template.
      building_type, standards_template = BOSS.quietly do
        [baseline_building_type(bsync_reader), bsync_reader.get_standard_template]
      end
      BaselineHvacPlanner.new(allow_approximations:, building_type:)
                         .plan(hvac_systems, standards_template,
                               exclude_system_ids: BaselineHvacPlanner.proposed_system_ids(hvac_systems),
                               building: bsync_reader.building_xml)
    end

    # The standards building type create_typical gets as bldg_type_a, or nil when the file doesn't
    # determine one (the reader raises when there is no OccupancyClassification, or none that BOSS
    # supports). Planning stays total; create_bar reports the problem later.
    def baseline_building_type(bsync_reader)
      building_type = bsync_reader.get_building_type_and_bar_division_method&.first
      building_type.is_a?(String) ? building_type : nil
    rescue StandardError
      nil
    end

    # Returns a new, unsaved baseline OSW hash for the given reader.
    def build_baseline_osw(bsync_reader, hvac_plan: plan_baseline_hvac(bsync_reader))
      # start with an empty baseline workflow
      file = File.read(EMPTY_BASELINE_OSW_PATH)
      baseline_osw = JSON.parse(file, symbolize_names: true)

      # populate the baseline measures
      OSWArgPopulator::populate_set_run_period_args(baseline_osw, bsync_reader)
      OSWArgPopulator::populate_change_building_location_args(baseline_osw, bsync_reader)

      OSWArgPopulator::populate_create_bar_from_building_type_ratios_args(baseline_osw, bsync_reader)
      # The planner has logged the planning block: the fallback reasons and the notes are there.
      add_hvac_reason = hvac_plan.topology? ? 'HVAC from detailed records; see planning block' : 'fallback; see planning block'
      OSWArgPopulator::populate_create_typical_building_from_model_args(baseline_osw, bsync_reader,
                                                                        add_hvac: !hvac_plan.topology?, add_hvac_reason:)
      OSWArgPopulator::populate_set_infiltration_by_ach_args(baseline_osw, bsync_reader)
      hvac_plan.steps.each { |step| OSWArgPopulator.populate_planned_hvac_step(baseline_osw, step) } if hvac_plan.topology?

      OSWArgPopulator::populate_set_lighting_loads_by_LPD_args(baseline_osw, bsync_reader)
      OSWArgPopulator::populate_set_electric_equipment_loads_by_epd_args(baseline_osw, bsync_reader)
      OSWArgPopulator::populate_replace_baseline_windows_args(baseline_osw, bsync_reader)

      OSWArgPopulator::populate_modify_envelope_insulation(baseline_osw, bsync_reader)

      OSWArgPopulator::populate_openstudio_results_args(baseline_osw, bsync_reader)

      # Gather extension-derived paths (typically gem-based measures/files) from ObjectSpace.
      OpenStudio::Extension.configure_osw(baseline_osw)

      # Force ordering: local BOSS measures, extension-discovered (gems), then external repos.
      manager = ExternalMeasureRepoManager.new
      local_measure_dirs = manager.local_measure_directories
      # Every baseline lists every external repo. Raise if one is not installed: a workflow whose
      # measures are missing fails when it runs.
      external_measure_dirs = manager.resolved_measure_directories(require_installed: true)
      discovered_measure_dirs = baseline_osw[:measure_paths] || []

      discovered_nonlocal_nonexternal = discovered_measure_dirs.reject do |path|
        local_measure_dirs.include?(path) || external_measure_dirs.include?(path)
      end

      baseline_osw[:measure_paths] = ordered_unique(local_measure_dirs + discovered_nonlocal_nonexternal + external_measure_dirs)
      verify_topology_measures(hvac_plan, baseline_osw[:measure_paths]) if hvac_plan.topology?

      local_file_paths = local_measure_dirs.map { |path| measure_path_to_files_path(path) }
      external_file_paths = external_measure_dirs.map { |path| measure_path_to_files_path(path) }
      discovered_file_paths = baseline_osw[:file_paths] || []

      discovered_file_nonlocal_nonexternal = discovered_file_paths.reject do |path|
        local_file_paths.include?(path) || external_file_paths.include?(path)
      end

      baseline_osw[:file_paths] = ordered_unique(local_file_paths + discovered_file_nonlocal_nonexternal + external_file_paths)

      baseline_osw
    end

      def measure_path_to_files_path(measure_path)
        path = measure_path.to_s
        replaced = path.sub(%r{/measures/?$}, '/files')
        return replaced if replaced != path

        File.expand_path(File.join(path, '..', 'files'))
      end

      # An installed buildingsync-measures-gem can still be on a ref that lacks a planned measure
      # (for example an older branch), so check each topology step and the topology measure it
      # calls before writing an OSW that would fail at run time.
      def verify_topology_measures(hvac_plan, measure_paths)
        names = hvac_plan.steps.flat_map do |step|
          [step[:measure_dir_name], step.dig(:arguments, :topology_measure)]
        end.compact.uniq
        missing = names.reject do |name|
          measure_paths.any? { |path| File.file?(File.join(path, name, 'measure.xml')) }
        end
        return if missing.empty?

        raise MeasureRepoError, "The detailed HVAC baseline needs measures that are not in measure_paths: #{missing.join(', ')}. " \
                                'Run `bundle exec rake measures:install_external`, and check that the buildingsync-measures-gem ' \
                                "ref in #{EXTERNAL_MEASURE_REPOS_MANIFEST_PATH} includes them."
      end

      def ordered_unique(paths)
        (paths || []).each_with_object([]) do |path, acc|
          next if path.nil? || path.empty? || acc.include?(path)

          acc << path
        end
      end
    end

    # Splits comma-separated values and checks each part. write_baseline_osw calls it before it
    # reads the file or touches the output folder; the CLI calls it first too.
    # @param parts_given [Array<String>, String, nil] [] and nil require nothing
    # @return [Array<String>] the parts in lowercase, '-' read as '_', without duplicates
    # @raise [BaselineError] stage 'options', one line per refused part, or when values were given
    #   but name no part
    def self.required_detailed_parts(parts_given)
      parts = Array(parts_given).flat_map { |part| part.to_s.split(',') }.map(&:strip).reject(&:empty?)
      accepted = "(accepted: #{DETAILED_PARTS.join(', ')})"
      problems = parts.filter_map do |part|
        name = part.downcase.tr('-', '_')
        next if DETAILED_PARTS.include?(name)
        next "BOSS can't require #{name} from the file's data yet #{accepted}" if NOT_YET_DETAILED_PARTS.include?(name)

        message = "unknown part '#{part}' for --require-detailed #{accepted}"
        # A Thor array option takes every value after it, including a BUILDINGSYNC_FILE given there.
        message += "; if '#{part}' is BUILDINGSYNC_FILE, put it before --require-detailed" if File.file?(part)
        message
      end
      raise BaselineError.new(problems.uniq.join("\n"), stage: 'options') if !problems.empty?
      # Values that name no part (',' or '') most likely meant to require something.
      if parts.empty? && !Array(parts_given).empty?
        raise BaselineError.new("no part given for --require-detailed #{accepted}", stage: 'options')
      end

      parts.map { |part| part.downcase.tr('-', '_') }.uniq
    end

    # The checks run_baseline_osw makes before it runs anything; the CLI calls it first too.
    # @param osw_dir [String] the output folder given to write_baseline_osw
    # @return [String] the in.osw path
    # @raise [BaselineError] stage 'run' when there is no in.osw, or the report is missing or not 'written'
    def self.runnable_baseline_osw(osw_dir)
      baseline_osw_path = File.join(osw_dir, 'baseline', 'in.osw')
      report_path = BaselineReport.path(osw_dir)
      report = BaselineReport.read(report_path)

      #  assert baseline exist
      if (report.nil? || report['outcome'] == 'written') && !File.file?(baseline_osw_path)
        error_message = (
          "this function requires #{baseline_osw_path}, which does not exist. "\
          "Create #{baseline_osw_path} with `write_baseline_osw` and try again."
        )
        raise BaselineError.new("BOSS.Boss.run_baseline_osw: #{error_message}", stage: 'run')
      end
      BaselineReport.check_written(report, report_path)
      baseline_osw_path
    end
  end
end
