# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

module BOSS
  # An expected failure of Boss.write_baseline_osw or Boss.run_baseline_osw: bad options or input,
  # a required part the file's data can't build, a missing measure repo, or no baseline to run.
  # The CLI prints the message without a backtrace; any other error is a bug and keeps its backtrace.
  #
  # stage is where it failed: 'options' (checked before anything is read or written), 'input'
  # (the file is missing or can't be parsed, or the reader's own checks find input missing, such
  # as no OccupancyClassification), 'hvac_plan' or 'measure_repos' (these two and 'input' are
  # recorded in baseline/baseline_report.json), 'output' (the report itself can't be written),
  # or 'run'.
  # report_path is the failure report that write_baseline_osw wrote, or the report run_baseline_osw
  # read; nil when there is none.
  class BaselineError < StandardError
    attr_reader :stage
    attr_accessor :report_path

    def initialize(message = nil, stage: nil)
      super(message)
      @stage = stage
    end
  end

  # A measure repo or measure that an OSW needs is missing, or is not at the pinned commit.
  class MeasureRepoError < BaselineError
    def initialize(message = nil, stage: 'measure_repos')
      super
    end
  end
end
