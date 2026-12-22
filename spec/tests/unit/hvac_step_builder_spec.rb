# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'BOSS/constants'
require 'BOSS/external_measure_repo_manager'
require 'BOSS/hvac_configuration_matcher'
require 'BOSS/hvac_step_builder'

RSpec.describe BOSS::HvacStepBuilder do
  def match_result(premises, measure: 'hvac_ptac')
    BOSS::HvacConfigurationMatcher::Result.new(
      status: :match, configuration: 'Packaged Terminal Air Conditioner', measure: measure,
      hvac_system_id: 'HVAC-1', record_ids: ['D-1'], premises: premises, group_key: [:delivery, 'D-1'], messages: []
    )
  end

  let(:step_builder) { described_class.new }

  ['Building', 'Site', 'Facility'].each do |type|
    it "binds #{type} premises to all model zones through the runtime binding measure" do
      binding = step_builder.build(match_result([{ type: type, id: "#{type}-1" }]),
                                   operation: 'replace', standards_template: '90.1-2016')
      expect(binding.status).to eq(:bound)
      expect(binding.step).to eq(
        measure_dir_name: 'apply_hvac_topology_to_zone_scope',
        arguments: { topology_measure: 'hvac_ptac', operation: 'replace', zone_scope: 'all_model_zones',
                     standards_template: '90.1-2016' }
      )
    end
  end

  it 'returns missing input for zone or space premises instead of guessing names' do
    premises = [{ type: 'Building', id: 'B-1' }, { type: 'ThermalZone', id: 'TZ-1' }]
    binding = step_builder.build(match_result(premises), operation: 'create', standards_template: '90.1-2019')
    expect(binding.status).to eq(:missing_input)
    expect(binding.step).to be_nil
    expect(binding.messages.first).to include('ThermalZone TZ-1')
  end

  it 'binds any premises to explicit zone names as a JSON array' do
    premises = [{ type: 'ThermalZone', id: 'TZ-1' }]
    binding = step_builder.build(match_result(premises), operation: 'replace', standards_template: '90.1-2019',
                                                         zone_names: ['Office, East', 'Core', 'Core'])
    expect(binding.status).to eq(:bound)
    expect(binding.step[:arguments]).to eq(
      topology_measure: 'hvac_ptac', operation: 'replace', zone_scope: 'explicit_zone_names',
      zone_names_json: '["Office, East","Core"]', standards_template: '90.1-2019'
    )
  end

  it 'rejects empty or blank explicit zone names' do
    result = match_result([{ type: 'Building', id: 'B-1' }])
    [[], [''], [nil]].each do |names|
      expect { step_builder.build(result, operation: 'create', standards_template: '90.1-2019', zone_names: names) }
        .to raise_error(ArgumentError, /zone_names/)
    end
  end

  it 'forwards matcher measure arguments as topology_arguments_json' do
    result = match_result([{ type: 'Building', id: 'B-1' }], measure: 'hvac_packaged_rooftop_heat_pump')
    result.measure_arguments = { 'supplemental_heating_fuel' => 'NaturalGas' }
    binding = step_builder.build(result, operation: 'create', standards_template: '90.1-2019')
    expect(binding.step[:arguments][:topology_arguments_json]).to eq('{"supplemental_heating_fuel":"NaturalGas"}')
  end

  it 'forwards the PVAV boiler identity only to keyed create, without changing the matcher arguments' do
    result = match_result([{ type: 'Building', id: 'B-1' }], measure: 'hvac_packaged_rooftop_vav_hw_reheat')
    result.plant_ids = { heating_plant: 'HP-1', dx_condenser: 'CN-1' }
    result.measure_arguments = {}.freeze
    args = ->(op) { step_builder.build(result, operation: op, standards_template: '90.1-2019').step[:arguments] }
    allow(step_builder).to receive(:keyed_pvav?).and_return(true)
    expect(JSON.parse(args.call('create')[:topology_arguments_json])).to eq('heating_plant_id' => 'HP-1')
    expect(args.call('replace')).not_to have_key(:topology_arguments_json)
    allow(step_builder).to receive(:keyed_pvav?).and_return(false)
    expect(args.call('create')).not_to have_key(:topology_arguments_json)
  end

  it 'returns missing input when no premises are linked' do
    binding = step_builder.build(match_result([]), operation: 'create', standards_template: '90.1-2019')
    expect(binding.status).to eq(:missing_input)
  end

  it 'passes non-match matcher results through unchanged' do
    result = match_result([{ type: 'Building', id: 'B-1' }]).dup
    result.status = :mapping_gap
    result.messages = ['gap']
    binding = step_builder.build(result, operation: 'create', standards_template: '90.1-2019')
    expect(binding).to have_attributes(status: :mapping_gap, step: nil, messages: ['gap'])
  end

  it 'rejects templates and operations the topology measures do not support' do
    result = match_result([{ type: 'Building', id: 'B-1' }])
    expect { step_builder.build(result, operation: 'create', standards_template: 'DEER 2017') }
      .to raise_error(ArgumentError, /standards_template/)
    expect { step_builder.build(result, operation: 'delete', standards_template: '90.1-2019') }
      .to raise_error(ArgumentError, /operation/)
  end

  describe 'create-only measures' do
    building = [{ type: 'Building', id: 'B-1' }]
    message = 'hvac_heating_with_terminal_cooling can only create HVAC in zones that have none apart from a DOAS; ' \
              "operation 'replace' is not supported."

    [nil, ['Core']].each do |zone_names|
      it "returns not_mappable for replace #{zone_names ? 'with' : 'without'} explicit zone names" do
        binding = step_builder.build(match_result(building, measure: 'hvac_heating_with_terminal_cooling'),
                                     operation: 'replace', standards_template: '90.1-2019', zone_names:)
        expect(binding).to have_attributes(status: :not_mappable, step: nil, messages: [message])
      end
    end

    it 'still binds create' do
      binding = step_builder.build(match_result(building, measure: 'hvac_heating_with_terminal_cooling'),
                                   operation: 'create', standards_template: '90.1-2019')
      expect(binding.status).to eq(:bound)
      expect(binding.step[:arguments]).to include(topology_measure: 'hvac_heating_with_terminal_cooling', operation: 'create')
    end

    it 'lists the topology measures whose operation choices in the configured measure source are only create' do
      dirs = BOSS::ExternalMeasureRepoManager.new.resolved_measure_directories
      xmls = dirs.flat_map { |dir| Dir.glob(File.join(dir, 'hvac_*', 'measure.xml')) }
      skip 'no hvac_* topology measures in the configured measure source' if xmls.empty?

      create_only = xmls.select do |path|
        doc = REXML::Document.new(File.read(path))
        doc.get_elements("measure/arguments/argument[name='operation']/choices/choice/value").map(&:text) == ['create']
      end
      expect(create_only.map { |path| File.basename(File.dirname(path)) }.uniq).to eq(described_class::CREATE_ONLY_MEASURES)
    end
  end

  it 'matches the binding measure arguments in the configured measure source' do
    dirs = BOSS::ExternalMeasureRepoManager.new.resolved_measure_directories
    xml_path = dirs.map { |dir| File.join(dir, described_class::BINDING_MEASURE, 'measure.xml') }.find { |p| File.file?(p) }
    skip 'apply_hvac_topology_to_zone_scope is not in the configured measure source' if xml_path.nil?

    doc = REXML::Document.new(File.read(xml_path))
    names = doc.get_elements('measure/arguments/argument/name').map(&:text)
    expect(names).to eq(['topology_measure', 'operation', 'zone_scope', 'zone_names_json', 'standards_template',
                         'topology_arguments_json'])
    scopes = doc.get_elements("measure/arguments/argument[name='zone_scope']/choices/choice/value").map(&:text)
    expect(scopes).to eq(['all_model_zones', 'conditioned_model_zones', 'explicit_zone_names'])
    topologies = doc.get_elements("measure/arguments/argument[name='topology_measure']/choices/choice/value").map(&:text)
    expect(topologies).to include('hvac_ptac', 'hvac_doas', 'hvac_vav_hw_reheat')
  end
end
