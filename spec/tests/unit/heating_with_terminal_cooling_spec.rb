# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'tmpdir'
require 'rexml/document'
require 'BOSS/boss'
require 'BOSS/constants'

# Reads the NYC l200 fixture's HVACSystems and edits them in memory.
module TerminalCoolingFixture
  def hvac_systems(path)
    doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
    REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
  end

  def element(systems, id) = REXML::XPath.first(systems, ".//*[@ID='#{id}']")

  # Drops the heating delivery's CoolingSourceID and the PTAC delivery's HeatingSourceID, and the
  # NoCooling and NoHeating sources they reference.
  def absent_form(systems)
    [['Delivery-44989380', 'CoolingSourceID', 'CoolingSource-NoCooling'],
     ['Delivery-44989400', 'HeatingSourceID', 'HeatingSource-NoHeating']].each do |delivery_id, ref, source_id|
      delivery = element(systems, delivery_id)
      delivery.delete_element(delivery.elements["*[local-name()='#{ref}']"])
      element(systems, source_id).parent.delete_element(element(systems, source_id))
    end
    systems
  end

  def child(parent, name, text = nil, attrs = {})
    el = parent.add_element("auc:#{name}", attrs)
    el.text = text if text
    el
  end

  # Replaces the furnace with a hot-water boiler plant (fuel given) or electric resistance (fuel nil).
  def swap_heating(systems, fuel)
    source = element(systems, 'HeatingSource-44989520')
    type = source.elements['*[local-name()="HeatingSourceType"]']
    type.elements.delete_all('*')
    medium = source.elements['*[local-name()="HeatingMedium"]']
    if fuel
      child(type, 'SourceHeatingPlantID', nil, 'IDref' => 'HeatingPlant-1')
      medium.text = 'Hot water'
      source.elements['*[local-name()="PrimaryFuel"]'].text = fuel
      sys = element(systems, 'HVACSystemType-44989360')
      plant = child(child(child(REXML::Element.new('auc:Plants'), 'HeatingPlants'), 'HeatingPlant', nil, 'ID' => 'HeatingPlant-1'), 'Boiler')
      child(plant, 'BoilerType', 'Hot water')
      child(plant.parent, 'PrimaryFuel', fuel)
      sys.insert_before(sys.elements['*[local-name()="HeatingAndCoolingSystems"]'], plant.parent.parent.parent)
    else
      child(type, 'ElectricResistance')
      source.elements['*[local-name()="PrimaryFuel"]'].text = 'Electricity'
    end
  end

  def baseboard_delivery(systems)
    type = element(systems, 'Delivery-44989380').elements['*[local-name()="DeliveryType"]']
    type.elements.delete_all('*')
    child(child(child(type, 'ZoneEquipment'), 'Convection'), 'ConvectionType', 'Perimeter baseboard')
  end

  # Drops the furnace delivery and heats the PTAC delivery from the swapped HeatingSource.
  def hot_water_coil(systems)
    element(systems, 'Delivery-44989380').parent.delete_element(element(systems, 'Delivery-44989380'))
    element(systems, 'Delivery-44989400').elements['*[local-name()="HeatingSourceID"]'].add_attribute('IDref', 'HeatingSource-44989520')
    links = element(systems, 'OtherHVACSystemType-44989440').elements['*[local-name()="LinkedDeliveryIDs"]']
    links.delete_element(links.elements['*[@IDref="Delivery-44989380"]'])
  end

  # Turns the fixture's untyped ventilation record into an HRV or ERV linked to links, with an
  # Integration (nil leaves it absent).
  def make_recovery(systems, type, links, integration = nil)
    other = element(systems, 'OtherHVACSystemType-44989440')
    mv = REXML::XPath.first(other, "*[local-name()='OtherHVACType']/*[local-name()='MechanicalVentilation']")
    mv.insert_before(mv.elements[1], REXML::Element.new('auc:VentilationType').tap { |e| e.text = type })
    linked = other.elements["*[local-name()='LinkedDeliveryIDs']"]
    linked.elements.delete_all('*')
    links.each { |id| linked.add_element('auc:LinkedDeliveryID', 'IDref' => id) }
    other.insert_before(linked, REXML::Element.new('auc:Integration').tap { |e| e.text = integration }) if integration
    systems
  end
end

