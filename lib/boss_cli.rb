# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'thor'
require 'BOSS/boss'
require 'BOSS/constants'

module BOSS
  class CLI < Thor
    # Usage errors, unknown options and BaselineError exit 1, so scripts and CI can trust the status.
    def self.exit_on_failure? = true

    # A mistyped or removed option is an error instead of being ignored.
    check_unknown_options!

    REQUIRE_DETAILED_FLAG = /\A--require[-_]detailed(=|\z)/

    # Before Thor parses the arguments: `COMMAND ... --help` (or -h) shows the command's help, since
    # Thor would otherwise stop at a missing -o or call --help unknown; and a repeated
    # --require-detailed is refused, since Thor would keep only the last one.
    def self.start(given_args = ARGV, config = {})
      args = given_args.take_while { |arg| arg != '--' }
      command = args.first.to_s.tr('-', '_')
      if all_commands.key?(command) && args.drop(1).intersect?(['-h', '--help'])
        given_args = ['help', command]
      elsif args.count { |arg| arg.match?(REQUIRE_DETAILED_FLAG) } > 1
        warn '--require-detailed was given more than once; list every part in one option (e.g. --require-detailed hvac,lighting)'
        exit 1
      end
      super(given_args, config)
    end

    desc 'write_baseline_osw BUILDINGSYNC_FILE', 'Write OSW'
    long_desc <<~DESC, wrap: false
      Writes DIR/baseline/in.osw and DIR/baseline/baseline_report.json for BUILDINGSYNC_FILE.
      Long options accept - or _ (--require-detailed = --require_detailed); each on/off flag
      also has a --no- form.

      Examples:
        $ boss write_baseline_osw my_buildingsync.xml -o ./output_dir -w ./specific_weather_file.epw

        Strict: fail unless the HVAC is built from the file's detailed records, with no approximations:
        $ boss write_baseline_osw my_buildingsync.xml -o ./output_dir \\
            --require-detailed hvac --no-allow-approximations
    DESC
    option :output_path, required: true, aliases: '-o', banner: 'DIR',
                         desc: 'folder to write into; BOSS writes DIR/baseline/in.osw and DIR/baseline/baseline_report.json'
    option :epw_path, aliases: '-w', banner: 'EPW', desc: 'path to weather file. If not given, one is derived from the BUILDINGSYNC_FILE.'
    option :standard_version, aliases: '-v', banner: 'VERSION', desc: 'building standard to use (eg ASHRAE90.1 or CaliforniaTitle24). Defaults to ASHRAE90.1'
    option :run, type: :boolean, default: false, aliases: '-r',
                 desc: 'also simulate the baseline after writing it (same as boss run_osw -o DIR)'
    option :require_detailed, type: :array, default: [], banner: 'PARTS',
                              desc: "Fail unless the listed parts are built from the file's data (accepted today: hvac). " \
                                    'Other parts may still use prototype values; see baseline/baseline_report.json. ' \
                                    'Give the option once, with every part (space- or comma-separated).'
    option :allow_approximations, type: :boolean, default: true,
                                  desc: 'accept HVAC records BOSS models by its own policy or approximately (such as heat or ' \
                                        'energy recovery through ComStock); each is logged as a warning and listed in ' \
                                        'baseline/baseline_report.json. --no-allow-approximations makes those records fall back ' \
                                        'to create_typical HVAC; add --require-detailed hvac to fail instead'
    # BUILDINGSYNC_FILE is optional here only so that a file swallowed by --require-detailed gets
    # the hint from Boss.required_detailed_parts instead of Thor's "called with no arguments".
    def write_baseline_osw(buildingsync_file = nil)
      output_path = options[:output_path]
      require_detailed = BOSS::Boss.required_detailed_parts(options[:require_detailed])
      if buildingsync_file.nil?
        raise Thor::Error, "ERROR: \"boss write_baseline_osw\" was called with no arguments\n" \
                           'Usage: "boss write_baseline_osw BUILDINGSYNC_FILE -o, --output-path=DIR"'
      end

      report = nil
      osw_path = BOSS::Boss.write_baseline_osw(buildingsync_file, output_path, options[:epw_path],
                                               options[:standard_version] || ASHRAE90_1,
                                               require_detailed:, allow_approximations: options[:allow_approximations]) do |written|
        report = written
      end
      puts "Baseline OSW written to: #{osw_path}"
      puts hvac_summary(report&.dig(:hvac))
      puts "Report: #{BOSS::BaselineReport.path(output_path)}"
      run_baseline(output_path) if options[:run]
    rescue BOSS::BaselineError => e
      fail_with(e)
    end

    desc 'run_osw', 'Run OSW'
    long_desc <<~DESC, wrap: false
      Simulates DIR/baseline/in.osw, which write_baseline_osw wrote, and prints the completed_status
      from DIR/baseline/out.osw. Refuses to run unless DIR/baseline/baseline_report.json says the
      last write succeeded. Exits 1 unless the simulation completed with Success.

      Example:
        $ boss run_osw -o ./output_dir
    DESC
    option :output_path, required: true, aliases: '-o', banner: 'DIR', desc: 'folder that write_baseline_osw wrote into'
    def run_osw
      run_baseline(options[:output_path])
    rescue BOSS::BaselineError => e
      fail_with(e)
    end

    no_commands do
      # One line on how the baseline HVAC was built, from the hvac entry of the report that
      # write_baseline_osw yields (symbol keys).
      def hvac_summary(hvac)
        return 'HVAC: not planned' if hvac.nil?

        if hvac[:status].to_s == 'topology'
          measures = hvac[:steps].filter_map { |step| step[:topology_measure] }.uniq
          warnings = hvac[:notes].count { |note| note[:level].to_s == 'warn' }
          notes = warnings.zero? ? '' : " (#{counted(warnings, 'warning note')})"
          "HVAC: detailed records -> #{measures.join(', ')}#{notes}"
        else
          "HVAC: create_typical fallback (#{counted(hvac[:messages].size, 'reason')})"
        end
      end

      def counted(count, noun) = "#{count} #{noun}#{'s' if count != 1}"

      # Runs the baseline and exits 1 unless this run's out.osw says Success.
      def run_baseline(output_path)
        workflow_dir = File.join(output_path, 'baseline')
        # Check first, so a refused run doesn't print "Running".
        puts "Running #{BOSS::Boss.runnable_baseline_osw(output_path)}"
        # An out.osw older than this run is from an earlier one; the runner doesn't remove it.
        started = Time.at(Time.now.to_i)
        failures = BOSS::Boss.run_baseline_osw(output_path)
        out_osw = File.join(workflow_dir, 'out.osw')
        status = completed_status(out_osw, started)
        if status == 'Success'
          puts "Simulation completed_status: Success (#{out_osw})"
          return
        end

        Array(failures).each { |failure| warn failure }
        warn(status ? "Simulation completed_status: #{status} (#{out_osw})" : "The simulation wrote no #{out_osw}")
        exit 1
      end

      def completed_status(out_osw, started)
        return nil if !File.file?(out_osw) || File.mtime(out_osw) < started

        JSON.parse(File.read(out_osw))['completed_status']
      rescue JSON::ParserError
        nil
      end

      def fail_with(error)
        warn error.message
        warn "See #{error.report_path}" if error.report_path
        exit 1
      end
    end
  end
end
