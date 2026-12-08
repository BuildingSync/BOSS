# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'digest'
require 'fileutils'
require 'BOSS/baseline_error'

module BOSS
  # DIR/baseline/baseline_report.json (fix plan D5): what Boss.write_baseline_osw built the baseline
  # from, or why it failed. Boss.run_baseline_osw runs in.osw only when the report says 'written'.
  #
  # Keys: report_version; outcome ('written' or 'failed'); failure {stage, message}, only when
  # failed; input {path, sha256}; settings {standard_version, template (when known), epw_path,
  # require_detailed, allow_approximations}; hvac {status, steps, messages, notes}, whenever
  # planning ran. D5's per-part "components" key will go after hvac.
  module BaselineReport
    FILE_NAME = 'baseline_report.json'
    VERSION = 1

    module_function

    # @return [String] the report path for a write_baseline_osw output folder
    def path(output_dir) = File.join(output_dir, 'baseline', FILE_NAME)

    # The input file as the report records it; path is nil when none was given, and sha256 is nil
    # when the file can't be read.
    def input_entry(xml_file_path)
      return { path: nil, sha256: nil } if xml_file_path.to_s.empty?

      path = File.expand_path(xml_file_path)
      sha256 = begin
        File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
      rescue SystemCallError
        nil
      end
      { path:, sha256: }
    end

    # @param error [StandardError, nil] the failure; a BaselineError gives its stage, anything else is 'unexpected'
    # @param hvac_plan [BaselineHvacPlanner::Plan, nil]
    # @return [Hash] the report content
    def build(outcome, input:, settings:, hvac_plan: nil, error: nil)
      report = { report_version: VERSION, outcome: }
      if error.is_a?(BaselineError)
        report[:failure] = { stage: error.stage, message: error.message }
      elsif error
        report[:failure] = { stage: 'unexpected', message: "#{error.class}: #{error.message}" }
      end
      report[:input] = input
      report[:settings] = settings[:template].nil? ? settings.except(:template) : settings
      report[:hvac] = hvac_entry(hvac_plan) if hvac_plan
      report
    end

    # Each step with the topology measure and its arguments, when the step has them.
    def hvac_entry(hvac_plan)
      steps = hvac_plan.steps.map do |step|
        { measure_dir_name: step[:measure_dir_name] }.merge(step.fetch(:arguments, {}).slice(:topology_measure, :topology_arguments_json))
      end
      { status: hvac_plan.status, steps:, messages: hvac_plan.messages, notes: hvac_plan.note_entries }
    end

    # Writes the report of a successful write; in.osw counts as written only once this succeeds.
    # @return [String] the path written
    # @raise [BaselineError] stage 'output' when the report can't be written (for example a full
    #   disk, or a folder at the report path)
    def write!(report_path, report)
      FileUtils.mkdir_p(File.dirname(report_path))
      File.write(report_path, JSON.pretty_generate(report))
      report_path
    rescue SystemCallError => e
      raise BaselineError.new("Could not write #{report_path}: #{e.message}", stage: 'output')
    end

    # Writes a failure report.
    # @return [String, nil] the path written; nil when the folder can't be written, so writing a
    #   failure report never hides the error that caused it
    def write(report_path, report)
      write!(report_path, report)
    rescue BaselineError
      nil
    end

    # @return [Hash, nil] the parsed report, or nil when there is none
    # @raise [BaselineError] stage 'run' when the report is not JSON, or not a JSON object
    def read(report_path)
      return nil if !File.file?(report_path)

      report = begin
        JSON.parse(File.read(report_path))
      rescue JSON::ParserError => e
        raise_unreadable(report_path, "is not valid JSON (#{e.message.lines.first.strip})")
      end
      raise_unreadable(report_path, 'is not a BOSS baseline report (expected a JSON object)') if !report.is_a?(Hash)

      report
    end

    def raise_unreadable(report_path, problem)
      error = BaselineError.new("#{report_path} #{problem}. Write the baseline again with `write_baseline_osw`.", stage: 'run')
      error.report_path = report_path
      raise error
    end

    # @param report [Hash, nil] from read
    # @raise [BaselineError] stage 'run' unless the report says the last write wrote in.osw
    def check_written(report, report_path)
      return if report && report['outcome'] == 'written'

      workflow_dir = File.dirname(report_path)
      if report.nil?
        message = "#{report_path} does not exist, so BOSS can't tell which input and settings #{File.join(workflow_dir, 'in.osw')} " \
                  'was written for. Write the baseline again with `write_baseline_osw`.'
      else
        stage = report.dig('failure', 'stage')
        message = "The last write_baseline_osw into #{File.dirname(workflow_dir)} failed#{" (stage #{stage})" if stage}, " \
                  "so there is no baseline to run. Fix what #{report_path} lists and write the baseline again."
      end
      error = BaselineError.new(message, stage: 'run')
      error.report_path = report_path if report
      raise error
    end
  end
end