RSpec.describe 'Heating with terminal cooling' do
  include TerminalCoolingFixture

  files_dir = File.expand_path('../../files/v2.7.0', __dir__)
  l200_path = File.join(files_dir, 'l200_hvac', 'Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml')
  original_path = File.join(files_dir, 'Example_NYC_Energy_Efficiency_Report_Property_2.xml')

  def match_systems(systems) = BOSS::HvacConfigurationMatcher.new.match(systems)

  it 'finds one match from standard elements, plus a non-blocking note for the untyped ventilation record' do
    results = match_systems(hvac_systems(l200_path))
    expect(results.length).to eq 2
    result, note = results
    expect(result.status).to eq :match
    expect(result.measure).to eq 'hvac_heating_with_terminal_cooling'
    expect(result.measure_arguments).to eq('heating_source' => 'central_gas_furnace')
    expect(result.record_ids).to include('Delivery-44989380', 'Delivery-44989400', 'HeatingSource-44989520',
                                         'CoolingSource-44989500')
    expect(result.messages).to eq ['Generated: one constant-volume gas furnace air loop serving every zone in scope and supplying their ' \
                                   'outdoor air, and one cooling-only PTAC without outdoor air per zone in scope, including any zone ' \
                                   'without a thermostat. Not transferred: CoolingSource-44989500 Quantity 4.']
    expect(note).to have_attributes(status: :missing_input, blocking: false, basis: :doc,
                                    record_ids: ['OtherHVACSystemType-44989440', 'Delivery-44989380', 'Delivery-44989400'])
  end

  it 'does not match the original XML, whose sources are shared and DX type is unstated' do
    expect(match_systems(hvac_systems(original_path)).map(&:status)).not_to include(:match)
  end

  it 'does not match when the cooling source is not a PTAC' do
    systems = hvac_systems(l200_path)
    element(systems, 'CoolingSource-44989500').elements['.//*[local-name()="DXSystemType"]'].text = 'Split DX air conditioner'
    expect(match_systems(systems).map(&:configuration)).not_to include('Central furnace with cooling-only PTAC')
  end

  it 'does not match when the heating delivery references the PTAC cooling source' do
    systems = hvac_systems(l200_path)
    element(systems, 'Delivery-44989380').elements['*[local-name()="CoolingSourceID"]'].add_attribute('IDref', 'CoolingSource-44989500')
    expect(match_systems(systems).map(&:status)).not_to include(:match)
  end

  it 'fails a guard on a local-fan heating delivery' do
    systems = hvac_systems(l200_path)
    element(systems, 'Delivery-44989380').elements['.//*[local-name()="AirDeliveryType"]'].text = 'Local fan'
    result = match_systems(systems).first
    expect(result.status).to eq :conflicting_input
    expect(result.messages).to include('Delivery-44989380: Guard failed: A/AirDeliveryType')
  end

  describe 'baseboard and hot-water coil variants' do
    it 'maps hot water baseboard with cooling-only PTAC' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, 'Fuel oil no 2')
      baseboard_delivery(systems)
      result = match_systems(systems).first
      expect([result.status, result.configuration]).to eq [:match, 'Hot water baseboard with cooling-only PTAC']
      expect(result.measure_arguments).to eq('heating_source' => 'hot_water_baseboard', 'boiler_fuel' => 'FuelOilNo2')
      expect(result.record_ids).to include('HeatingPlant-1')
      expect(result.messages).to eq ['Generated: one hot-water baseboard and one cooling-only PTAC per zone in scope, including any ' \
                                     'zone without a thermostat, the baseboards on a new FuelOilNo2 boiler loop, the PTACs supplying ' \
                                     'outdoor air unless a DOAS or ventilation-only system is also planned. ' \
                                     'Not transferred: CoolingSource-44989500 Quantity 4.']
    end

    it 'maps electric baseboard with cooling-only PTAC' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, nil)
      baseboard_delivery(systems)
      result = match_systems(systems).first
      expect([result.status, result.configuration]).to eq [:match, 'Electric baseboard with cooling-only PTAC']
      expect(result.measure_arguments).to eq('heating_source' => 'electric_baseboard')
      expect(result.messages).to eq ['Generated: one electric baseboard and one cooling-only PTAC per zone in scope, including any ' \
                                     'zone without a thermostat, the PTACs supplying outdoor air unless a DOAS or ventilation-only ' \
                                     'system is also planned. Not transferred: CoolingSource-44989500 Quantity 4.']
    end

    it 'reports each source Quantity other than 1, which the baseboard pair does not use' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, nil)
      baseboard_delivery(systems)
      element(systems, 'HeatingSource-44989520').elements['*[local-name()="Quantity"]'].text = '3'
      element(systems, 'CoolingSource-44989500').elements['*[local-name()="Quantity"]'].text = '2.5'
      expect(match_systems(systems).first.messages.first)
        .to end_with('Not transferred: HeatingSource-44989520 Quantity 3, CoolingSource-44989500 Quantity 2.5.')
    end

    it 'reports no source Quantity when each is 1' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, nil)
      baseboard_delivery(systems)
      element(systems, 'HeatingSource-44989520').elements['*[local-name()="Quantity"]'].text = '1'
      element(systems, 'CoolingSource-44989500').elements['*[local-name()="Quantity"]'].text = '1'
      expect(match_systems(systems).first.messages.first).to end_with('ventilation-only system is also planned.')
    end

    it 'fails the HeatingMedium guard on electric baseboard with a steam medium' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, nil)
      baseboard_delivery(systems)
      element(systems, 'HeatingSource-44989520').elements['*[local-name()="HeatingMedium"]'].text = 'Steam'
      result = match_systems(systems).first
      expect([result.status, result.messages]).to eq [:conflicting_input, ['Delivery-44989380: Guard failed: HS/HeatingMedium']]
    end

    it 'maps a PTAC with a hot water coil' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, 'Natural gas')
      hot_water_coil(systems)
      results = match_systems(systems).select { |r| r.status == :match }
      expect(results.map(&:configuration)).to eq ['PTAC with hot water coil']
      expect(results.first.measure_arguments).to eq('heating_source' => 'hot_water_ptac_coil', 'boiler_fuel' => 'NaturalGas')
      expect(results.first.messages).to eq []
    end

    { 'hot_water_baseboard' => :baseboard_delivery, 'hot_water_ptac_coil' => :hot_water_coil }.each do |source, shape|
      it "plans #{source} with FuelOilNo1 in strict mode" do
        systems = hvac_systems(l200_path)
        swap_heating(systems, 'Fuel oil no 1')
        public_send(shape, systems)
        plan = BOSS::BaselineHvacPlanner.new(allow_approximations: false).plan(systems, '90.1-2019')
        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(JSON.parse(plan.steps.first[:arguments][:topology_arguments_json]))
          .to eq('heating_source' => source, 'boiler_fuel' => 'FuelOilNo1')
        expect(plan.note_entries.map { |n| n[:level] }).not_to include(:warn)
      end
    end
  end

  describe 'BOSS::Boss.write_baseline_osw' do
    it 'writes the topology steps and a baseline report' do
      Dir.mktmpdir do |dir|
        osw_path = BOSS::Boss.write_baseline_osw(l200_path, dir, openstudio_weather_file_path, ASHRAE90_1, require_detailed: ['hvac'])
        osw = JSON.parse(File.read(osw_path))
        step = osw['steps'].find { |s| s['measure_dir_name'] == 'apply_hvac_topology_to_zone_scope' }
        expect(JSON.parse(step['arguments']['topology_arguments_json'])).to eq('heating_source' => 'central_gas_furnace')
        typical = osw['steps'].find { |s| s['measure_dir_name'] == 'create_typical_building_from_model' }
        expect(typical['arguments']['add_hvac']).to be false
        report = JSON.parse(File.read(File.join(dir, 'baseline', 'baseline_report.json')))
        expect(report.values_at('outcome', 'settings')).to match ['written', include('require_detailed' => ['hvac'], 'allow_approximations' => true)]
        expect((hvac = report['hvac'])['status']).to eq 'topology'
        expect(hvac['steps']).to eq [{ 'measure_dir_name' => 'apply_hvac_topology_to_zone_scope',
                                       'topology_measure' => 'hvac_heating_with_terminal_cooling',
                                       'topology_arguments_json' => step['arguments']['topology_arguments_json'] },
                                     { 'measure_dir_name' => 'apply_standard_hvac_sizing_and_efficiency' }]
        expect(hvac['messages']).to eq []
        expect(hvac['notes'].map { |n| [n['level'], n['basis'], n['applied']] }).to eq [['info', nil, true], ['info', 'doc', true]]
        expect(hvac['notes'].last['text']).to include('OtherHVACSystemType-44989440', 'no VentilationType')
      end
    end

    it "raises with require_detailed ['hvac'] for the original XML, writing a failure report and removing the stale OSW" do
      Dir.mktmpdir do |dir|
        # An earlier topology write into the same folder.
        BOSS::Boss.write_baseline_osw(l200_path, dir, openstudio_weather_file_path, ASHRAE90_1)
        report_path = File.join(dir, 'baseline', 'baseline_report.json')
        message = /\ADetailed HVAC required \(--require-detailed hvac\), but the baseline would use create_typical HVAC because:\n  - /
        expect { BOSS::Boss.write_baseline_osw(original_path, dir, openstudio_weather_file_path, ASHRAE90_1, require_detailed: ['hvac']) }
          .to raise_error(BOSS::BaselineError, message) { |e| expect([e.stage, e.report_path]).to eq ['hvac_plan', report_path] }
        expect(Dir.children(dir)).to eq ['baseline']
        expect(Dir.children(File.join(dir, 'baseline'))).to eq ['baseline_report.json']
        report = JSON.parse(File.read(report_path))
        expect(report.values_at('outcome', 'input')).to eq ['failed', { 'path' => original_path, 'sha256' => Digest::SHA256.file(original_path).hexdigest }]
        expect(report['failure']['message'].lines.drop(1).map(&:chomp)).to eq(report['hvac']['messages'].map { |m| "  - #{m}" })
        expect([report['failure']['stage'], report['hvac']['status']]).to eq ['hvac_plan', 'fallback']
        expect { BOSS::Boss.run_baseline_osw(dir) }.to raise_error(BOSS::BaselineError, /failed \(stage hvac_plan\)/)
      end
    end
  end
end

RSpec.describe 'Heating with terminal cooling: exhaust air recovery' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)

  def match_systems(systems) = BOSS::HvacConfigurationMatcher.new.match(systems)

  it 'falls back for an electric baseboard pair with an HRV, naming the delivery' do
    systems = hvac_systems(l200_path)
    swap_heating(systems, nil)
    baseboard_delivery(systems)
    make_recovery(systems, 'Heat recovery ventilator', ['Delivery-44989380'])
    plan = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019')
    expect(plan.status).to eq :fallback
    expect(plan.messages).to eq ["Exhaust air heat / energy recovery (missing_input): Recovery ventilation has no Integration, and it can't " \
                                 "be inferred: Delivery 'Delivery-44989380' is not central air distribution. BOSS models recovery " \
                                 "only as 'Integrated with central air distribution'."]
  end

  # The furnace pair builds one shared furnace loop with outdoor air; its PTACs take none
  # (gem measure.rb:93-97, :141-167). ComStock adds recovery to that loop.
  describe 'on the furnace loop' do
    furnace = 'Delivery-44989380'
    ptac = 'Delivery-44989400'
    hrv = 'Heat recovery ventilator'
    central = 'Integrated with central air distribution'
    recovery_steps = ['apply_standard_hvac_sizing_and_efficiency', 'upgrade_hvac_exhaust_air_energy_or_heat_recovery']

    def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

    it 'plans an HRV linked to the furnace delivery with ComStock and the latent-0 step' do
      plan = plan(make_recovery(hvac_systems(l200_path), hrv, [furnace]))
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.first[:arguments]).to include(topology_measure: 'hvac_heating_with_terminal_cooling')
      expect(plan.steps.map { |s| s[:measure_dir_name] }.last(3)).to eq recovery_steps + ['modify_existing_heat_recovery']
      expect(plan.steps.last[:arguments]).to include(effectiveness_metric: 'latent_effectiveness', effectiveness: 0.0)
    end

    it 'retunes an ERV on the furnace loop with the ComStock ERV preset after recovery' do
      plan = plan(make_recovery(hvac_systems(l200_path), 'Energy recovery ventilator', [furnace]))
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |s| s[:measure_dir_name] }.last(3)).to eq recovery_steps + ['modify_existing_heat_recovery']
      expect(plan.steps.last[:arguments]).to eq(target_heat_exchanger_names: '*', effectiveness_metric: 'comstock_erv')
    end

    it 'blocks recovery linked to the PTAC delivery, and says to link the furnace delivery' do
      recovery = match_systems(make_recovery(hvac_systems(l200_path), hrv, [ptac])).last
      expect(recovery.status).to eq :conflicting_input
      expect(recovery.messages).to eq ["Delivery '#{ptac}' is a cooling-only PTAC paired with central furnace delivery '#{furnace}'. The PTACs take no " \
                                       'outdoor air in the model; all outdoor air goes through the furnace air loop, so recovery is modeled there. ' \
                                       "Link the recovery record to '#{furnace}' only."]
    end

    it 'gives the same advice for links to both deliveries with approximations off' do
      systems = make_recovery(hvac_systems(l200_path), hrv, [furnace, ptac], central)
      recovery = BOSS::HvacConfigurationMatcher.new(allow_approximations: false).match(systems).last
      expect(recovery.status).to eq :conflicting_input
      expect(recovery.messages.first).to include("Link the recovery record to '#{furnace}' only.")
    end
  end
