# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'tmpdir'
require 'stringio'
require 'logger'
require 'fileutils'
require 'json'
require 'BOSS/constants'
require 'BOSS/boss'

BOSS_SPEC_FILES_DIR = File.expand_path('../../files', __dir__)

RSpec.describe BOSS::Boss do
  # A minimal real XML that Boss.new can parse without errors.
  let(:xml_path) { File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'building_151.xml') }

  # Placeholder paths that represent the three tiers.
  let(:gem_measure_dir)      { '/fake/gem/measures' }
  let(:external_measure_dir) { '/fake/external/measures' }

  before do
    # Prevent real weather file downloads triggered by BuildingSyncReader.
    allow(BOSS::BCLWeatherFileDownloader)
      .to receive(:download_weather_file_from_city_name)
      .and_return(openstudio_weather_file_path)
  end

  def stub_measure_dirs(local:, external:, discovered:)
    allow(OpenStudio::Extension).to receive(:configure_osw) do |osw|
      osw[:measure_paths] = discovered
    end

    fake_manager = instance_double(BOSS::ExternalMeasureRepoManager)
    allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
    allow(fake_manager).to receive(:local_measure_directories).and_return(local)
    allow(fake_manager).to receive(:resolved_measure_directories).and_return(external)
  end

  # A temporary measure root holding empty measure folders with the given names, so the
  # topology measure check finds them.
  def fake_measure_root(*names)
    root = Dir.mktmpdir('boss_measures')
    names.each do |name|
      FileUtils.mkdir_p(File.join(root, name))
      File.write(File.join(root, name, 'measure.xml'), '<measure/>')
    end
    root
  end

  def build_reader(xml_file_name)
    xml = File.read(File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', xml_file_name))
    doc = REXML::Document.new(xml, ignore_whitespace_nodes: :all)
    BOSS::BuildingSyncReader.new(doc, openstudio_weather_file_path, ASHRAE90_1)
  end

  def common_steps(climate_zone)
    {
      run_period: {
        measure_dir_name: 'set_run_period',
        arguments: { __SKIP__: false, timesteps_per_hour: '4', begin_date: '2019-01-01', end_date: '2019-12-31' }
      },
      location: {
        measure_dir_name: 'ChangeBuildingLocation',
        arguments: { __SKIP__: false, weather_file_name: File.expand_path(openstudio_weather_file_path), climate_zone: }
      },
      results: { measure_dir_name: 'openstudio_results', arguments: { __SKIP__: false, reg_monthly_details: true } }
    }
  end

  let(:building_151_steps) do
    common = common_steps('ASHRAE 169-2013-3C')
    [
      common[:run_period],
      common[:location],
      {
        measure_dir_name: 'create_bar_from_building_type_ratios',
        arguments: {
          __SKIP__: false, bldg_type_a: 'RetailStandalone', total_bldg_floor_area: 69452.0, floor_height: 0.0,
          num_stories_above_grade: 1.0, num_stories_below_grade: 0.0, template: 'DOE Ref 1980-2004',
          ns_to_ew_ratio: 3.6732677131179763, story_multiplier_method: 'None'
        }
      },
      {
        measure_dir_name: 'create_typical_building_from_model',
        arguments: { __SKIP__: false, template: 'DOE Ref 1980-2004', system_type: 'Inferred', add_swh: true, add_hvac: true, use_upstream_args: false }
      },
      { measure_dir_name: "set_infiltration_by_ach", arguments: {__SKIP__: true}},
      { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { __SKIP__: true } },
      { measure_dir_name: 'set_electric_equipment_loads_by_epd', arguments: { __SKIP__: true } },
      { measure_dir_name: 'replace_baseline_windows', arguments: { __SKIP__: true } },
      {measure_dir_name: 'modify_envelope_insulation', arguments: { __SKIP__: true }},
      common[:results]
    ]
  end

  let(:all_measures_steps) do
    common = common_steps('ASHRAE 169-2013-5B')
    [
      common[:run_period],
      common[:location],
      {
        measure_dir_name: 'create_bar_from_building_type_ratios',
        arguments: {
          __SKIP__: false, bldg_type_a: 'SmallOffice', total_bldg_floor_area: 15000.0, floor_height: 10.0,
          num_stories_above_grade: 2.0, num_stories_below_grade: 0.0, template: 'DOE Ref 1980-2004',
          ns_to_ew_ratio: 1.5, story_multiplier_method: 'None'
        }
      },
      {
        measure_dir_name: 'create_typical_building_from_model',
        arguments: {
          __SKIP__: false, template: 'DOE Ref 1980-2004', system_type: 'PSZ-AC with gas unit heaters',
          add_swh: true, add_hvac: true, use_upstream_args: false
        }
      },
      { measure_dir_name: "set_infiltration_by_ach", arguments: {__SKIP__: true}},
      { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { __SKIP__: false, lpd: 1.0 } },
      { measure_dir_name: 'set_electric_equipment_loads_by_epd', arguments: { __SKIP__: false, epd: 1.0 } },
      {
        measure_dir_name: 'replace_baseline_windows',
        arguments: { __SKIP__: false, window_pane_type: 'Double - No LowE - Clear - Aluminum', u_value_ip: '0.50', shgc: '0.39', vlt: '0.39' }
      },
      {measure_dir_name: 'modify_envelope_insulation', arguments: { __SKIP__: true }},
      common[:results]
    ]
  end

  describe '.write_baseline_osw generated baseline' do
    before do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
    end

    {
      'building_151.xml' => :building_151_steps,
      'all_measures_applied_example.xml' => :all_measures_steps
    }.each do |xml_file_name, expected_steps|
      it "keeps every baseline step and argument for #{xml_file_name}" do
        Dir.mktmpdir do |output_dir|
          xml = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', xml_file_name)
          osw_path = described_class.write_baseline_osw(xml, output_dir, openstudio_weather_file_path, ASHRAE90_1)

          expect(osw_path).to eq File.join(output_dir, 'baseline', 'in.osw')
          expect(Dir.children(output_dir)).to eq ['baseline']
          expect(Dir.children(File.join(output_dir, 'baseline')).sort).to eq ['baseline_report.json', 'in.osw']

          osw = JSON.parse(File.read(osw_path), symbolize_names: true)
          expect(osw[:steps]).to eq send(expected_steps)
          expect(osw.keys).to eq [:seed_file, :weather_file, :measure_paths, :file_paths, :run_directory, :steps, :name, :description]
          expect(osw.values_at(:seed_file, :weather_file, :run_directory, :name, :description)).to all(be_nil)
        end
      end
    end

    it 'raises the existing message for a missing XML file and writes only a failure report' do
      Dir.mktmpdir do |output_dir|
        missing = File.join(output_dir, 'missing.xml')
        expect { described_class.write_baseline_osw(missing, output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, "File '#{missing}' does not exist") { |e| expect(e.stage).to eq 'input' }
        expect(Dir.children(output_dir)).to eq ['baseline']
        expect(Dir.children(File.join(output_dir, 'baseline'))).to eq ['baseline_report.json']
        report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'baseline_report.json')))
        expect(report).to eq(
          'report_version' => 1, 'outcome' => 'failed',
          'failure' => { 'stage' => 'input', 'message' => "File '#{missing}' does not exist" },
          'input' => { 'path' => missing, 'sha256' => nil },
          'settings' => { 'standard_version' => ASHRAE90_1, 'epw_path' => nil, 'require_detailed' => [], 'allow_approximations' => true }
        )
      end
    end

    it 'reports a file the reader cannot use as an input failure' do
      Dir.mktmpdir do |output_dir|
        xml = File.join(output_dir, 'not_buildingsync.xml')
        File.write(xml, '<Other/>')
        expect { described_class.write_baseline_osw(xml, output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, /\ACould not read '#{Regexp.escape(xml)}' as a BuildingSync file: NoMethodError/)
        report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'baseline_report.json')))
        expect(report['failure']['stage']).to eq 'input'
        expect(report['input']['sha256']).to eq Digest::SHA256.hexdigest('<Other/>')
      end
    end

    it 'writes into nested output paths with spaces' do
      Dir.mktmpdir do |tmp|
        output_dir = File.join(tmp, 'nested dir', 'out')
        osw_path = described_class.write_baseline_osw(
          File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'building_151.xml'), output_dir, nil, ASHRAE90_1
        )
        expect(osw_path).to eq File.join(output_dir, 'baseline', 'in.osw')
        expect(File.file?(osw_path)).to be true
      end
    end

    it 'does not run workflows while writing' do
      expect(OpenStudio::Extension::Runner).not_to receive(:new)
      Dir.mktmpdir do |output_dir|
        described_class.write_baseline_osw(File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'building_151.xml'), output_dir, nil, ASHRAE90_1)
      end
    end
  end

  describe '.write_baseline_osw allow_approximations' do
    erv_path = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'Example_ASHRAE_L2_Report_l200_erv.xml')

    { true => ['topology', []], false => ['fallback', [/no buildingsync-measures-gem measure/]] }.each do |allow, (status, messages)|
      it "passes allow_approximations: #{allow} through to the planner and the report" do
        Dir.mktmpdir do |output_dir|
          described_class.write_baseline_osw(erv_path, output_dir, nil, ASHRAE90_1, allow_approximations: allow)
          report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'baseline_report.json')))
          expect(report['hvac']['status']).to eq status
          expect(report['settings']['allow_approximations']).to eq allow
          expect(report['hvac']['messages']).to match(messages.map { |m| a_string_matching(m) })
        end
      end
    end

    it 'passes the building type to the planner, so a restaurant ERV becomes a note instead of a failing step' do
      Dir.mktmpdir do |output_dir|
        xml = File.join(output_dir, 'restaurant.xml')
        File.write(xml, File.read(erv_path).gsub('<auc:OccupancyClassification>Office<', '<auc:OccupancyClassification>Food service-Full<'))
        osw_path = described_class.write_baseline_osw(xml, output_dir, nil, ASHRAE90_1)
        names = JSON.parse(File.read(osw_path))['steps'].map { |step| step['measure_dir_name'] }
        expect(names).to include('apply_hvac_topology_to_zone_scope')
        expect(names).not_to include('upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery')
        report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'baseline_report.json')))
        expect(report['hvac']['status']).to eq 'topology'
        expect(report['hvac']['notes'].map { |n| n['text'] }.join).to include("excludes building type 'FullServiceRestaurant'")
      end
    end

    it 'plans without a building type when the reader cannot determine one' do
      reader = instance_double(BOSS::BuildingSyncReader)
      allow(reader).to receive(:get_building_type_and_bar_division_method).and_raise(NoMethodError, "undefined method 'to_sym' for nil")
      expect(described_class.send(:baseline_building_type, reader)).to be_nil
      allow(reader).to receive(:get_building_type_and_bar_division_method).and_return([{ standards_building_type: {} }])
      expect(described_class.send(:baseline_building_type, reader)).to be_nil
    end
  end

  # baseline_report.json, the failure report and the stale OSW removal.
  describe '.write_baseline_osw report' do
    let(:report_name) { 'baseline_report.json' }

    def read_report(output_dir) = JSON.parse(File.read(File.join(output_dir, 'baseline', report_name)))

    # An output folder holding an older in.osw and report, as an earlier write leaves them.
    def stale_output(output_dir)
      FileUtils.mkdir_p(File.join(output_dir, 'baseline'))
      File.write(File.join(output_dir, 'baseline', 'in.osw'), '{"stale": true}')
      File.write(File.join(output_dir, 'baseline', report_name), '{"outcome": "written", "stale": true}')
    end

    it 'records the outcome, input, settings and HVAC plan on success' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      Dir.mktmpdir do |output_dir|
        stale_output(output_dir)
        described_class.write_baseline_osw(xml_path, output_dir, openstudio_weather_file_path, ASHRAE90_1, require_detailed: [])
        report = read_report(output_dir)
        expect(report.keys).to eq ['report_version', 'outcome', 'input', 'settings', 'hvac']
        expect(report.values_at('report_version', 'outcome')).to eq [1, 'written']
        expect(report['input']).to eq('path' => xml_path, 'sha256' => Digest::SHA256.file(xml_path).hexdigest)
        expect(report['settings']).to eq('standard_version' => ASHRAE90_1, 'template' => 'DOE Ref 1980-2004',
                                         'epw_path' => File.expand_path(openstudio_weather_file_path),
                                         'require_detailed' => [], 'allow_approximations' => true)
        expect(report['hvac'].keys).to eq ['status', 'steps', 'messages', 'notes']
        expect(report['hvac'].values_at('status', 'steps')).to eq ['fallback', []]
        expect(JSON.parse(File.read(File.join(output_dir, 'baseline', 'in.osw')))).not_to include('stale')
      end
    end

    it 'yields the report it wrote' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      Dir.mktmpdir do |output_dir|
        yielded = nil
        described_class.write_baseline_osw(xml_path, output_dir, openstudio_weather_file_path, ASHRAE90_1) { |report| yielded = report }
        expect(JSON.parse(JSON.generate(yielded))).to eq read_report(output_dir)
      end
    end

    it 'fails the write, leaving no in.osw, when the report cannot be written' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      Dir.mktmpdir do |output_dir|
        report_path = File.join(output_dir, 'baseline', report_name)
        # A folder at the report path: rm_f leaves it, and neither report can be written.
        FileUtils.mkdir_p(report_path)
        expect { described_class.write_baseline_osw(xml_path, output_dir, openstudio_weather_file_path, ASHRAE90_1) { raise 'not yielded' } }
          .to raise_error(BOSS::BaselineError, /\ACould not write #{Regexp.escape(report_path)}: Is a directory/) { |e|
            expect([e.stage, e.report_path]).to eq ['output', nil]
          }
        expect(Dir.children(File.join(output_dir, 'baseline'))).to eq [report_name]
      end
    end

    it "writes an input failure report when the reader's own checks find no OccupancyClassification" do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      Dir.mktmpdir do |output_dir|
        xml = File.join(output_dir, 'no_occupancy.xml')
        File.write(xml, File.read(xml_path).gsub(%r{<auc:OccupancyClassification>[^<]*</auc:OccupancyClassification>}, ''))
        stale_output(output_dir)
        report_path = File.join(output_dir, 'baseline', report_name)
        expect { described_class.write_baseline_osw(xml, output_dir, openstudio_weather_file_path, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, /no OccupancyClassification for the modeled Building/) { |e|
            expect([e.stage, e.report_path]).to eq ['input', report_path]
          }
        expect(Dir.children(File.join(output_dir, 'baseline'))).to eq [report_name]
        report = read_report(output_dir)
        expect(report['failure']['stage']).to eq 'input'
        # Planning ran without a building type.
        expect(report['hvac']['status']).to eq 'fallback'
      end
    end

    it 'refuses a standard other than ASHRAE90.1 or CaliforniaTitle24, and writes nothing' do
      Dir.mktmpdir do |dir|
        ['ASHRAE', 'ashrae90.1', nil].each do |standard|
          expect { described_class.write_baseline_osw(xml_path, dir, nil, standard) }
            .to raise_error(BOSS::BaselineError, "Unknown standard '#{standard}'; use ASHRAE90.1 or CaliforniaTitle24")
        end
        expect(Dir.children(dir)).to be_empty
      end
    end

    it 'refuses an -o that names an existing file before planning or touching anything' do
      Dir.mktmpdir do |tmp|
        output_dir = File.join(tmp, 'a_file')
        File.write(output_dir, 'kept')
        expect(described_class).not_to receive(:plan_baseline_hvac)
        expect { described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, "Output folder '#{output_dir}' is an existing file; give -o a folder") { |e|
            expect([e.stage, e.report_path]).to eq ['options', nil]
          }
        FileUtils.rm_f(output_dir)
        FileUtils.mkdir_p(output_dir)
        File.write(File.join(output_dir, 'baseline'), 'kept')
        expect { described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, /\AOutput folder '#{Regexp.escape(File.join(output_dir, 'baseline'))}' is an existing file/)
        expect(File.read(File.join(output_dir, 'baseline'))).to eq 'kept'
      end
    end

    it 'records an empty BUILDINGSYNC_FILE as no path' do
      expect(BOSS::BaselineReport.input_entry('')).to eq(path: nil, sha256: nil)
      expect(BOSS::BaselineReport.input_entry(nil)).to eq(path: nil, sha256: nil)
    end

    it 'lists each HVAC step with its topology measure and arguments' do
      erv_path = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'Example_ASHRAE_L2_Report_l200_erv.xml')
      Dir.mktmpdir do |output_dir|
        osw_path = described_class.write_baseline_osw(erv_path, output_dir, nil, ASHRAE90_1, require_detailed: ['hvac'])
        steps = read_report(output_dir)['hvac']['steps']
        planned = JSON.parse(File.read(osw_path))['steps'].select { |step| steps.map { |s| s['measure_dir_name'] }.include?(step['measure_dir_name']) }
        expect(steps).to eq(planned.map { |step| { 'measure_dir_name' => step['measure_dir_name'] }.merge(step['arguments'].slice('topology_measure', 'topology_arguments_json')) })
        expect(steps.first.keys).to eq ['measure_dir_name', 'topology_measure', 'topology_arguments_json']
        expect(steps.last.keys).to eq ['measure_dir_name']
      end
    end

    describe 'require_detailed' do
      it 'writes a detailed hot-water PTAC workflow with a separate plant-only owner' do
        source = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'l200_hvac', 'l200_ptac_hot_water_coil.xml')
        doc = REXML::Document.new(File.read(source))
        systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
        plants = REXML::XPath.first(systems, ".//*[local-name()='Plants']")
        systems.add_element('HVACSystem', 'ID' => 'Shared-heat').add_element(plants.remove)
        Dir.mktmpdir do |output_dir|
          xml = File.join(output_dir, 'remote.xml')
          File.write(xml, doc.to_s)
          described_class.write_baseline_osw(xml, output_dir, openstudio_weather_file_path, ASHRAE90_1, require_detailed: ['hvac'])
          expect(read_report(output_dir).dig('hvac', 'status')).to eq('topology')
          osw = JSON.parse(File.read(File.join(output_dir, 'baseline', 'in.osw')))
          topology = osw['steps'].map { |s| s['arguments'] }.find { |args| args['topology_measure'] }
          expect(topology['topology_measure']).to eq('hvac_heating_with_terminal_cooling')
          expect(JSON.parse(topology['topology_arguments_json'])).to include('heating_source' => 'hot_water_ptac_coil')
        end
      end

      it 'does not write a runnable strict workflow that would combine separate gas boilers' do
        source = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'l200_hvac', 'l200_ptac_hot_water_coil.xml')
        body = File.read(source)
        twin = body[%r{<HVACSystem ID=.*?</HVACSystem>}m].gsub(/(HVACSystem|HeatingPlant|HeatingSource|CoolingSource|Delivery)-1/, '\1-2')
        Dir.mktmpdir do |output_dir|
          xml = File.join(output_dir, 'two-plants.xml')
          File.write(xml, body.sub('</HVACSystems>', "#{twin}</HVACSystems>"))
          expect { described_class.write_baseline_osw(xml, output_dir, openstudio_weather_file_path, ASHRAE90_1, require_detailed: ['hvac']) }
            .to raise_error(BOSS::BaselineError, /distinct heating plants/)
          report = read_report(output_dir)
          expect(report['outcome']).to eq('failed')
          expect(report.dig('hvac', 'messages').join).to include('HeatingPlant-1', 'HeatingPlant-2')
          expect(File.exist?(File.join(output_dir, 'baseline', 'in.osw'))).to be(false)
        end
      end

      it 'names a proposed OtherHVACSystem inside a planned HVACSystem, and its measure, in the error and the report' do
        erv_path = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'Example_ASHRAE_L2_Report_l200_erv.xml')
        added = '<auc:TypeOfMeasure><auc:Additions><auc:Addition><auc:AlternativeSystemAdded IDref="OtherHVACSystemType-45022180"/>' \
                '</auc:Addition></auc:Additions></auc:TypeOfMeasure>'
        reason = 'Proposed OtherHVACSystem OtherHVACSystemType-45022180 (AlternativeSystemAdded in MeasureType-45022280) is part of ' \
                 'HVACSystem HVACSystemType-45022100, which is planned; BOSS leaves out only whole HVACSystems, so put proposed ' \
                 'records in their own HVACSystem.'
        Dir.mktmpdir do |output_dir|
          xml = File.join(output_dir, 'erv_proposed.xml')
          File.write(xml, File.read(erv_path).sub('<auc:Measure ID="MeasureType-45022280">', "\\0#{added}"))
          expect { described_class.write_baseline_osw(xml, output_dir, nil, ASHRAE90_1, require_detailed: ['hvac']) }
            .to raise_error(BOSS::BaselineError) { |e|
              expect(e.stage).to eq 'hvac_plan'
              expect(e.message).to end_with("because:\n  - #{reason}")
            }
          report = read_report(output_dir)
          expect(report['hvac'].values_at('status', 'steps', 'messages')).to eq ['fallback', [], [reason]]
        end
      end

      it 'accepts hvac, splitting comma-separated values and ignoring case and repeats' do
        expect(described_class.required_detailed_parts(['HVAC,hvac', ' hvac '])).to eq ['hvac']
        expect(described_class.required_detailed_parts([])).to eq []
        expect(described_class.required_detailed_parts(nil)).to eq []
      end

      it 'refuses parts BOSS cannot build from the file yet and unknown parts, one line each' do
        expect { described_class.required_detailed_parts(['hvac,lighting', 'plug-loads', 'everything']) }
          .to raise_error(BOSS::BaselineError) do |e|
            expect(e.stage).to eq 'options'
            expect(e.message.lines.map(&:chomp)).to eq [
              "BOSS can't require lighting from the file's data yet (accepted: hvac)",
              "BOSS can't require plug_loads from the file's data yet (accepted: hvac)",
              "unknown part 'everything' for --require-detailed (accepted: hvac)"
            ]
          end
      end

      it 'says to put BUILDINGSYNC_FILE first when a part names a file' do
        expect { described_class.required_detailed_parts(['hvac', xml_path]) }
          .to raise_error(BOSS::BaselineError, "unknown part '#{xml_path}' for --require-detailed (accepted: hvac); " \
                                               "if '#{xml_path}' is BUILDINGSYNC_FILE, put it before --require-detailed")
      end

      it 'refuses values that name no part, while [] and nil require nothing' do
        [[','], [''], [' , ']].each do |values|
          expect { described_class.required_detailed_parts(values) }
            .to raise_error(BOSS::BaselineError, 'no part given for --require-detailed (accepted: hvac)') { |e| expect(e.stage).to eq 'options' }
        end
      end

      it 'refuses a bad part before reading the file or touching the output folder' do
        Dir.mktmpdir do |output_dir|
          stale_output(output_dir)
          allow(File).to receive(:read).and_call_original
          expect(File).not_to receive(:read).with(xml_path)
          expect { described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1, require_detailed: ['windows']) }
            .to raise_error(BOSS::BaselineError, /can't require windows/) { |e| expect(e.report_path).to be_nil }
          expect(read_report(output_dir)).to include('stale' => true)
          expect(File.file?(File.join(output_dir, 'baseline', 'in.osw'))).to be true
        end
      end
    end

    it 'writes a measure_repos failure report and removes the stale OSW when a repo is missing' do
      allow(OpenStudio::Extension).to receive(:configure_osw) { |osw| osw[:measure_paths] = [gem_measure_dir] }
      fake_manager = instance_double(BOSS::ExternalMeasureRepoManager, local_measure_directories: [LOCAL_MEASURES_DIR])
      allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
      allow(fake_manager).to receive(:resolved_measure_directories).and_raise(BOSS::MeasureRepoError, "'comstock' is not installed")
      Dir.mktmpdir do |output_dir|
        stale_output(output_dir)
        report_path = File.join(output_dir, 'baseline', report_name)
        expect { described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::MeasureRepoError) { |e| expect([e.stage, e.report_path]).to eq ['measure_repos', report_path] }
        expect(Dir.children(File.join(output_dir, 'baseline'))).to eq [report_name]
        report = read_report(output_dir)
        expect(report.keys).to eq ['report_version', 'outcome', 'failure', 'input', 'settings', 'hvac']
        expect(report.values_at('outcome', 'failure')).to eq ['failed', { 'stage' => 'measure_repos', 'message' => "'comstock' is not installed" }]
      end
    end

    it 'writes a measure_repos failure report when a planned topology measure is not installed' do
      ptac_path = File.join(BOSS_SPEC_FILES_DIR, 'v2.7.0', 'l200_hvac', 'l200_ptac.xml')
      # The real verify_topology_measures check, on a measure root without hvac_ptac.
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency')],
                        discovered: [gem_measure_dir])
      Dir.mktmpdir do |output_dir|
        stale_output(output_dir)
        report_path = File.join(output_dir, 'baseline', report_name)
        expect { described_class.write_baseline_osw(ptac_path, output_dir, openstudio_weather_file_path, ASHRAE90_1) }
          .to raise_error(BOSS::MeasureRepoError, /not in measure_paths: hvac_ptac/) { |e| expect(e.report_path).to eq report_path }
        expect(Dir.children(File.join(output_dir, 'baseline'))).to eq [report_name]
        report = read_report(output_dir)
        expect(report['outcome']).to eq 'failed'
        expect(report['failure']['stage']).to eq 'measure_repos'
        expect(report['hvac']['status']).to eq 'topology'
      end
    end

    it 're-raises an unexpected error as it is, after writing an unexpected failure report without hvac' do
      error = NoMethodError.new("undefined method 'elements' for nil")
      allow(described_class).to receive(:plan_baseline_hvac).and_raise(error)
      Dir.mktmpdir do |output_dir|
        stale_output(output_dir)
        expect { described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1) }.to raise_error(error)
        report = read_report(output_dir)
        expect(report['failure']).to eq('stage' => 'unexpected', 'message' => "NoMethodError: undefined method 'elements' for nil")
        expect(report).not_to include('hvac')
        expect(report['settings']).not_to include('template')
        expect(File.exist?(File.join(output_dir, 'baseline', 'in.osw'))).to be false
      end
    end

    it 'raises the original error when the failure report cannot be written' do
      Dir.mktmpdir do |output_dir|
        FileUtils.mkdir_p(File.join(output_dir, 'baseline', report_name))
        expect { described_class.write_baseline_osw(File.join(output_dir, 'missing.xml'), output_dir, nil, ASHRAE90_1) }
          .to raise_error(BOSS::BaselineError, /does not exist/) { |e| expect([e.stage, e.report_path]).to eq ['input', nil] }
      end
    end
  end

  describe '.build_baseline_osw' do
    before do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
    end

    it 'is private while the public API stays public' do
      expect(described_class.private_methods).to include(:build_baseline_osw)
      expect(described_class.public_methods).to include(:write_baseline_osw, :run_baseline_osw)
      expect(described_class.method(:write_baseline_osw).parameters).to eq [
        [:req, :xml_file_path], [:req, :output_dir], [:req, :epw_file_path], [:req, :standard_to_be_used],
        [:key, :require_detailed], [:key, :allow_approximations]
      ]
      expect(described_class.method(:run_baseline_osw).arity).to eq 1
    end

    it 'returns the same steps as the writer without writing files' do
      Dir.mktmpdir do |output_dir|
        Dir.chdir(output_dir) do
          osw = described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml'))
          expect(osw[:steps]).to eq all_measures_steps
          expect(Dir.children(output_dir)).to be_empty
        end
      end
    end

    it 'returns a fresh workflow on every call' do
      reader = build_reader('all_measures_applied_example.xml')
      first = described_class.send(:build_baseline_osw, reader)
      first[:steps].first[:arguments][:timesteps_per_hour] = '1'
      first[:steps] << { measure_dir_name: 'extra', arguments: {} }
      first[:measure_paths] << '/mutated'
      first[:file_paths] << '/mutated'

      second = described_class.send(:build_baseline_osw, reader)
      expect(second[:steps]).to eq all_measures_steps
      expect(second[:measure_paths]).not_to include('/mutated')
      expect(second[:file_paths]).not_to include('/mutated')
    end

    it 'replaces create_typical HVAC with planned topology steps and keeps the topology measure paths' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency', 'hvac_ptac')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, bsync_root],
                        discovered: [gem_measure_dir])
      steps = [{ measure_dir_name: 'apply_hvac_topology_to_zone_scope', arguments: { topology_measure: 'hvac_ptac' } },
               { measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency', arguments: {} }]
      plan = BOSS::BaselineHvacPlanner::Plan.new(status: :topology, steps: steps, messages: [])
      allow_any_instance_of(BOSS::BaselineHvacPlanner).to receive(:plan).and_return(plan)

      osw = described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml'))
      names = osw[:steps].map { |step| step[:measure_dir_name] }
      typical = names.index('create_typical_building_from_model')

      expect(osw[:steps][typical][:arguments][:add_hvac]).to be false
      expect(names[typical + 2, 2]).to eq(steps.map { |step| step[:measure_dir_name] })
      expect(names - steps.map { |step| step[:measure_dir_name] }).to eq(all_measures_steps.map { |step| step[:measure_dir_name] })
      expect(osw[:measure_paths]).to include(bsync_root)
    end

    it 'raises before writing when a planned topology measure is not in measure_paths' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, bsync_root],
                        discovered: [gem_measure_dir])
      steps = [{ measure_dir_name: 'apply_hvac_topology_to_zone_scope', arguments: { topology_measure: 'hvac_ptac' } },
               { measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency', arguments: {} }]
      plan = BOSS::BaselineHvacPlanner::Plan.new(status: :topology, steps: steps, messages: [])
      allow_any_instance_of(BOSS::BaselineHvacPlanner).to receive(:plan).and_return(plan)

      expect { described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml')) }
        .to raise_error(BOSS::MeasureRepoError, /not in measure_paths: hvac_ptac\. Run `bundle exec rake measures:install_external`/)
    end

    it 'raises when an external measure repository is not installed' do
      Dir.mktmpdir do |dir|
        manifest = File.join(dir, 'external_measure_repos.yml')
        File.write(manifest, <<~YAML)
          repos:
            - name: topology_repo
              url: https://example.com/repo.git
              ref: main
              measure_roots: [lib/measures]
        YAML
        # The outer before block stubs .new; build a real manager on a manifest whose repo is not installed.
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_call_original
        manager = BOSS::ExternalMeasureRepoManager.new(manifest_path: manifest, install_dir: File.join(dir, 'vendor'))
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(manager)
        allow(OpenStudio::Extension).to receive(:configure_osw) { |osw| osw[:measure_paths] = [gem_measure_dir] }

        # Every baseline lists every repo in the manifest, on both HVAC paths.
        ['example-smalloffice-level2.xml', 'all_measures_applied_example.xml'].each do |file|
          expect { described_class.send(:build_baseline_osw, build_reader(file)) }
            .to raise_error(BOSS::MeasureRepoError, /'topology_repo' is not installed .*rake measures:install_external/)
        end
      end
    end

    it 'lists every external repo in fallback measure paths' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, '/bsync/measures'], discovered: [gem_measure_dir])

      osw = described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml'))
      expect(osw[:steps]).to eq all_measures_steps
      expect(osw[:measure_paths].last(2)).to eq [external_measure_dir, '/bsync/measures']
    end

    it 'builds a PSZ-HP topology baseline for the small office level 2 example' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency',
                                     'hvac_packaged_rooftop_heat_pump')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, bsync_root],
                        discovered: [gem_measure_dir])

      osw = described_class.send(:build_baseline_osw, build_reader('example-smalloffice-level2.xml'))
      names = osw[:steps].map { |step| step[:measure_dir_name] }
      typical = names.index('create_typical_building_from_model')

      expect(osw[:steps][typical][:arguments][:add_hvac]).to be false
      expect(names[typical + 2, 2]).to eq %w[apply_hvac_topology_to_zone_scope apply_standard_hvac_sizing_and_efficiency]
      expect(osw[:steps][typical + 2][:arguments]).to include(zone_scope: 'all_model_zones', operation: 'create')

      infiltration = osw[:steps][typical + 1]
      expect(infiltration[:measure_dir_name]).to eq 'set_infiltration_by_ach'
      expect(infiltration[:arguments]).to include(__SKIP__: false, input_type: 'ACH_natural', ach_value: 0.151)
    end

    it 'plans baseline HVAC without systems that measures propose' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      planner = instance_double(BOSS::BaselineHvacPlanner)
      allow(BOSS::BaselineHvacPlanner).to receive(:new).and_return(planner)
      allow(BOSS::BaselineHvacPlanner).to receive(:proposed_system_ids).and_return(['Proposed'])
      allow(planner).to receive(:plan)
        .and_return(BOSS::BaselineHvacPlanner::Plan.new(status: :fallback, steps: [], messages: []))

      reader = build_reader('all_measures_applied_example.xml')
      described_class.send(:build_baseline_osw, reader)
      expect(planner).to have_received(:plan)
        .with(anything, 'DOE Ref 1980-2004', exclude_system_ids: ['Proposed'], building: reader.building_xml)
    end

    it 'does not load scenario planning code' do
      expect(defined?(BOSS::ScenarioHvacPlanner)).to be_nil
      expect(defined?(BOSS::ScenarioMeasureMapper)).to be_nil
    end
  end

  # Logging: one planning block from the planner, then one populate block per step.
  describe '.build_baseline_osw baseline HVAC log' do
    let(:log) { StringIO.new }

    # Builds the OSW with BOSS.BOSS_logger swapped for a StringIO logger.
    # @return [Array<String>] "<severity letter> <message>" per log line
    def logged_lines(reader)
      logger = Logger.new(log)
      logger.formatter = proc { |severity, _time, _progname, message| "#{severity[0]} #{message}\n" }
      allow(BOSS).to receive(:BOSS_logger).and_return(logger)
      described_class.send(:build_baseline_osw, reader)
      log.string.lines.map(&:chomp)
    end

    def index_of(lines, text) = lines.index { |line| line.include?(text) }

    it 'logs the planning block, the note and one populate block per HVAC step for a topology plan' do
      reader = build_reader('Example_ASHRAE_L2_Report_l200_erv.xml')
      steps = described_class.send(:plan_baseline_hvac, reader).steps
      names = steps.flat_map { |step| [step[:measure_dir_name], step.dig(:arguments, :topology_measure)] }.compact
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir, fake_measure_root(*names)],
                        discovered: [gem_measure_dir])
      lines = logged_lines(reader)

      planning = index_of(lines, ' planning baseline HVAC ')
      planned = index_of(lines, ' planned: detailed HVAC (topology). ')
      expect(lines[planning]).to start_with('I +++++').and end_with('+++++')
      # The reader's building-type and template lookups are not logged before the block.
      expect(lines[...planning]).to be_empty
      expect(lines[planning + 1, 3]).to eq ["I |\t- checking inputs...", "I |\t  1 HVACSystem; template 90.1-2016 (supported)",
                                            "I |\t  building type: MediumOffice"]
      block = lines[planning..planned]
      expect(block).to include("I |\t- excluding proposed systems...", "I |\t- matching HVAC records...",
                               "I |\t- grouping configurations...", "I |\t- checking compatibility...",
                               "I |\t- building steps...", "I |\t- adding sizing and recovery...")
      expect(block).to include(a_string_matching(/\AI \|\t\|\t- Delivery-45022120.* -> hvac_packaged_rooftop_heat_pump \(match\)\z/))
      # A :policy note logs at WARN inside the matching stage.
      note = block.index { |line| line.start_with?("W |\t  note: Exhaust air heat / energy recovery (match, policy; ") }
      expect(note).to be_between(block.index("I |\t- matching HVAC records..."), block.index("I |\t- grouping configurations..."))
      expect(lines[planned + 1]).to eq 'I '
      expect(planned).to be < index_of(lines, 'populating measure set_run_period')

      typical = index_of(lines, 'populating measure create_typical_building_from_model')
      expect(lines[typical..]).to include("I |\t  set to 'false' (HVAC from detailed records; see planning block)")
      banners = steps.map do |step|
        topology = step.dig(:arguments, :topology_measure)
        index_of(lines, "populating measure #{step[:measure_dir_name]}#{" (#{topology})" if topology} ")
      end
      expect(banners).to all(be > typical)
      expect(banners).to eq banners.sort
      expect(banners.last).to be < index_of(lines, 'populating measure SetLightingLoadsByLPD')
      conditioning = lines[banners.first..]
      expect(conditioning[0]).to include('populating measure apply_hvac_topology_to_zone_scope (hvac_packaged_rooftop_heat_pump)')
      expect(conditioning[1, 2]).to eq ["I |\t- setting arg 'topology_measure'...", "I |\t  set to hvac_packaged_rooftop_heat_pump"]
      expect(lines[banners[1]]).to include('populating measure apply_standard_hvac_sizing_and_efficiency')
      expect(lines.grep(/BOSS\.Boss:/)).to be_empty
    end

    it 'logs the fallback reason inside the planning block at INFO for family-level data' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      lines = logged_lines(build_reader('all_measures_applied_example.xml'))

      planning = index_of(lines, ' planning baseline HVAC ')
      planned = index_of(lines, ' planned: create_typical HVAC (fallback). ')
      expect(lines[planning..planned]).to include(
        "I |\t- matching HVAC records...",
        "I |\t|\t- HVACSystem-1: no configuration (missing_input)",
        "I |\t  HVACSystem-1 (missing_input): Only family-level data (Packaged Rooftop Air Conditioner); " \
        'detailed records are required to select a topology.'
      )
      expect(planned).to be < index_of(lines, 'populating measure set_run_period')
      typical = index_of(lines, 'populating measure create_typical_building_from_model')
      expect(lines[typical..]).to include("I |\t  set to 'true' (fallback; see planning block)")
      expect(index_of(lines, 'populating measure apply_')).to be_nil
      expect(lines.grep(/\AW |BOSS\.Boss:/)).to be_empty
    end

    it 'logs the fallback reasons at WARN when HVACSystems hold sources and plants but no deliveries' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir])
      lines = logged_lines(build_reader('Golden Test File.xml'))

      planning = index_of(lines, ' planning baseline HVAC ')
      planned = index_of(lines, ' planned: create_typical HVAC (fallback). ')
      block = lines[planning..planned]
      expect(block).to include(
        "I |\t|\t- HeatingSource-1820d23d-b8d4-44de-b600-320973cf3fc2, HeatingPlant1 (UnsharedHeating): no configuration (missing_input)",
        "W |\t  UnsharedHeating (missing_input): HVACSystem has HeatingSource, CoolingSource or plant records " \
        '(HeatingSource-1820d23d-b8d4-44de-b600-320973cf3fc2, HeatingPlant1) but no Delivery or OtherHVACSystem records in this ' \
        'HVACSystem; add one that references them to select a topology.'
      )
      expect(block.grep(/\AW /).length).to eq(2)
      expect(block.grep(/\AI \|\t  \S.*\(missing_input\)/)).to be_empty
    end
  end

  describe '.write_baseline_osw measure_paths ordering' do
    before do
      # Steps are covered above; these examples only check path ordering.
      [
        :populate_set_run_period_args,
        :populate_change_building_location_args,
        :populate_create_bar_from_building_type_ratios_args,
        :populate_create_typical_building_from_model_args,
        :populate_set_lighting_loads_by_LPD_args,
        :populate_set_electric_equipment_loads_by_epd_args,
        :populate_replace_baseline_windows_args,
        :populate_openstudio_results_args
      ].each { |m| allow(OSWArgPopulator).to receive(m) }
    end

    it 'orders measure_paths and file_paths exactly as local, gem, then external' do
      Dir.mktmpdir do |output_dir|
        stub_measure_dirs(local: ['/fake/local/measures'], external: [external_measure_dir], discovered: [gem_measure_dir])

        osw_path = described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1)
        osw = JSON.parse(File.read(osw_path), symbolize_names: true)

        expect(osw[:measure_paths]).to eq ['/fake/local/measures', gem_measure_dir, external_measure_dir]
        expect(osw[:file_paths]).to eq ['/fake/local/files', '/fake/external/files']
      end
    end

    it 'drops nil, empty, and cross-tier duplicate paths without reordering' do
      Dir.mktmpdir do |output_dir|
        stub_measure_dirs(
          local: ['/fake/local/measures'],
          external: [external_measure_dir],
          discovered: [external_measure_dir, nil, '', '/fake/local/measures', gem_measure_dir, gem_measure_dir]
        )

        osw_path = described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1)
        osw = JSON.parse(File.read(osw_path), symbolize_names: true)

        expect(osw[:measure_paths]).to eq ['/fake/local/measures', gem_measure_dir, external_measure_dir]
      end
    end
    it 'places local measures first, then gem-provided measures, then external repo measures' do
      Dir.mktmpdir do |output_dir|

        # Simulate OpenStudio::Extension.configure_osw adding gem-provided paths.
        allow(OpenStudio::Extension).to receive(:configure_osw) do |osw|
          osw[:measure_paths] = [gem_measure_dir]
        end

        # Control what ExternalMeasureRepoManager reports.
        fake_manager = instance_double(BOSS::ExternalMeasureRepoManager)
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
        allow(fake_manager).to receive(:local_measure_directories).and_return([LOCAL_MEASURES_DIR])
        allow(fake_manager).to receive(:resolved_measure_directories).and_return([external_measure_dir])

        osw_path = described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1)

        osw = JSON.parse(File.read(osw_path), symbolize_names: true)
        measure_paths = osw[:measure_paths]

        local_idx    = measure_paths.index(LOCAL_MEASURES_DIR)
        gem_idx      = measure_paths.index(gem_measure_dir)
        external_idx = measure_paths.index(external_measure_dir)

        expect(local_idx).not_to    be_nil, "local measures dir should appear in measure_paths"
        expect(gem_idx).not_to      be_nil, "gem measures dir should appear in measure_paths"
        expect(external_idx).not_to be_nil, "external repo measures dir should appear in measure_paths"

        expect(local_idx).to   be < gem_idx,      "local measures must come before gem measures"
        expect(gem_idx).to     be < external_idx,  "gem measures must come before external repo measures"
      end
    end

    it 'omits external repo dir when no external repos are configured' do
      Dir.mktmpdir do |output_dir|

        allow(OpenStudio::Extension).to receive(:configure_osw) do |osw|
          osw[:measure_paths] = [gem_measure_dir]
        end

        fake_manager = instance_double(BOSS::ExternalMeasureRepoManager)
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
        allow(fake_manager).to receive(:local_measure_directories).and_return([LOCAL_MEASURES_DIR])
        allow(fake_manager).to receive(:resolved_measure_directories).and_return([])

        osw_path = described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1)

        measure_paths = JSON.parse(File.read(osw_path), symbolize_names: true)[:measure_paths]
        expect(measure_paths).to include(LOCAL_MEASURES_DIR)
        expect(measure_paths).to include(gem_measure_dir)
        expect(measure_paths).not_to include(external_measure_dir)
      end
    end

    it 'does not duplicate paths that appear in both gem output and local dirs' do
      Dir.mktmpdir do |output_dir|

        # Extension reports the local dir again (can happen with some gem setups).
        allow(OpenStudio::Extension).to receive(:configure_osw) do |osw|
          osw[:measure_paths] = [LOCAL_MEASURES_DIR, gem_measure_dir]
        end

        fake_manager = instance_double(BOSS::ExternalMeasureRepoManager)
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
        allow(fake_manager).to receive(:local_measure_directories).and_return([LOCAL_MEASURES_DIR])
        allow(fake_manager).to receive(:resolved_measure_directories).and_return([external_measure_dir])

        osw_path = described_class.write_baseline_osw(xml_path, output_dir, nil, ASHRAE90_1)

        measure_paths = JSON.parse(File.read(osw_path), symbolize_names: true)[:measure_paths]
        expect(measure_paths.count(LOCAL_MEASURES_DIR)).to eq 1
      end
    end
  end

  describe 'running OSWs' do
    let(:runner) { instance_double(OpenStudio::Extension::Runner, run_osws: []) }
    let(:runner_options) { { run_simulations: true, verbose: false, num_parallel: 7, max_datapoints: Float::INFINITY } }

    before do
      allow(OpenStudio::Extension::Runner).to receive(:new).and_return(runner)
      allow(BOSS.BOSS_logger).to receive(:warn)
      allow(OpenStudio).to receive(:logFree)
    end

    def touch_osw(*parts)
      path = File.join(*parts, 'in.osw')
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, '{}')
      path
    end

    def write_report(dir, outcome, **extra)
      path = File.join(dir, 'baseline', 'baseline_report.json')
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate({ report_version: 1, outcome: }.merge(extra)))
      path
    end

    describe '.run_baseline_osw' do
      it 'runs only baseline/in.osw with the existing runner options and returns failures' do
        Dir.mktmpdir do |dir|
          baseline = touch_osw(dir, 'baseline')
          write_report(dir, 'written')
          touch_osw(dir, 'scenarios', 'Scenario1')
          allow(runner).to receive(:run_osws).and_return(['failed'])

          expect(described_class.run_baseline_osw(dir)).to eq ['failed']
          expect(OpenStudio::Extension::Runner).to have_received(:new).with(Dir.pwd, [], runner_options)
          expect(runner).to have_received(:run_osws).with([baseline])
        end
      end

      it 'raises the existing error without building a runner when the baseline is missing' do
        Dir.mktmpdir do |dir|
          expect { described_class.run_baseline_osw(dir) }
            .to raise_error(BOSS::BaselineError, /BOSS\.Boss\.run_baseline_osw: .*write_baseline_osw/)
          expect(OpenStudio::Extension::Runner).not_to have_received(:new)
        end
      end

      it 'raises the existing error when the report says written but in.osw is gone' do
        Dir.mktmpdir do |dir|
          write_report(dir, 'written')
          expect { described_class.run_baseline_osw(dir) }
            .to raise_error(BOSS::BaselineError, /BOSS\.Boss\.run_baseline_osw: .*write_baseline_osw/)
          expect(OpenStudio::Extension::Runner).not_to have_received(:new)
        end
      end

      it 'refuses an in.osw that has no baseline_report.json' do
        Dir.mktmpdir do |dir|
          touch_osw(dir, 'baseline')
          report = File.join(dir, 'baseline', 'baseline_report.json')
          expect { described_class.run_baseline_osw(dir) }
            .to raise_error(BOSS::BaselineError, /\A#{Regexp.escape(report)} does not exist, so BOSS can't tell/) { |e| expect(e.report_path).to be_nil }
          expect(OpenStudio::Extension::Runner).not_to have_received(:new)
        end
      end

      it 'refuses to run after a failed write, naming the report, even with an in.osw left in place' do
        Dir.mktmpdir do |dir|
          touch_osw(dir, 'baseline')
          report = write_report(dir, 'failed', failure: { stage: 'hvac_plan', message: 'Detailed HVAC required' })
          message = /failed \(stage hvac_plan\), so there is no baseline to run\. Fix what #{Regexp.escape(report)} lists/
          expect { described_class.run_baseline_osw(dir) }
            .to raise_error(BOSS::BaselineError, message) { |e| expect([e.stage, e.report_path]).to eq ['run', report] }
          expect(OpenStudio::Extension::Runner).not_to have_received(:new)
        end
      end

      it 'refuses a report that is not JSON' do
        Dir.mktmpdir do |dir|
          touch_osw(dir, 'baseline')
          report = write_report(dir, 'written')
          File.write(report, '{')
          expect { described_class.run_baseline_osw(dir) }.to raise_error(BOSS::BaselineError, /is not valid JSON/)
        end
      end

      ['[]', 'null', '"written"', '1'].each do |content|
        it "refuses a report that is JSON but not an object (#{content})" do
          Dir.mktmpdir do |dir|
            touch_osw(dir, 'baseline')
            report = write_report(dir, 'written')
            File.write(report, content)
            message = "#{report} is not a BOSS baseline report (expected a JSON object). Write the baseline again with `write_baseline_osw`."
            expect { described_class.run_baseline_osw(dir) }
              .to raise_error(BOSS::BaselineError, message) { |e| expect([e.stage, e.report_path]).to eq ['run', report] }
            expect(OpenStudio::Extension::Runner).not_to have_received(:new)
          end
        end
      end
    end
  end
end
