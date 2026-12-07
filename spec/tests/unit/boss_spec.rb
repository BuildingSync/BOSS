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

  def stub_measure_dirs(local:, external:, discovered:, scenario_only: [])
    allow(OpenStudio::Extension).to receive(:configure_osw) do |osw|
      osw[:measure_paths] = discovered
    end

    fake_manager = instance_double(BOSS::ExternalMeasureRepoManager)
    allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(fake_manager)
    allow(fake_manager).to receive(:local_measure_directories).and_return(local)
    allow(fake_manager).to receive(:resolved_measure_directories).and_return(external)
    allow(fake_manager).to receive(:resolved_measure_directories)
      .with(include_scenario_only: true, require_installed: true).and_return(external + scenario_only)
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
      { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { __SKIP__: true } },
      { measure_dir_name: 'set_electric_equipment_loads_by_epd', arguments: { __SKIP__: true } },
      { measure_dir_name: 'replace_baseline_windows', arguments: { __SKIP__: true } },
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
      { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { __SKIP__: false, lpd: 1.0 } },
      { measure_dir_name: 'set_electric_equipment_loads_by_epd', arguments: { __SKIP__: false, epd: 1.0 } },
      {
        measure_dir_name: 'replace_baseline_windows',
        arguments: { __SKIP__: false, window_pane_type: 'Double - No LowE - Clear - Aluminum', u_value_ip: '0.50', shgc: '0.39', vlt: '0.39' }
      },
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
          expect(Dir.children(File.join(output_dir, 'baseline')).sort).to eq ['hvac_mapping_report.json', 'in.osw']

          osw = JSON.parse(File.read(osw_path), symbolize_names: true)
          expect(osw[:steps]).to eq send(expected_steps)
          expect(osw.keys).to eq [:seed_file, :weather_file, :measure_paths, :file_paths, :run_directory, :steps, :name, :description]
          expect(osw.values_at(:seed_file, :weather_file, :run_directory, :name, :description)).to all(be_nil)
        end
      end
    end

    it 'raises the existing error for a missing XML file without writing output' do
      Dir.mktmpdir do |output_dir|
        missing = File.join(output_dir, 'missing.xml')
        expect { described_class.write_baseline_osw(missing, output_dir, nil, ASHRAE90_1) }
          .to raise_error(RuntimeError, "File '#{missing}' does not exist")
        expect(Dir.children(output_dir)).to be_empty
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

    { true => ['topology', []], false => ['fallback', [/row 83/]] }.each do |allow, (status, messages)|
      it "passes allow_approximations: #{allow} through to the planner and the report" do
        Dir.mktmpdir do |output_dir|
          described_class.write_baseline_osw(erv_path, output_dir, nil, ASHRAE90_1, allow_approximations: allow)
          report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'hvac_mapping_report.json')))
          expect(report).to include('status' => status, 'allow_approximations' => allow)
          expect(report['messages']).to match(messages.map { |m| a_string_matching(m) })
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
        report = JSON.parse(File.read(File.join(output_dir, 'baseline', 'hvac_mapping_report.json')))
        expect(report['status']).to eq 'topology'
        expect(report['notes'].map { |n| n['text'] }.join).to include("excludes building type 'FullServiceRestaurant'")
      end
    end

    it 'plans without a building type when the reader cannot determine one' do
      reader = instance_double(BOSS::BuildingSyncReader)
      allow(reader).to receive(:get_building_type_and_bar_division_method).and_raise(NoMethodError, "undefined method 'to_sym' for nil")
      expect(described_class.send(:baseline_building_type, reader)).to be_nil
      allow(reader).to receive(:get_building_type_and_bar_division_method).and_return([{ standards_building_type: {} }])
      expect(described_class.send(:baseline_building_type, reader)).to be_nil
    end

    it 'maps --no-allow_approximations on the CLI to allow_approximations: false' do
      require 'boss_cli'
      expect(described_class).to receive(:write_baseline_osw)
        .with(erv_path, 'out', nil, ASHRAE90_1, require_l200: false, allow_approximations: false).and_return('out/baseline/in.osw')
      expect { BOSS::CLI.start(['write_baseline_osw', erv_path, '-o', 'out', '--no-allow_approximations']) }
        .to output(%r{Baseline OSW written to: out/baseline/in.osw}).to_stdout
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
        [:key, :require_l200], [:key, :allow_approximations]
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

    it 'replaces create_typical HVAC with planned topology steps and adds gated topology measure paths' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency', 'hvac_ptac')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir],
                        scenario_only: [bsync_root])
      steps = [{ measure_dir_name: 'apply_hvac_topology_to_zone_scope', arguments: { topology_measure: 'hvac_ptac' } },
               { measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency', arguments: {} }]
      plan = BOSS::BaselineHvacPlanner::Plan.new(status: :topology, steps: steps, messages: [])
      allow_any_instance_of(BOSS::BaselineHvacPlanner).to receive(:plan).and_return(plan)

      osw = described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml'))
      names = osw[:steps].map { |step| step[:measure_dir_name] }
      typical = names.index('create_typical_building_from_model')

      expect(osw[:steps][typical][:arguments][:add_hvac]).to be false
      expect(names[typical + 1, 2]).to eq(steps.map { |step| step[:measure_dir_name] })
      expect(names - steps.map { |step| step[:measure_dir_name] }).to eq(all_measures_steps.map { |step| step[:measure_dir_name] })
      expect(osw[:measure_paths]).to include(bsync_root)
    end

    it 'raises before writing when a planned topology measure is not in measure_paths' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir],
                        scenario_only: [bsync_root])
      steps = [{ measure_dir_name: 'apply_hvac_topology_to_zone_scope', arguments: { topology_measure: 'hvac_ptac' } },
               { measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency', arguments: {} }]
      plan = BOSS::BaselineHvacPlanner::Plan.new(status: :topology, steps: steps, messages: [])
      allow_any_instance_of(BOSS::BaselineHvacPlanner).to receive(:plan).and_return(plan)

      expect { described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml')) }
        .to raise_error(StandardError, /not in measure_paths: hvac_ptac\. Run `bundle exec rake measures:install_external`/)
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
              scenario_only: true
        YAML
        # The outer before block stubs .new; build a real manager on a manifest whose repo is not installed.
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_call_original
        manager = BOSS::ExternalMeasureRepoManager.new(manifest_path: manifest, install_dir: File.join(dir, 'vendor'))
        allow(BOSS::ExternalMeasureRepoManager).to receive(:new).and_return(manager)
        allow(OpenStudio::Extension).to receive(:configure_osw) { |osw| osw[:measure_paths] = [gem_measure_dir] }

        # The small office level 2 example plans a topology baseline, so it needs the scenario_only repo.
        expect { described_class.send(:build_baseline_osw, build_reader('example-smalloffice-level2.xml')) }
          .to raise_error(StandardError, /'topology_repo' is not installed .*rake measures:install_external/)
        # A fallback baseline does not use the scenario_only repo.
        expect { described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml')) }
          .not_to raise_error
      end
    end

    it 'keeps fallback measure paths free of gated topology repos' do
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir],
                        scenario_only: ['/bsync/measures'])

      osw = described_class.send(:build_baseline_osw, build_reader('all_measures_applied_example.xml'))
      expect(osw[:steps]).to eq all_measures_steps
      expect(osw[:measure_paths]).not_to include('/bsync/measures')
    end

    it 'builds a PSZ-HP topology baseline for the small office level 2 example' do
      bsync_root = fake_measure_root('apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency',
                                     'hvac_packaged_rooftop_heat_pump')
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir],
                        scenario_only: [bsync_root])

      osw = described_class.send(:build_baseline_osw, build_reader('example-smalloffice-level2.xml'))
      names = osw[:steps].map { |step| step[:measure_dir_name] }
      typical = names.index('create_typical_building_from_model')

      expect(osw[:steps][typical][:arguments][:add_hvac]).to be false
      expect(names[typical + 1, 2]).to eq %w[apply_hvac_topology_to_zone_scope apply_standard_hvac_sizing_and_efficiency]
      expect(osw[:steps][typical + 1][:arguments]).to include(zone_scope: 'all_model_zones', operation: 'create')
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

  # Fix plan D4 logging: one planning block from the planner, then one populate block per step.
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
      stub_measure_dirs(local: [LOCAL_MEASURES_DIR], external: [external_measure_dir], discovered: [gem_measure_dir],
                        scenario_only: [fake_measure_root(*names)])
      lines = logged_lines(reader)

      planning = index_of(lines, ' planning baseline HVAC ')
      planned = index_of(lines, ' planned: detailed HVAC (topology). ')
      expect(lines[planning]).to start_with('I +++++').and end_with('+++++')
      # The reader's building-type and template lookups are not logged before the block.
      expect(lines[...planning]).to be_empty
      expect(lines[planning + 1, 3]).to eq ["I |\t- checking inputs...", "I |\t  1 HVACSystem; template 90.1-2019 (supported)",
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
    let(:runner_options) { { run_simulations: true, verbose: false, num_parallel: 7, max_to_run: Float::INFINITY } }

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

    describe '.run_baseline_osw' do
      it 'runs only baseline/in.osw with the existing runner options and returns failures' do
        Dir.mktmpdir do |dir|
          baseline = touch_osw(dir, 'baseline')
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
            .to raise_error(StandardError, /BOSS\.Boss\.run_baseline_osw: .*write_baseline_osw/)
          expect(OpenStudio::Extension::Runner).not_to have_received(:new)
        end
      end
    end
  end
end