end

# The pinned measure fixes buildingsync-measures-gem#12, so explicit baseboard pairs are plain
# matches with or without a DOAS; missing source references remain a separate policy choice.
RSpec.describe 'Heating with terminal cooling: baseboard heating priority without a DOAS' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)
  baseboards = {
    'Electric baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, nil), baseboard_delivery(s)] },
    'Hot water baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, 'Natural gas'), baseboard_delivery(s)] }
  }

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  def approximations(plan) = plan.note_entries.select { |n| n[:basis] == :approximation }

  baseboards.each do |configuration, shape|
    it "plans #{configuration} without a DOAS and without approximation warnings in either mode" do
      [true, false].each do |allow|
        systems = hvac_systems(l200_path)
        instance_exec(systems, &shape)
        result = plan(systems, allow_approximations: allow)

        expect(result.status).to eq(:topology), result.messages.join("\n")
        expect(result.steps.first[:arguments][:topology_measure]).to eq 'hvac_heating_with_terminal_cooling'
        expect(result.note_entries.map { |n| n[:level] }).not_to include(:warn)
        expect(approximations(result)).to eq []
      end
    end

    it "still rejects missing source references on #{configuration} in strict mode" do
      systems = hvac_systems(l200_path)
      instance_exec(systems, &shape)
      result = plan(absent_form(systems), allow_approximations: false)

      expect(result.status).to eq :fallback
      expect(result.messages.join("\n")).to include('add a CoolingSource with NoCooling and a HeatingSource with NoHeating')
    end
  end
end

# Builds small HVACSystems on Building B-1 with Sections S-A and S-B. Every HVACSystem has the
# NoHeating source HS-NH and the NoCooling source CS-NC, so its deliveries are heating-only or
# cooling-only by an explicit reference.
#
# The IDs in these tests are short. The first letters are the kind of record: D delivery, HS heating
# source, CS cooling source, HP boiler plant, H HVACSystem, O other system, S Section. The letter
# after the dash is the equipment: B baseboard, F furnace, P PTAC, E electric, W hot water.
module PairingBuilder
  def match_systems(systems, **options) = BOSS::HvacConfigurationMatcher.new(**options).match(systems)

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  # The result whose first record is the delivery id.
  def result_for(results, id) = results.find { |r| r.record_ids.first == id }

  # Links are [type, id] pairs, such as ['Section', 'S-A'].
  def prem(*links)
    return '' if links.empty?

    inner = links.group_by(&:first).map do |type, list|
      "<#{type}>#{list.map { |_, id| "<Linked#{type}ID IDref=\"#{id}\"/>" }.join}</#{type}>"
    end
    "<LinkedPremises>#{inner.join}</LinkedPremises>"
  end

  def electric(id)
    "<HeatingSource ID=\"#{id}\"><HeatingSourceType><ElectricResistance/></HeatingSourceType><PrimaryFuel>Electricity</PrimaryFuel></HeatingSource>"
  end

  def furnace(id)
    "<HeatingSource ID=\"#{id}\"><HeatingSourceType><Furnace/></HeatingSourceType><HeatingMedium>Air</HeatingMedium>" \
      '<PrimaryFuel>Natural gas</PrimaryFuel></HeatingSource>'
  end

  def hot_water(id, plant, fuel: nil)
    "<HeatingSource ID=\"#{id}\"><HeatingSourceType><SourceHeatingPlantID IDref=\"#{plant}\"/></HeatingSourceType>" \
      "<HeatingMedium>Hot water</HeatingMedium>#{"<PrimaryFuel>#{fuel}</PrimaryFuel>" if fuel}</HeatingSource>"
  end

  # Hot water boilers.
  def plants(*ids, fuel: 'Natural gas')
    boilers = ids.map do |id|
      "<HeatingPlant ID=\"#{id}\"><Boiler><BoilerType>Hot water</BoilerType></Boiler>" \
        "#{"<PrimaryFuel>#{fuel}</PrimaryFuel>" if fuel}</HeatingPlant>"
    end
    "<Plants><HeatingPlants>#{boilers.join}</HeatingPlants></Plants>"
  end

  def ptac_source(id)
    "<CoolingSource ID=\"#{id}\"><CoolingSourceType><DX><DXSystemType>Packaged terminal air conditioner (PTAC)</DXSystemType>" \
      '</DX></CoolingSourceType><PrimaryFuel>Electricity</PrimaryFuel></CoolingSource>'
  end

  def fan_coil(type)
    "<FanBased><FanBasedDistributionType><FanCoil><FanCoilType>#{type}</FanCoilType></FanCoil></FanBasedDistributionType></FanBased>"
  end

  # extra: more equipment in the same ZoneEquipment.
  def baseboard(id, source, *links, extra: '')
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><ZoneEquipment><Convection><ConvectionType>Perimeter baseboard</ConvectionType>" \
      "</Convection>#{extra}</ZoneEquipment></DeliveryType><HeatingSourceID IDref=\"#{source}\"/><CoolingSourceID IDref=\"CS-NC\"/></Delivery>"
  end

  def central(id, source, *links, air: 'Central fan', terminal: nil, reheat: 'None')
    terminal_xml = "<TerminalUnit>#{terminal}</TerminalUnit><ReheatSource>#{reheat}</ReheatSource>" if terminal
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><CentralAirDistribution><AirDeliveryType>#{air}</AirDeliveryType>#{terminal_xml}" \
      "</CentralAirDistribution></DeliveryType><HeatingSourceID IDref=\"#{source}\"/><CoolingSourceID IDref=\"CS-NC\"/></Delivery>"
  end

  def ptac(id, source, *links, heating: 'HS-NH', extra: '')
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><ZoneEquipment>#{extra}</ZoneEquipment></DeliveryType>" \
      "<HeatingSourceID IDref=\"#{heating}\"/><CoolingSourceID IDref=\"#{source}\"/></Delivery>"
  end

  def without_cooling_source(delivery) = delivery.sub('<CoolingSourceID IDref="CS-NC"/>', '')

  def without_heating_source(delivery) = delivery.sub('<HeatingSourceID IDref="HS-NH"/>', '')

  def ventilation(type) = "<MechanicalVentilation><VentilationType>#{type}</VentilationType></MechanicalVentilation>"

  def other_system(id, type_xml, *links, integration: nil)
    "<OtherHVACSystem ID=\"#{id}\"><OtherHVACType>#{type_xml}</OtherHVACType>#{"<Integration>#{integration}</Integration>" if integration}" \
      "<LinkedDeliveryIDs>#{links.map { |link| "<LinkedDeliveryID IDref=\"#{link}\"/>" }.join}</LinkedDeliveryIDs></OtherHVACSystem>"
  end

  def system(id, sources, deliveries, premises: [['Building', 'B-1']], zoning: 'Single zone', plant_xml: '', others: [])
    heating, cooling = sources.partition { |s| s.start_with?('<HeatingSource') }
    "<HVACSystem ID=\"#{id}\">#{plant_xml}<HeatingAndCoolingSystems><ZoningSystemType>#{zoning}</ZoningSystemType><HeatingSources>" \
      "#{heating.join}<HeatingSource ID=\"HS-NH\"><HeatingSourceType><NoHeating/></HeatingSourceType></HeatingSource></HeatingSources>" \
      "<CoolingSources>#{cooling.join}<CoolingSource ID=\"CS-NC\"><CoolingSourceType><NoCooling/></CoolingSourceType></CoolingSource>" \
      "</CoolingSources><Deliveries>#{deliveries.join}</Deliveries></HeatingAndCoolingSystems>" \
      "<OtherHVACSystems>#{others.join}</OtherHVACSystems>#{prem(*premises)}</HVACSystem>"
  end

  # whole: adds Section S-W, the building's 'Whole building' Section.
  # extra_building: adds an empty Building B-2 to Site-1, after the modeled B-1.
  def facility(*systems, whole: false, extra_building: false)
    sections = ['S-A', 'S-B'].map { |id| "<Section ID=\"#{id}\"><SectionType>Space function</SectionType><FloorAreas/></Section>" }
    sections << '<Section ID="S-W"><SectionType>Whole building</SectionType><FloorAreas/></Section>' if whole
    xml = '<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"><Buildings><Building ID="B-1">' \
          "<Sections>#{sections.join}</Sections></Building>#{'<Building ID="B-2"/>' if extra_building}</Buildings></Site></Sites>" \
          "<Systems><HVACSystems>#{systems.join}" \
          '</HVACSystems></Systems></Facility></Facilities></BuildingSync>'
    REXML::XPath.first(REXML::Document.new(xml), "//*[local-name()='HVACSystems']")
  end

  # One HVACSystem, H-1, on the whole building.
  def one_system(sources, deliveries, **options) = facility(system('H-1', sources, deliveries, **options))
