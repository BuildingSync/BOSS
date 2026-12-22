# frozen_string_literal: true

require 'tmpdir'
require 'openstudio-standards'
require 'BOSS/constants'
require 'BOSS/boss'

RSpec.describe 'PrimarySchool L200 shared heating plant' do
  let(:file) { File.expand_path('../../files/v2.7.0/Reference-PrimarySchool-L200-Audit.xml', __dir__) }
  let(:weather) { openstudio_weather_file_path('USA_CO_Denver.Intl.AP.725650_TMY3.epw') }
  let(:reader) do
    doc = REXML::Document.new(File.read(file), ignore_whitespace_nodes: :all)
    BOSS::BuildingSyncReader.new(doc, weather, ASHRAE90_1)
  end
  let(:results) do
    BOSS::HvacConfigurationMatcher.new.match(reader.get_hvac_systems_xml, building: reader.building_xml)
  end
  let(:vavs) { results.select { |r| r.status == :match && r.measure == 'hvac_packaged_rooftop_vav_hw_reheat' } }

  it 'matches all seven conditioning deliveries independently of ventilation and exhaust' do
    expect(vavs.map(&:hvac_system_id)).to match_array(%w[VAV-Pod1 VAV-Pod2 VAV-Pod3 VAV-other])
    expect(vavs.map { |r| r.plant_ids[:heating_plant] }.uniq).to eq(['Boiler'])
    expect(vavs.map(&:group_key).uniq.size).to eq(4)
    packaged = results.select { |r| r.status == :match && r.measure == 'hvac_packaged_rooftop_ac' }
    expect(packaged.map(&:hvac_system_id)).to match_array(%w[PSZAC-Gym PSZAC-Kitchen PSZAC-Cafeteria])
    expect(results.select { |r| r.basis == :unused }.flat_map(&:record_ids)).not_to include('Boiler')
    expect(results.select { |r| r.status == :conflicting_input }).to be_empty
    expect(results.count { |r| r.status == :integrated }).to eq(25)
    expect(results.map { |r| r.record_ids.first }).to include('Exhaust-Bathroom', 'Exhaust-Kitchen')
  end

  # This test supplies named spaces, not a production crosswalk to the generated bar.
  # Read memberships independently of the HVACSystem/Delivery premises used in matching.
  def delivery_zones
    zones = Hash.new { |h, id| h[id] = [] }
    REXML::XPath.each(reader.building_xml, ".//*[local-name()='ThermalZone'][@ID]") do |zone|
      REXML::XPath.each(zone, "*[local-name()='DeliveryIDs']/*[local-name()='DeliveryID']") do |link|
        zones[link.attributes['IDref']] << zone.attributes['ID']
      end
    end
    zones
  end

  def prepare_zones(model, names)
    names.each_with_index do |name, i|
      points = OpenStudio::Point3dVector.new
      [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x + i * 12, y, 0) }
      zone = OpenStudio::Model::ThermalZone.new(model)
      zone.setName(name)
      OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get.setThermalZone(zone)
    end
  end

  def apply_step(model, step)
    wrapper = ApplyHvacTopologyToZoneScope.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    args = OpenStudio::Measure.convertOSArgumentVectorToMap(wrapper.arguments(model))
    step.fetch(:arguments).each do |name, value|
      argument = args[name.to_s].clone
      expect(argument.setValue(value)).to be(true)
      args[name.to_s] = argument
    end
    ok = wrapper.run(model, runner, args)
    expect(ok).to be(true), runner.result.errors.map(&:logMessage).join("\n")
    expect(runner.result.errors).to be_empty
  end

  def reload(model)
    Dir.mktmpdir do |dir|
      path = OpenStudio::Path.new(File.join(dir, 'school.osm'))
      expect(model.save(path, true)).to be(true)
      OpenStudio::Model::Model.load(path).get
    end
  end

  it 'builds four separate PVAV air systems with all central and terminal coils on one boiler after reload' do
    roots = BOSS::ExternalMeasureRepoManager.new.resolved_measure_directories
    root = roots.find { |dir| File.file?(File.join(dir, 'apply_hvac_topology_to_zone_scope/measure.rb')) }
    skip 'external measures are not installed (rake measures:install_external)' if root.nil?

    require File.join(root, 'apply_hvac_topology_to_zone_scope/measure.rb')
    require File.join(root, 'hvac_packaged_rooftop_vav_hw_reheat/measure.rb')
    model = OpenStudio::Model::Model.new
    keyed = HvacPackagedRooftopVavHwReheat.new.arguments(model).map(&:name).include?('heating_plant_id')
    # Older pins can demonstrate clean-model sharing only; the keyed measure must also
    # avoid an unrelated standards-named loop even when its temperature and fuel match.
    decoy = Standard.build('90.1-2019').model_add_hw_loop(model, 'NaturalGas').handle.to_s if keyed
    zones = delivery_zones
    memberships = vavs.map { |r| zones.fetch(r.record_ids.first).sort }
    expect(memberships.map(&:size).sort).to eq([5, 5, 5, 7])
    expect(memberships.flatten.uniq.size).to eq(22)
    prepare_zones(model, memberships.flatten)
    builder = BOSS::HvacStepBuilder.new
    vavs.zip(memberships).each do |result, names|
      binding = builder.build(result, operation: 'create', standards_template: '90.1-2019', zone_names: names)
      expect(binding.status).to eq(:bound)
      extra = JSON.parse(binding.step[:arguments].fetch(:topology_arguments_json, '{}'))
      expect(extra['heating_plant_id']).to eq(keyed ? 'Boiler' : nil)
      apply_step(model, binding.step)
    end

    saved = reload(model)
    air_loops = saved.getAirLoopHVACs
    expect(air_loops.map { |air| air.thermalZones.map(&:nameString).sort }).to match_array(memberships)
    central = air_loops.map do |air|
      coils = air.supplyComponents.map(&:to_CoilHeatingWater).select(&:is_initialized)
      expect(coils.size).to eq(1)
      coils.first.get
    end
    terminals = saved.getAirTerminalSingleDuctVAVReheats
    expect(terminals.size).to eq(22)
    coils = central + terminals.map { |terminal| terminal.reheatCoil.to_CoilHeatingWater.get }
    expect(coils.map { |coil| coil.handle.to_s }.uniq.size).to eq(26)
    plant = central.first.plantLoop.get
    expect(coils.map { |coil| coil.plantLoop.get.handle.to_s }.uniq).to eq([plant.handle.to_s])
    expect(plant.handle.to_s).not_to eq(decoy)
    expect(plant.additionalProperties.getFeatureAsString('buildingsync.heating_plant_id').get).to eq('Boiler') if keyed
    boilers = plant.supplyComponents.map(&:to_BoilerHotWater).select(&:is_initialized)
    expect(boilers.map { |boiler| boiler.get.fuelType }).to eq(['NaturalGas'])

    translator = OpenStudio::EnergyPlus::ForwardTranslator.new
    workspace = translator.translateModel(saved)
    expect(translator.errors.map(&:logMessage)).to be_empty
    served = workspace.getObjectsByType('ZoneHVAC:EquipmentConnections'.to_IddObjectType).map { |obj| obj.getString(0).get.upcase }
    expect(served).to match_array(memberships.flatten.map(&:upcase))
  end
end