# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require "thor"
require 'BOSS/boss'
require 'BOSS/constants'

module BOSS
  class CLI < Thor
    desc "write_baseline_osw BUILDINGSYNC_FILE", "Writes a baseline osw using data from the provided Buildingsync file."
    long_desc "Example: $ boss write_baseline_osw my_buildingsync.xml -o ./output_dir -w ./specific_weather_file.epw"
    option :output_path, :required => true, :aliases => "-o", :desc => "path to where the ows gets written. Defaults to '.'"
    option :epw_path, :aliases => "-w", :desc => "path to weather file. If not given, one is derived from the BUILDINGSYNC_FILE."
    option :standard_version, :aliases => "-v", :desc => "building standard to use (eg ASHRAE90.1 or CaliforniaTitle24). Defaults to ASHRAE90.1"
    option :run, :aliases => "-r", :desc => "if set, will also run the baseline"
    option :require_l200, :type => :boolean, :default => false, :desc => "fail instead of falling back to create_typical_building_from_model HVAC"
    option :allow_approximations, :type => :boolean, :default => true,
                                  :desc => "allow HVAC records BOSS accepts by policy or as an approximation (logged as warnings); " \
                                           "--no-allow_approximations keeps the mapping doc's blocking rules"
    def write_baseline_osw(buildingsync_file)
      standard_version = options[:standard_version] || ASHRAE90_1
      osw_path = BOSS::Boss.write_baseline_osw(buildingsync_file, options[:output_path], options[:epw_path], standard_version,
                                               require_l200: options[:require_l200],
                                               allow_approximations: options[:allow_approximations])
      puts "Baseline OSW written to: #{osw_path}"
      if options[:run]
        puts "running!"
        BOSS::Boss.run_baseline_osw(options[:output_path])
      end
    end

    desc "run_osw", "Runs an existing baseline osw from the output path."
    long_desc "Example: $ boss run_osw -o ./output_dir"
    option :output_path, :required => true, :aliases => "-o", :desc => "path where the baseline osw exists (expects baseline/in.osw)."
    def run_osw
      BOSS::Boss.run_baseline_osw(options[:output_path])
    end
  end
end