end

RSpec.describe 'Heating with terminal cooling: checks on each half of a pair' do
  include PairingBuilder

  # A furnace delivery D-F and a PTAC delivery D-P.
  def match_furnace_pair(furnace_delivery, ptac_delivery: ptac('D-P', 'CS-P'), source: furnace('HS-F'), zoning: 'Single zone')
    match_systems(one_system([source, ptac_source('CS-P')], [furnace_delivery, ptac_delivery], zoning:)).first
  end

  def match_electric_pair(baseboard_delivery)
    match_systems(one_system([electric('HS-E'), ptac_source('CS-P')], [baseboard_delivery, ptac('D-P', 'CS-P')])).first
  end

  it 'does not pair a VAV furnace without reheat, and names the heating delivery' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'VAV terminal box not fan powered no reheat'))
    expect(result).to have_attributes(status: :not_mappable, configuration: 'VAV without terminal reheat')
    expect(result.record_ids).to include('D-F', 'D-P')
    expect(result.messages.first).to include('heating delivery D-F', 'not paired into Central furnace with cooling-only PTAC')
  end

  it 'does not pair a constant-volume furnace with reheat' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'CAV terminal box with reheat'))
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Multizone CAV / CAV with terminal reheat')
  end

  it 'does not pair a furnace with fan-powered VAV boxes and local gas reheat' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'VAV terminal box fan powered with reheat', reheat: 'Local gas'))
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Unsupported VAV terminal / reheat pairing')
  end

  it 'pairs a multi-zone constant-volume furnace without reheat, which the measure builds' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'CAV terminal box no reheat'), zoning: 'Multi zone')
    expect(result).to have_attributes(status: :match, configuration: 'Central furnace with cooling-only PTAC')
  end

  it 'fails on a furnace terminal unit the measure does not build' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'Powered induction unit'))
    expect(result).to have_attributes(status: :conflicting_input, messages: ['D-F: Guard failed: A/TerminalUnit'])
  end

  it 'fails on an unknown zoning type' do
    result = match_furnace_pair(central('D-F', 'HS-F'), zoning: 'Unknown')
    expect(result).to have_attributes(status: :conflicting_input, messages: ['D-F: Guard failed: HC/ZoningSystemType'])
  end

  it 'fails on more than one furnace, since the measure builds one shared furnace loop' do
    three = furnace('HS-F').sub('</HeatingSource>', '<Quantity>3</Quantity></HeatingSource>')
    result = match_furnace_pair(central('D-F', 'HS-F'), source: three)
    expect(result).to have_attributes(status: :conflicting_input, messages: ['D-F: Guard failed: HS/Quantity'])
  end

  it 'reports a delivery that fits two unsupported configurations as conflicting' do
    result = match_furnace_pair(central('D-F', 'HS-F', air: 'Low pressure under floor', terminal: 'VAV terminal box fan powered no reheat'))
    expect(result).to have_attributes(status: :conflicting_input, configuration: 'Central furnace with cooling-only PTAC')
    expect(result.messages).to eq ['Delivery D-F matches more than one configuration: ' \
                                   'VAV without terminal reheat, Underfloor air distribution']
  end

  it 'does not pair a PTAC delivery that has a mini-split, and names the cooling delivery' do
    result = match_furnace_pair(central('D-F', 'HS-F'), ptac_delivery: ptac('D-P', 'CS-P', extra: fan_coil('Mini-split')))
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Split / mini-split / multi-split heat pump')
    expect(result.messages.first).to include('cooling delivery D-P')
  end

  it 'gives one message per half when both are unsupported, and uses the heating configuration' do
    result = match_furnace_pair(central('D-F', 'HS-F', terminal: 'VAV terminal box not fan powered no reheat'),
                                ptac_delivery: ptac('D-P', 'CS-P', extra: fan_coil('Mini-split')))
    expect(result).to have_attributes(status: :not_mappable, configuration: 'VAV without terminal reheat')
    expect(result.messages).to match [include('heating delivery D-F'), include('cooling delivery D-P')]
  end

  it 'reports a broken plant reference on the furnace instead of pairing it' do
    broken = furnace('HS-F').sub('<Furnace/>', '<Furnace/><SourceHeatingPlantID IDref="HP-NOPE"/>')
    systems = one_system([broken, ptac_source('CS-P')], [central('D-F', 'HS-F'), ptac('D-P', 'CS-P')])
    result = result_for(match_systems(systems), 'D-F')
    expect(result.status).to eq :conflicting_input
    expect(result.messages.join).to include("'HP-NOPE' does not resolve")
  end

  it 'fails on a radiant floor beside a hot water baseboard' do
    radiant = '<Radiant><RadiantType>Radiant floor or ceiling</RadiantType></Radiant>'
    systems = one_system([hot_water('HS-W', 'HP-1'), ptac_source('CS-P')],
                         [baseboard('D-B', 'HS-W', extra: radiant), ptac('D-P', 'CS-P')], plant_xml: plants('HP-1'))
    expect(match_systems(systems).first).to have_attributes(status: :conflicting_input, messages: ['D-B: Z/Radiant must be absent'])
  end

  it 'fails on other zone equipment beside an electric baseboard' do
    result = match_electric_pair(baseboard('D-B', 'HS-E', extra: '<Other/>'))
    expect(result).to have_attributes(status: :conflicting_input, messages: ['D-B: Z/Other must be absent'])
  end

  it 'fails on a fan coil beside an electric baseboard' do
    result = match_electric_pair(baseboard('D-B', 'HS-E', extra: fan_coil('Fan coil 4 pipe')))
    expect(result).to have_attributes(status: :conflicting_input, configuration: 'Electric baseboard with cooling-only PTAC',
                                      messages: ['D-B: Z/FanBased/FanBasedDistributionType must be absent'])
  end
end

