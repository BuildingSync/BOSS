# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'rexml/document'
require 'fileutils'
require 'BOSS/buildingsync_reader/buildingsync_reader'
require 'BOSS/osw_arg_populator'
require 'BOSS/external_measure_repo_manager'
require 'BOSS/baseline_hvac_planner'

require 'openstudio/common_measures'
require 'openstudio/model_articulation'
require 'openstudio/ee_measures'

module BOSS
  class Boss
    # @param xml_file_path [String]
    # @param output_dir [String]
    # @param epw_file_path [String] if provided, full/path/to/my.epw
    # @param standard_to_be_used [String]
    # @param require_l200 [Boolean] raise instead of falling back to create_typical HVAC
    # @param allow_approximations [Boolean] allow HVAC records BOSS accepts by policy or as an
    #   approximation (logged at WARN); false keeps the mapping doc's blocking status for them
    class << self
    def write_baseline_osw(xml_file_path, output_dir, epw_file_path, standard_to_be_used, require_l200: false,
                           allow_approximations: true)
      # check file exists
      if !File.exist?(xml_file_path)
        message = "File '#{xml_file_path}' does not exist"
        OpenStudio.logFree(OpenStudio::Error, 'BOSS.write_baseline_osw', message)
        raise message
      end

      # open file and prepare to read it
      xml_data = File.read(xml_file_path)
      bsync_doc = REXML::Document.new(xml_data, ignore_whitespace_nodes: :all)
      bsync_reader = BOSS::BuildingSyncReader.new(bsync_doc, epw_file_path, standard_to_be_used)

      hvac_plan = plan_baseline_hvac(bsync_reader, allow_approximations:)
      if require_l200 && !hvac_plan.topology?
        message = "L200 HVAC topology required but the baseline would fall back: #{hvac_plan.messages.join(' ')}"
        OpenStudio.logFree(OpenStudio::Error, 'BOSS.write_baseline_osw', message)
        raise message
      end
      baseline_osw = build_baseline_osw(bsync_reader, hvac_plan:)

      # write to file
      workflow_dir = File.join(output_dir, 'baseline')
      FileUtils.mkdir_p(workflow_dir)
      osw_path = File.join(workflow_dir, 'in.osw')
      File.open(osw_path, 'w') do |file|
        file << JSON.pretty_generate(baseline_osw)
      end
      report = { status: hvac_plan.status, allow_approximations:,
                 hvac_steps: hvac_plan.steps.map { |step| step[:measure_dir_name] },
                 messages: hvac_plan.messages, notes: hvac_plan.note_entries }
      File.write(File.join(workflow_dir, 'hvac_mapping_report.json'), JSON.pretty_generate(report))
      osw_path
    end

    # @param osw_dir [String] path to osws
    def run_baseline_osw(osw_dir)
      # assert we have a baseline osm
      baseline_osw_path = File.join(osw_dir, 'baseline', 'in.osw')

      #  assert baseline exist
      if !File.file?(baseline_osw_path)
        error_message = (
          "this function requires #{baseline_osw_path}, which does not exist. "\
          "Create #{baseline_osw_path} with `write_baseline_osw` and try again."
        )
        OpenStudio.logFree(OpenStudio::Error, 'BOSS.Boss.run_baseline_osw', error_message)
        raise StandardError, "BOSS.Boss.run_baseline_osw: #{error_message}"
      end

      runner = OpenStudio::Extension::Runner.new(dirname = Dir.pwd, bundle_without = [], options = { run_simulations: true, verbose: false, num_parallel: 7, max_to_run: Float::INFINITY })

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
    # determine one (the reader returns its candidate list when no size band fits, and raises when
    # there is no OccupancyClassification). Planning stays total; create_bar reports the problem later.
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
      hvac_plan.steps.each { |step| OSWArgPopulator.populate_planned_hvac_step(baseline_osw, step) } if hvac_plan.topology?

      OSWArgPopulator::populate_set_lighting_loads_by_LPD_args(baseline_osw, bsync_reader)
      OSWArgPopulator::populate_set_electric_equipment_loads_by_epd_args(baseline_osw, bsync_reader)
      OSWArgPopulator::populate_replace_baseline_windows_args(baseline_osw, bsync_reader)

      OSWArgPopulator::populate_openstudio_results_args(baseline_osw, bsync_reader)

      # Gather extension-derived paths (typically gem-based measures/files) from ObjectSpace.
      OpenStudio::Extension.configure_osw(baseline_osw)

      # Force ordering: local BOSS measures, extension-discovered (gems), then external repos.
      manager = ExternalMeasureRepoManager.new
      local_measure_dirs = manager.local_measure_directories
      # Topology HVAC steps need buildingsync-measures-gem, which fallback baselines omit.
      # Raise if a repo the OSW needs is not installed: the workflow would fail when it runs.
      external_measure_dirs = manager.resolved_measure_directories(include_scenario_only: hvac_plan.topology?,
                                                                   require_installed: true)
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

        raise StandardError, "The detailed HVAC baseline needs measures that are not in measure_paths: #{missing.join(', ')}. " \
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
  end
end