RSpec.describe 'Heating with terminal cooling: missing source references' do
  include PairingBuilder

  def furnace_pair(furnace_delivery, ptac_delivery, *more)
    one_system([furnace('HS-F'), ptac_source('CS-P')], [furnace_delivery, ptac_delivery, *more])
  end

  def furnace_without_cooling = without_cooling_source(central('D-F', 'HS-F'))

  def ptac_without_heating = without_heating_source(ptac('D-P', 'CS-P'))

  it 'reads both missing references as none, with a warning that names both' do
    systems = furnace_pair(furnace_without_cooling, ptac_without_heating)
    result = match_systems(systems).first
    expect(result).to have_attributes(status: :match, configuration: 'Central furnace with cooling-only PTAC', basis: :policy)
    expect(result.messages.last).to include('Delivery D-F has no CoolingSourceID and Delivery D-P has no HeatingSourceID',
                                            'reads the missing references as no cooling and no heating', 'Add both')

    planned = plan(systems)
    expect(planned.status).to eq :topology
    expect(planned.note_entries.last).to include(level: :warn, basis: :policy, applied: true)
  end

  it 'names only the PTAC when only its HeatingSourceID is missing' do
    result = match_systems(furnace_pair(central('D-F', 'HS-F'), ptac_without_heating)).first
    expect(result).to have_attributes(status: :match, basis: :policy)
    expect(result.messages.last).to start_with('Delivery D-P has no HeatingSourceID; BOSS reads the missing reference as no heating')
    expect(result.messages.last).to include('Add one')
  end

  it 'names only the furnace when only its CoolingSourceID is missing' do
    result = match_systems(furnace_pair(furnace_without_cooling, ptac('D-P', 'CS-P'))).first
    expect(result).to have_attributes(status: :match, basis: :policy)
    expect(result.messages.last).to start_with('Delivery D-F has no CoolingSourceID; BOSS reads the missing reference as no cooling')
  end

  it 'says what to add when approximations are off' do
    result = match_systems(furnace_pair(furnace_without_cooling, ptac_without_heating), allow_approximations: false).first
    expect(result).to have_attributes(status: :missing_input, configuration: 'Central furnace with cooling-only PTAC', blocking: nil)
    expect(result.messages.first).to include('Missing D-F/CoolingSourceID, D-P/HeatingSourceID',
                                             'add a CoolingSource with NoCooling and a HeatingSource with NoHeating')
  end

  it 'reads an economizer-only delivery on the same furnace as controls of the furnace delivery' do
    economizer = '<Delivery ID="D-ECON"><DeliveryType><ZoneEquipment><FanBased><AirSideEconomizer/></FanBased></ZoneEquipment>' \
                 '</DeliveryType><HeatingSourceID IDref="HS-F"/></Delivery>'
    pair, note = match_systems(furnace_pair(furnace_without_cooling, ptac_without_heating, economizer))
    expect(pair).to have_attributes(status: :match, record_ids: include('D-F', 'D-P'))
    expect(note).to have_attributes(configuration: 'Economizer-only delivery', blocking: false, record_ids: ['D-ECON', 'D-F'])
    expect(note.messages.first).to include('the same heating source and no cooling source')
  end
end

# The boiler fuel comes from the boiler's PrimaryFuel, or else from the HeatingSource's.
RSpec.describe 'Heating with terminal cooling: boiler fuel' do
  include PairingBuilder

  def match_baseboard(boiler_fuel, source_fuel)
    match_systems(one_system([hot_water('HS-W', 'HP-1', fuel: source_fuel), ptac_source('CS-P')],
                             [baseboard('D-B', 'HS-W'), ptac('D-P', 'CS-P')], plant_xml: plants('HP-1', fuel: boiler_fuel))).first
  end

  def match_ptac_coil(boiler_fuel, source_fuel)
    match_systems(one_system([hot_water('HS-W', 'HP-1', fuel: source_fuel), ptac_source('CS-P')],
                             [ptac('D-P', 'CS-P', heating: 'HS-W')], plant_xml: plants('HP-1', fuel: boiler_fuel))).first
  end

  it 'reads Fuel oil no 1 from the boiler and the HeatingSource' do
    expect(match_baseboard('Fuel oil no 1', 'Fuel oil no 1').measure_arguments['boiler_fuel']).to eq 'FuelOilNo1'
  end

  it 'reads Fuel oil no 1 from the boiler only' do
    expect(match_baseboard('Fuel oil no 1', nil).measure_arguments['boiler_fuel']).to eq 'FuelOilNo1'
  end

  it 'reads Fuel oil no 1 from the HeatingSource only' do
    expect(match_baseboard(nil, 'Fuel oil no 1').measure_arguments['boiler_fuel']).to eq 'FuelOilNo1'
  end

  it 'reads Liquid propane and Propane as the same fuel' do
    expect(match_baseboard('Liquid propane', 'Propane').measure_arguments['boiler_fuel']).to eq 'Propane'
  end

  it 'asks for a fuel when neither record has one' do
    result = match_baseboard(nil, nil)
    expect(result).to have_attributes(status: :missing_input, configuration: 'Hot water baseboard with cooling-only PTAC')
    expect(result.messages.first).to start_with('Missing boiler fuel: set PrimaryFuel on HeatingPlant HP-1 or HeatingSource HS-W')
  end

  it 'asks for a usable fuel when it is Unknown' do
    result = match_baseboard('Unknown', 'Unknown')
    expect(result.status).to eq :missing_input
    expect(result.messages.first).to include("Boiler fuel 'Unknown' (HeatingPlant HP-1)", 'Use Natural gas, Electricity, Fuel oil no 1, Fuel oil no 2 or Propane.')
  end

  it 'rejects a fuel the measure does not support, naming the record it came from' do
    result = match_baseboard(nil, 'Fuel oil no 5 and no 6')
    expect(result.status).to eq :not_mappable
    expect(result.messages.first).to start_with("Boiler fuel 'Fuel oil no 5 and no 6' (HeatingSource HS-W)")
  end

  it 'rejects district steam as district heating' do
    result = match_baseboard('District steam', nil)
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Steam / district / solar-thermal heating')
  end

  it 'fails when the boiler and the HeatingSource name different fuels' do
    result = match_baseboard('Natural gas', 'Electricity')
    expect(result.status).to eq :conflicting_input
    expect(result.messages.first).to include('D-B: Guard failed: HS/PrimaryFuel', "'Electricity' differs from its boiler")
  end

  it 'reads Fuel oil no 1 for a PTAC with a hot water coil from the boiler only' do
    expect(match_ptac_coil('Fuel oil no 1', nil).measure_arguments['boiler_fuel']).to eq 'FuelOilNo1'
  end

  it 'reads Fuel oil no 1 for a PTAC with a hot water coil from the HeatingSource only' do
    expect(match_ptac_coil(nil, 'Fuel oil no 1').measure_arguments['boiler_fuel']).to eq 'FuelOilNo1'
  end

  it 'asks for a fuel for a PTAC with a hot water coil' do
    expect(match_ptac_coil(nil, nil)).to have_attributes(status: :missing_input, configuration: 'PTAC with hot water coil')
  end

  it 'rejects district steam for a PTAC with a hot water coil' do
    expect(match_ptac_coil('District steam', nil))
      .to have_attributes(status: :not_mappable, configuration: 'Steam / district / solar-thermal heating')
  end

  it 'gives only the fuel reason for a PTAC with a hot water coil, which needs no heating delivery to pair with' do
    result = match_ptac_coil('Fuel oil no 5 and no 6', nil)
    expect(result.status).to eq :not_mappable
    expect(result.messages).to match [start_with("Boiler fuel 'Fuel oil no 5 and no 6' (HeatingPlant HP-1)")]
  end

  it 'fails when a PTAC with a hot water coil has two different fuels' do
    result = match_ptac_coil('Natural gas', 'Electricity')
    expect(result.status).to eq :conflicting_input
    expect(result.messages.first).to start_with('Guard failed: HS/PrimaryFuel')
  end
end

RSpec.describe 'Heating with terminal cooling: which deliveries pair' do
  include PairingBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']
  building = ['Building', 'B-1']

  def electric_system(*deliveries) = one_system([electric('HS-E'), ptac_source('CS-P')], deliveries)

  def topology_arguments(plan) = plan.steps.filter_map { |step| step[:arguments][:topology_arguments_json] }

  it 'pairs two baseboards on S-A and S-B with one PTAC delivery on the building' do
    systems = electric_system(baseboard('D-B1', 'HS-E', sa), baseboard('D-B2', 'HS-E', sb), ptac('D-P', 'CS-P'))
    results = match_systems(systems)
    expect(results.length).to eq 1
    expect(results.first).to have_attributes(status: :match, configuration: 'Electric baseboard with cooling-only PTAC', basis: nil,
                                             record_ids: ['D-B1', 'D-B2', 'D-P', 'HS-E', 'CS-NC', 'HS-NH', 'CS-P'],
                                             group_key: [:delivery_pair, 'D-B1', 'D-B2', 'D-P'])
    expect(results.first.messages.last).to eq 'Heating deliveries D-B1, D-B2 and PTAC deliveries D-P serve the same premises together, ' \
                                              'so they are one configuration.'
    [true, false].each do |allow|
      planned = plan(systems, allow_approximations: allow)
      expect(planned.status).to eq(:topology), planned.messages.join("\n")
      expect(topology_arguments(planned)).to eq ['{"heating_source":"electric_baseboard"}']
    end
  end

  it 'pairs one baseboard on the building with PTAC deliveries on S-A and S-B' do
    results = match_systems(electric_system(baseboard('D-B', 'HS-E'), ptac('D-P1', 'CS-P', sa), ptac('D-P2', 'CS-P', sb)))
    expect(results.map(&:status)).to eq [:match]
    expect(results.first.group_key).to eq [:delivery_pair, 'D-B', 'D-P1', 'D-P2']
  end

  it 'pairs deliveries one-to-one by premises, and plans pairs with the same source as one step' do
    systems = electric_system(baseboard('D-B1', 'HS-E', sa), ptac('D-P1', 'CS-P', sa), baseboard('D-B2', 'HS-E', sb), ptac('D-P2', 'CS-P', sb))
    results = match_systems(systems)
    expect(results.map(&:group_key)).to eq [[:delivery_pair, 'D-B1', 'D-P1'], [:delivery_pair, 'D-B2', 'D-P2']]
    expect(results.map { |r| r.messages.length }).to eq [1, 1]
    expect(topology_arguments(plan(systems))).to eq ['{"heating_source":"electric_baseboard"}']
  end

  it 'pairs hot water baseboards on one boiler plant' do
    systems = one_system([hot_water('HS-W1', 'HP-1'), hot_water('HS-W2', 'HP-1'), ptac_source('CS-P')],
                         [baseboard('D-B1', 'HS-W1', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P', 'CS-P')], plant_xml: plants('HP-1'))
    result = match_systems(systems).first
    expect(result.status).to eq :match
    expect(result.measure_arguments).to eq('heating_source' => 'hot_water_baseboard', 'boiler_fuel' => 'NaturalGas')
    expect(result.record_ids.last).to eq 'HP-1'
  end

  it 'keeps a DOAS and its delivery out of a baseboard pair, and plans the pair, the DOAS, then sizing' do
    systems = one_system([electric('HS-E'), ptac_source('CS-P')],
                         [baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P'), central('D-V', 'HS-NH', terminal: 'CAV terminal box no reheat')],
                         others: [other_system('O-1', ventilation('Dedicated outdoor air system'), 'D-V', integration: 'Stand-alone')])
    pair, doas, *rest = match_systems(systems)
    expect(pair).to have_attributes(status: :match, group_key: [:delivery_pair, 'D-B', 'D-P'], air_loop: nil)
    expect(doas).to have_attributes(status: :match, measure: 'hvac_doas', record_ids: ['O-1', 'D-V'])
    expect(rest).to eq []
    expect(plan(systems).steps.map { |step| step[:arguments][:topology_measure] || step[:measure_dir_name] })
      .to eq ['hvac_heating_with_terminal_cooling', 'hvac_doas', 'apply_standard_hvac_sizing_and_efficiency']
  end

  describe 'two furnace deliveries and one PTAC delivery' do
    def furnace_system(*recovery_links)
      one_system([furnace('HS-F'), ptac_source('CS-P')],
                 [central('D-F1', 'HS-F', ['Section', 'S-A']), central('D-F2', 'HS-F', ['Section', 'S-B']), ptac('D-P', 'CS-P')],
                 others: [other_system('O-1', ventilation('Heat recovery ventilator'), *recovery_links)])
    end

    it 'share one air loop, and recovery linked to both furnace deliveries is planned' do
      systems = furnace_system('D-F1', 'D-F2')
      expect(match_systems(systems).first).to have_attributes(status: :match, air_loop: { layout: :shared, delivery_ids: ['D-F1', 'D-F2'] })
      planned = plan(systems)
      expect(planned.status).to eq(:topology), planned.messages.join("\n")
      expect(planned.steps.last[:measure_dir_name]).to eq 'modify_existing_heat_recovery'
    end

    it 'need recovery linked to both furnace deliveries' do
      expect(plan(furnace_system('D-F1')).messages).to include('Recovery ventilation does not serve deliveries D-F2.')
    end

    it 'do not accept recovery linked to the PTAC delivery' do
      expect(match_systems(furnace_system('D-F1', 'D-P')).last.messages.first)
        .to include("paired with central furnace deliveries 'D-F1', 'D-F2'", "Link the recovery record to 'D-F1', 'D-F2' only.")
    end
  end

  describe 'deliveries one measure call cannot keep apart' do
    it 'blocks baseboards on two boiler plants with one PTAC delivery' do
      systems = one_system([hot_water('HS-W1', 'HP-1'), hot_water('HS-W2', 'HP-2'), ptac_source('CS-P')],
                           [baseboard('D-B1', 'HS-W1', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P', 'CS-P')],
                           plant_xml: plants('HP-1', 'HP-2'))
      results = match_systems(systems)
      expect(results.length).to eq 1
      expect(results.first).to have_attributes(status: :conflicting_input, configuration: 'Hot water baseboard with cooling-only PTAC',
                                               record_ids: ['D-B1', 'D-B2', 'D-P', 'HP-1', 'HP-2'])
      expect(results.first.messages.first).to include('heating deliveries D-B1, D-B2 use different boiler plants (HP-1, HP-2)',
                                                      'Use one boiler plant for these deliveries.')
    end

    it 'blocks two pairs on two boiler plants, naming the pairs' do
      systems = one_system([hot_water('HS-W1', 'HP-1'), hot_water('HS-W2', 'HP-2'), ptac_source('CS-P')],
                           [baseboard('D-B1', 'HS-W1', sa), ptac('D-P1', 'CS-P', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P2', 'CS-P', sb)],
                           plant_xml: plants('HP-1', 'HP-2'))
      results = match_systems(systems)
      expect(results.map(&:status)).to eq [:conflicting_input]
      expect(results.first.messages.first).to include('the pairs D-B1 with D-P1; D-B2 with D-P2 use different boiler plants')
    end

    it 'blocks two furnaces with one PTAC delivery' do
      systems = one_system([furnace('HS-F1'), furnace('HS-F2'), ptac_source('CS-P')],
                           [central('D-F1', 'HS-F1', sa), central('D-F2', 'HS-F2', sb), ptac('D-P', 'CS-P')])
      results = match_systems(systems)
      expect(results.map(&:status)).to eq [:conflicting_input]
      expect(results.first.messages.first).to include('heating deliveries D-F1, D-F2 use different furnaces (HS-F1, HS-F2)',
                                                      'builds one furnace air loop per call', 'Use one furnace for these deliveries.')
    end

    it 'blocks baseboards that give one boiler plant different fuels' do
      systems = one_system([hot_water('HS-W1', 'HP-1', fuel: 'Natural gas'), hot_water('HS-W2', 'HP-1', fuel: 'Propane'), ptac_source('CS-P')],
                           [baseboard('D-B1', 'HS-W1', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P', 'CS-P')],
                           plant_xml: plants('HP-1', fuel: nil))
      result = match_systems(systems).first
      expect(result.status).to eq :conflicting_input
      expect(result.messages.first).to include("different boiler fuels (HeatingSource HS-W1 'Natural gas', HeatingSource HS-W2 'Propane')")
    end
  end

  describe 'premises that do not tell the pairs apart' do
    it 'blocks a pair on a Section beside a pair on its Building' do
      systems = electric_system(baseboard('D-B1', 'HS-E', sa), ptac('D-P1', 'CS-P', sa),
                                baseboard('D-B2', 'HS-E', building), ptac('D-P2', 'CS-P', building))
      results = match_systems(systems)
      expect(results.length).to eq 1
      expect(results.first).to have_attributes(status: :conflicting_input, configuration: 'Electric baseboard with cooling-only PTAC',
                                               record_ids: ['D-B1', 'D-P1', 'D-B2', 'D-P2'])
      expect(results.first.messages.first).to include('the pairs D-B1 with D-P1 (Section S-A); D-B2 with D-P2 (Building B-1) ' \
                                                      'serve overlapping premises')
    end

    it 'blocks two baseboards on the same building with one PTAC delivery' do
      results = match_systems(electric_system(baseboard('D-B1', 'HS-E'), baseboard('D-B2', 'HS-E'), ptac('D-P', 'CS-P')))
      expect(results.length).to eq 1
      expect(results.first).to have_attributes(status: :conflicting_input, record_ids: ['D-B1', 'D-B2', 'D-P'])
      expect(results.first.messages.first).to include('BOSS cannot tell which heating delivery goes with which PTAC delivery')
    end

    it 'blocks two PTAC deliveries on the same building with one baseboard' do
      results = match_systems(electric_system(baseboard('D-B', 'HS-E'), ptac('D-P1', 'CS-P'), ptac('D-P2', 'CS-P')))
      expect(results.first.status).to eq :conflicting_input
      expect(results.first.messages.first).to include('BOSS cannot tell which heating delivery goes with which PTAC delivery')
    end

    it 'blocks a furnace and a baseboard on different Sections with one PTAC delivery' do
      systems = one_system([furnace('HS-F'), electric('HS-E'), ptac_source('CS-P')],
                           [central('D-F', 'HS-F', sa), baseboard('D-B', 'HS-E', sb), ptac('D-P', 'CS-P')])
      results = match_systems(systems)
      expect(results.length).to eq 1
      expect(results.first).to have_attributes(status: :conflicting_input, configuration: 'Central furnace with cooling-only PTAC',
                                               record_ids: ['D-F', 'D-B', 'D-P'])
    end

    it "blocks baseboards when one links the 'Whole building' Section" do
      deliveries = [baseboard('D-B1', 'HS-E', ['Section', 'S-W']), baseboard('D-B2', 'HS-E', sa, sb), ptac('D-P', 'CS-P')]
      results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], deliveries), whole: true))
      expect(results.map(&:status)).to eq [:conflicting_input]
      expect(results.first.messages.first).to include('BOSS cannot tell which heating delivery goes with which PTAC delivery')
    end

    it 'says which Building a Site or a Facility was read as' do
      site = ['Site', 'Site-1']
      facility = ['Facility', 'F-1']
      result = match_systems(electric_system(baseboard('D-B1', 'HS-E', site), ptac('D-P1', 'CS-P', site),
                                             baseboard('D-B2', 'HS-E', facility), ptac('D-P2', 'CS-P', facility))).first
      expect(result.status).to eq :conflicting_input
      expect(result.messages.first).to include('D-B1 (Site Site-1, read as Building B-1), D-B2 (Facility F-1, read as Building B-1)')
    end
  end

  it 'still pairs beside an unrelated delivery with two CoolingSourceIDs, which keeps its own reason' do
    unrelated = '<Delivery ID="D-X"><DeliveryType><ZoneEquipment/></DeliveryType><HeatingSourceID IDref="HS-E"/>' \
                '<CoolingSourceID IDref="CS-P"/><CoolingSourceID IDref="CS-P"/></Delivery>'
    results = match_systems(electric_system(baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P'), unrelated))
    expect(results.map(&:status)).to eq [:match, :conflicting_input]
    expect(result_for(results, 'D-X').messages).to eq ['D-X/CoolingSourceID has 2 references; expected one']
  end

  describe 'Sections that cover the building beside a delivery on the Building' do
    def systems
      deliveries = [baseboard('D-B', 'HS-E', ['Building', 'B-1']), ptac('D-P', 'CS-P', ['Section', 'S-A'], ['Section', 'S-B'])]
      facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], deliveries), extra_building: true)
    end

    it 'pair when that building is the modeled one' do
      expect(match_systems(systems).map(&:status)).to eq [:match]
    end

    it 'do not pair without a modeled building' do
      results = BOSS::HvacConfigurationMatcher.new.match(systems, building: nil)
      expect(results.map(&:status)).to eq [:conflicting_input]
      expect(results.first.messages.first).to include('must serve the same premises')
    end

    it 'do not pair when another building is modeled' do
      hvac_systems = systems
      other_building = REXML::XPath.first(hvac_systems.document, "//*[@ID='B-2']")
      results = BOSS::HvacConfigurationMatcher.new.match(hvac_systems, building: other_building)
      expect(results.map(&:status)).to eq [:conflicting_input]
    end
  end
end

RSpec.describe 'Heating with terminal cooling: baseboard pairs with other records' do
  include PairingBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']

  def approximations(plan) = plan.note_entries.select { |n| n[:basis] == :approximation }

  def electric_pair(id, suffix, premises)
    system(id, [electric("HS-E#{suffix}"), ptac_source("CS-P#{suffix}")],
           [baseboard("D-B#{suffix}", "HS-E#{suffix}"), ptac("D-P#{suffix}", "CS-P#{suffix}")], premises: [premises])
  end

  it 'plans two same-argument electric pairs without an approximation warning in either mode' do
    [true, false].each do |allow|
      systems = facility(electric_pair('H-1', '1', sa), electric_pair('H-2', '2', sb))
      result = plan(systems, allow_approximations: allow)
      expect(result.status).to eq(:topology), result.messages.join("\n")
      expect(result.steps.first[:arguments][:topology_arguments_json]).to eq '{"heating_source":"electric_baseboard"}'
      expect(result.note_entries.map { |n| n[:level] }).not_to include(:warn)
      expect(approximations(result)).to eq []
    end
  end

  it 'still falls back for incompatible configurations without adding an obsolete priority note' do
    furnace_pair = system('H-2', [furnace('HS-F'), ptac_source('CS-P2')], [central('D-F', 'HS-F'), ptac('D-P2', 'CS-P2')], premises: [sb])
    result = plan(facility(electric_pair('H-1', '1', sa), furnace_pair))

    expect(result.status).to eq :fallback
    expect(result.messages.first).to start_with('Expected one conditioning configuration, found 2')
    expect(approximations(result)).to eq []
  end
end

RSpec.describe 'Heating with terminal cooling: why deliveries were not paired' do
  include PairingBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']

  def match_electric(*deliveries, **options)
    match_systems(one_system([electric('HS-E'), ptac_source('CS-P')], deliveries, **options))
  end

  it 'explains a baseboard without a PTAC delivery' do
    result = match_systems(one_system([electric('HS-E')], [baseboard('D-B', 'HS-E')])).first
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Baseboard / radiator')
    expect(result.messages.first).to include('only as the heating half of hvac_heating_with_terminal_cooling')
    expect(result.messages.last).to include('D-B is a heating-only electric baseboard delivery on Building B-1',
                                            'BOSS pairs it with a cooling-only PTAC delivery on the same premises')
    expect(result.messages.last).to end_with('H-1 has no other usable cooling-only PTAC delivery on those premises.')
  end

  it 'explains a PTAC without a heating delivery' do
    result = match_systems(one_system([ptac_source('CS-P')], [ptac('D-P', 'CS-P')])).first
    expect(result).to have_attributes(status: :not_mappable, configuration: 'Cooling-only PTAC')
    expect(result.messages.first).to include('only as the cooling half of hvac_heating_with_terminal_cooling')
    expect(result.messages.last).to include('D-P is a cooling-only PTAC delivery on Building B-1',
                                            'BOSS pairs it with a heating-only central gas furnace or perimeter baseboard delivery')
    expect(result.messages.last).to end_with('H-1 has no other usable heating-only delivery on those premises.')
  end

  it 'adds nothing to a furnace that matches Warm Air Furnace on its own' do
    results = match_systems(one_system([furnace('HS-F')], [central('D-F', 'HS-F', terminal: 'CAV terminal box no reheat')]))
    expect(results.length).to eq 1
    expect(results.first).to have_attributes(status: :match, configuration: 'Warm Air Furnace', messages: [])
  end

  it 'reports a furnace and a PTAC on different premises as one conflict, in place of the furnace match' do
    results = match_systems(one_system([furnace('HS-F'), ptac_source('CS-P')],
                                       [central('D-F', 'HS-F', sa, terminal: 'CAV terminal box no reheat'), ptac('D-P', 'CS-P', sb)]))
    expect(results.length).to eq 1
    expect(results.first).to have_attributes(status: :conflicting_input, configuration: 'Central furnace with cooling-only PTAC',
                                             record_ids: ['D-F', 'D-P'])
    expect(results.first.messages.first).to include('heating D-F (Section S-A); cooling-only PTAC D-P (Section S-B)',
                                                    'must serve the same premises')
  end

  describe 'when the other delivery has a broken reference' do
    it 'points a baseboard to a PTAC with a broken CoolingSourceID' do
      results = match_electric(baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-NOPE'))
      expect(result_for(results, 'D-P').messages).to eq ["D-P/CoolingSourceID 'CS-NOPE' does not resolve to a cooling_source"]
      expect(result_for(results, 'D-B').messages.last).to end_with('(D-P has its own conflict; see its reason).')
    end

    it 'points a baseboard to a PTAC with a broken HeatingSourceID' do
      results = match_electric(baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P', heating: 'HS-NOPE'))
      expect(result_for(results, 'D-P').messages).to eq ["D-P/HeatingSourceID 'HS-NOPE' does not resolve to a heating_source"]
      expect(result_for(results, 'D-B').messages.last).to end_with('(D-P has its own conflict; see its reason).')
    end

    it 'points a PTAC to a baseboard with a broken CoolingSourceID' do
      results = match_electric(baseboard('D-B', 'HS-E').sub('CS-NC', 'CS-NOPE'), ptac('D-P', 'CS-P'))
      expect(result_for(results, 'D-B').messages).to eq ["D-B/CoolingSourceID 'CS-NOPE' does not resolve to a cooling_source"]
      expect(result_for(results, 'D-P').messages.last).to end_with('(D-B has its own conflict; see its reason).')
    end

    it 'points a PTAC to a baseboard with a broken boiler plant, whose reason comes before its missing CoolingSourceID' do
      systems = one_system([hot_water('HS-W', 'HP-NOPE'), ptac_source('CS-P')],
                           [without_cooling_source(baseboard('D-B', 'HS-W')), ptac('D-P', 'CS-P')])
      results = match_systems(systems)
      expect(result_for(results, 'D-B').messages).to eq ["HeatingSourceType/SourceHeatingPlantID 'HP-NOPE' does not resolve to a heating_plant"]
      expect(result_for(results, 'D-P').messages.last).to end_with('(D-B has its own conflict; see its reason).')
    end
  end

  it 'explains a baseboard whose boiler does not make hot water' do
    systems = one_system([hot_water('HS-W', 'HP-1'), ptac_source('CS-P')],
                         [without_cooling_source(baseboard('D-B', 'HS-W')), ptac('D-P', 'CS-P')],
                         plant_xml: plants('HP-1').sub('Hot water', 'Steam'))
    results = match_systems(systems)
    expect(result_for(results, 'D-B').messages.first).to eq 'Missing Delivery/CoolingSourceID'
    expect(result_for(results, 'D-B').messages.last).to include('D-B is a heating-only delivery on Building B-1, but not one',
                                                                "or on a 'Hot water' boiler plant",
                                                                'did not pair it with cooling-only PTAC delivery D-P')
    expect(result_for(results, 'D-P').messages.last).to end_with('(D-B cannot be paired; see its reason).')
  end

  it 'explains a PTAC delivery that also has convection equipment' do
    convection = '<Convection><ConvectionType>Other</ConvectionType></Convection>'
    results = match_electric(baseboard('D-B', 'HS-E'), without_heating_source(ptac('D-P', 'CS-P', extra: convection)))
    expect(result_for(results, 'D-P').messages.first).to eq 'Missing Delivery/HeatingSourceID'
    expect(result_for(results, 'D-P').messages.last).to include('D-P is a cooling-only PTAC delivery on Building B-1, but not one',
                                                                'PTAC on ZoneEquipment with no Convection, Radiant or Other',
                                                                'did not pair it with heating-only delivery D-B')
    expect(result_for(results, 'D-B').messages.last).to end_with('(D-P cannot be paired; see its reason).')
  end

  it 'names the existing pair when a heating delivery is left over' do
    results = match_electric(baseboard('D-B1', 'HS-E'), baseboard('D-B2', 'HS-E', sa), ptac('D-P', 'CS-P'))
    expect(results.map(&:status)).to eq [:match, :not_mappable]
    expect(results.last.messages.last).to include('Every cooling-only PTAC delivery in H-1 is already paired (D-B1 with D-P)')
  end

  it 'does not call blocked pairs already paired' do
    systems = one_system([hot_water('HS-1', 'HP-1'), hot_water('HS-2', 'HP-2'), ptac_source('CS-P')],
                         [baseboard('D-B1', 'HS-1', sa), ptac('D-P1', 'CS-P', sa),
                          baseboard('D-B2', 'HS-2', sb), ptac('D-P2', 'CS-P', sb),
                          baseboard('D-B3', 'HS-1')], plant_xml: plants('HP-1', 'HP-2'))
    results = match_systems(systems)
    expect(results.map(&:status)).to eq [:conflicting_input, :not_mappable]
    expect(result_for(results, 'D-B3').messages.last).to end_with('no other usable cooling-only PTAC delivery on those premises.')
  end

  it 'asks for LinkedPremises when neither the deliveries nor their HVACSystem have them' do
    results = match_electric(baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P'), premises: [])
    expect(results.map(&:status)).to eq [:missing_input, :missing_input]
    expect(result_for(results, 'D-B').messages.last).to include('neither it nor HVACSystem H-1 has LinkedPremises',
                                                                'Link it and its cooling-only PTAC delivery')
    expect(result_for(results, 'D-P').messages.last).to include('Link it and its heating-only delivery')
  end

  it 'names the spot exhaust that took the baseboard' do
    results = match_electric(baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P'), others: [other_system('O-1', '<SpotExhaust/>', 'D-B')])
    expect(result_for(results, 'D-P').messages.last)
      .to include('heating-only partner D-B is linked by O-1 (SpotExhaust), which takes it out of conditioning')
  end

  it 'names the DOAS that took the PTAC' do
    results = match_systems(one_system([furnace('HS-F'), ptac_source('CS-P')], [central('D-F', 'HS-F'), ptac('D-P', 'CS-P')],
                                       others: [other_system('O-1', ventilation('Dedicated outdoor air system'), 'D-P')]))
    result = result_for(results, 'D-F')
    expect(result).to have_attributes(status: :missing_input, configuration: nil)
    expect(result.messages.last).to include('cooling-only PTAC partner D-P is linked by O-1 (MechanicalVentilation)')
  end

  describe 'a baseboard and a PTAC in different HVACSystems' do
    def systems
      facility(system('H-1', [electric('HS-E')], [baseboard('D-B', 'HS-E')]),
               system('H-2', [ptac_source('CS-P')], [ptac('D-P', 'CS-P')]))
    end

    it 'are not paired, and both say to use one HVACSystem' do
      results = match_systems(systems)
      expect(results.map(&:configuration)).to eq ['Baseboard / radiator', 'Cooling-only PTAC']
      results.each do |result|
        expect(result.messages.length).to eq 2
        expect(result.messages.first).to include('not on its own')
        expect(result.messages.last).to include('D-B (HVACSystem H-1) and cooling-only PTAC D-P (HVACSystem H-2) serve the same premises',
                                                'only within one HVACSystem (sources and deliveries must be local)',
                                                'Put the paired deliveries and their sources in one HVACSystem.')
      end
    end

    it 'do not mention an HVACSystem that is not planned' do
      planner = BOSS::BaselineHvacPlanner.new
      without_ptac = planner.plan(systems, '90.1-2019', exclude_system_ids: ['H-2'])
      expect(without_ptac.messages.join).to end_with('H-1 has no other usable cooling-only PTAC delivery on those premises.')
      without_baseboard = planner.plan(systems, '90.1-2019', include_system_ids: ['H-2'])
      expect(without_baseboard.messages.join).to end_with('H-2 has no other usable heating-only delivery on those premises.')
    end
  end
end
