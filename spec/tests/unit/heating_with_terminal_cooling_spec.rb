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

  # The fixture pair's match text. Its furnace HeatingSource is guarded to Quantity 1, so only the
  # PTAC CoolingSource's recorded Quantity 4 is reported.
  FURNACE_PAIR_TEXT = 'Generated: one constant-volume gas furnace air loop serving every zone in scope and supplying their ' \
                      'outdoor air, and one cooling-only PTAC without outdoor air per zone in scope, including any zone ' \
                      'without a thermostat. Not transferred: CoolingSource-44989500 Quantity 4.'

  # Builds the absent-reference form #37 paired from the fixture's explicit form: drops the heating
  # delivery's CoolingSourceID (heating:) and/or the PTAC delivery's HeatingSourceID (cooling:), and
  # the NoCooling / NoHeating source each one referenced.
  def absent_form(systems, heating: true, cooling: true)
    [['Delivery-44989380', 'CoolingSourceID', 'CoolingSource-NoCooling', heating],
     ['Delivery-44989400', 'HeatingSourceID', 'HeatingSource-NoHeating', cooling]].each do |delivery_id, ref, source_id, drop|
      next unless drop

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
  # plant_fuel: and hs_fuel: set the boiler's and the HeatingSource's PrimaryFuel; nil omits it.
  def swap_heating(systems, fuel, plant_fuel: fuel, hs_fuel: fuel)
    source = element(systems, 'HeatingSource-44989520')
    type = source.elements['*[local-name()="HeatingSourceType"]']
    type.elements.delete_all('*')
    medium = source.elements['*[local-name()="HeatingMedium"]']
    if fuel
      child(type, 'SourceHeatingPlantID', nil, 'IDref' => 'HeatingPlant-1')
      medium.text = 'Hot water'
      source_fuel = source.elements['*[local-name()="PrimaryFuel"]']
      hs_fuel ? source_fuel.text = hs_fuel : source.delete_element(source_fuel)
      sys = element(systems, 'HVACSystemType-44989360')
      plant = child(child(child(REXML::Element.new('auc:Plants'), 'HeatingPlants'), 'HeatingPlant', nil, 'ID' => 'HeatingPlant-1'), 'Boiler')
      child(plant, 'BoilerType', 'Hot water')
      child(plant.parent, 'PrimaryFuel', plant_fuel) if plant_fuel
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

  # Turns the fixture's untyped ventilation record into a stand-alone ventilation system of type on
  # its own single-duct CAV delivery D-V, which references NoHeating and NoCooling sources: its own
  # (HS-V, CS-V) or, with shared: true, the pair's explicit-form ones.
  def add_ventilation(systems, type, shared: false)
    hc = element(systems, 'HVACSystemType-44989360').elements['*[local-name()="HeatingAndCoolingSystems"]']
    heating, cooling = shared ? ['HeatingSource-NoHeating', 'CoolingSource-NoCooling'] : ['HS-V', 'CS-V']
    unless shared
      child(child(child(hc.elements['*[local-name()="HeatingSources"]'], 'HeatingSource', nil, 'ID' => heating), 'HeatingSourceType'), 'NoHeating')
      child(child(child(hc.elements['*[local-name()="CoolingSources"]'], 'CoolingSource', nil, 'ID' => cooling), 'CoolingSourceType'), 'NoCooling')
    end
    delivery = child(hc.elements['*[local-name()="Deliveries"]'], 'Delivery', nil, 'ID' => 'D-V')
    air = child(child(delivery, 'DeliveryType'), 'CentralAirDistribution')
    [['AirDeliveryType', 'Central fan'], ['TerminalUnit', 'CAV terminal box no reheat'], ['ReheatSource', 'None']].each do |name, text|
      child(air, name, text)
    end
    child(delivery, 'HeatingSourceID', nil, 'IDref' => heating)
    child(delivery, 'CoolingSourceID', nil, 'IDref' => cooling)
    other = element(systems, 'OtherHVACSystemType-44989440')
    other.elements.delete_all('*')
    child(child(child(other, 'OtherHVACType'), 'MechanicalVentilation'), 'VentilationType', type)
    child(other, 'Integration', 'Stand-alone')
    child(child(other, 'LinkedDeliveryIDs'), 'LinkedDeliveryID', nil, 'IDref' => 'D-V')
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
    expect(result.messages).to eq [TerminalCoolingFixture::FURNACE_PAIR_TEXT]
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

    # [HeatingSource Quantity, CoolingSource Quantity] (nil drops it) => the Not transferred suffix.
    {
      'a baseboard Quantity other than 1 beside the PTAC one' => [['3', '4'], ' Not transferred: HeatingSource-44989520 Quantity 3, ' \
                                                                              'CoolingSource-44989500 Quantity 4.'],
      'a non-integer PTAC Quantity' => [['1', '2.5'], ' Not transferred: CoolingSource-44989500 Quantity 2.5.'],
      'Quantity 1 on both sources' => [['1', '1'], ''],
      'no recorded Quantity, which is not read as 1' => [[nil, nil], '']
    }.each do |label, ((hs_quantity, cs_quantity), suffix)|
      it "reports recorded source quantities the baseboard pair does not use: #{label}" do
        systems = hvac_systems(l200_path)
        swap_heating(systems, nil)
        baseboard_delivery(systems)
        { 'HeatingSource-44989520' => hs_quantity, 'CoolingSource-44989500' => cs_quantity }.each do |id, quantity|
          source = element(systems, id)
          quantity ? source.elements['*[local-name()="Quantity"]'].text = quantity : source.delete_element('*[local-name()="Quantity"]')
        end
        result = match_systems(systems).first
        expect([result.status, result.blocking, result.basis]).to eq [:match, nil, nil]
        expect(result.messages).to eq ['Generated: one electric baseboard and one cooling-only PTAC per zone in scope, including any ' \
                                       'zone without a thermostat, the PTACs supplying outdoor air unless a DOAS or ventilation-only ' \
                                       "system is also planned.#{suffix}"]
      end
    end

    # Adds a second mechanism to the baseboard delivery's ZoneEquipment.
    def add_mechanism(zone, name, type = nil)
      if name == 'FanBased'
        fan = REXML::Element.new('auc:FanBased')
        child(child(child(fan, 'FanBasedDistributionType'), 'FanCoil'), 'FanCoilType', type)
        zone.insert_before(zone.elements.to_a.first, fan)
      else
        mechanism = child(zone, name)
        child(mechanism, 'RadiantType', type) if type
      end
    end

    # The same outcome in the explicit form and the absent form. With a NoCooling source, a radiant
    # floor or 4-pipe fan coil also fires the generic heating-only row; the pair names the extra
    # mechanism instead, as the absent form does.
    extra = [:conflicting_input, nil]
    {
      'radiant' => [nil, 'Radiant', 'Radiant floor or ceiling', extra, 'Delivery-44989380: Z/Radiant must be absent'],
      'other equipment' => [nil, 'Other', nil, extra, 'Delivery-44989380: Z/Other must be absent'],
      'a radiator' => [nil, 'Radiant', 'Radiator', extra, 'Delivery-44989380: Z/Radiant must be absent'],
      'a 4-pipe fan coil' => [nil, 'FanBased', 'Fan coil 4 pipe', extra, 'Delivery-44989380: Z/FanBased/FanBasedDistributionType must be absent'],
      'a mini-split fan coil' => [nil, 'FanBased', 'Mini-split', [:not_mappable, 'Split / mini-split / multi-split heat pump'],
                                  '(heating delivery Delivery-44989380)'],
      'a 2-pipe fan coil on hot water' => ['Natural gas', 'FanBased', 'Fan coil 2 pipe', [:not_mappable, 'Two-pipe / changeover fan coil'],
                                           '(heating delivery Delivery-44989380)'],
      'radiant on hot water' => ['Natural gas', 'Radiant', 'Radiant floor or ceiling', extra, 'Delivery-44989380: Z/Radiant must be absent']
    }.each do |label, (fuel, name, type, (status, row), message)|
      it "does not pair a baseboard delivery that also has #{label}, in either form" do
        [false, true].each do |absent_refs|
          systems = hvac_systems(l200_path)
          swap_heating(systems, fuel)
          add_mechanism(baseboard_delivery(systems).parent.parent, name, type)
          absent_form(systems) if absent_refs
          result = match_systems(systems).first
          expect(result.status).to eq status
          expect(result.configuration).to eq(row || 'Electric baseboard with cooling-only PTAC') if fuel.nil?
          expect(result.configuration).to eq(row) if row
          expect(result.messages.join(' ')).to include(message)
        end
      end
    end

    it 'fails the HeatingMedium guard on electric baseboard with a steam medium' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, nil)
      baseboard_delivery(systems)
      element(systems, 'HeatingSource-44989520').elements['*[local-name()="HeatingMedium"]'].text = 'Steam'
      result = match_systems(systems).first
      expect([result.status, result.messages]).to eq [:conflicting_input, ['Delivery-44989380: Guard failed: HS/HeatingMedium']]
    end

    { 'Electric baseboard with cooling-only PTAC' => nil, 'Hot water baseboard with cooling-only PTAC' => 'Natural gas' }.each do |configuration, fuel|
      it "pairs #{configuration} plainly in the explicit form, and by policy in the absent form" do
        outcomes = [false, true].product([true, false]).map do |absent, allow|
          systems = hvac_systems(l200_path)
          swap_heating(systems, fuel)
          baseboard_delivery(systems)
          absent_form(systems) if absent
          result = BOSS::HvacConfigurationMatcher.new(allow_approximations: allow).match(systems).first
          [result.status, result.configuration, result.basis]
        end
        expect(outcomes).to eq [[:match, configuration, nil], [:match, configuration, nil],
                                [:match, configuration, :policy], [:missing_input, configuration, nil]]
      end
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

    it 'maps a PTAC with a hot water coil as a plain match when approximations are not allowed' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, 'Natural gas')
      hot_water_coil(systems)
      result = BOSS::HvacConfigurationMatcher.new(allow_approximations: false).match(systems).find { |r| r.status == :match }
      expect([result.configuration, result.blocking, result.basis]).to eq ['PTAC with hot water coil', nil, nil]
    end

    # boiler_fuel comes from the boiler's PrimaryFuel, else the HeatingSource's; they must agree.
    # [boiler fuel, HeatingSource fuel] => [status, boiler_fuel or configuration override, message]
    supported = 'boiler_fuel supports only Natural gas, Electricity, Fuel oil no 2 or Propane.'
    {
      'Liquid propane' => [['Liquid propane', 'Liquid propane'], [:match, 'Propane', nil]],
      'Liquid propane on the boiler and Propane on the HeatingSource' => [['Liquid propane', 'Propane'], [:match, 'Propane', nil]],
      'a HeatingSource fuel and no boiler fuel' => [[nil, 'Natural gas'], [:match, 'NaturalGas', nil]],
      'a boiler fuel and no HeatingSource fuel' => [['Fuel oil no 2', nil], [:match, 'FuelOilNo2', nil]],
      'Fuel oil no 1' => [['Fuel oil no 1', 'Fuel oil no 1'],
                          [:not_mappable, nil, "Boiler fuel 'Fuel oil no 1' (HeatingPlant HeatingPlant-1): " \
                                               "hvac_heating_with_terminal_cooling's #{supported}"]],
      'an unsupported HeatingSource-only fuel' => [[nil, 'Fuel oil no 5 and no 6'],
                                                   [:not_mappable, nil,
                                                    "Boiler fuel 'Fuel oil no 5 and no 6' (HeatingSource HeatingSource-44989520)"]],
      'Other' => [['Other', 'Other'], [:not_mappable, nil, "Boiler fuel 'Other' (HeatingPlant HeatingPlant-1)"]],
      'District steam' => [['District steam', nil],
                           [:not_mappable, 'Steam / district / solar-thermal heating',
                            "Steam / district / solar-thermal heating: boiler fuel 'District steam' (HeatingPlant HeatingPlant-1)"]],
      'Unknown' => [['Unknown', 'Unknown'],
                    [:missing_input, nil, "Boiler fuel 'Unknown' (HeatingPlant HeatingPlant-1) does not identify a boiler_fuel. " \
                                          'Use Natural gas, Electricity, Fuel oil no 2 or Propane.']],
      'no fuel' => [[nil, nil], [:missing_input, nil, 'Missing boiler fuel: set PrimaryFuel on HeatingPlant HeatingPlant-1 or ' \
                                                      'HeatingSource HeatingSource-44989520.']],
      'disagreeing fuels' => [['Natural gas', 'Electricity'],
                              [:conflicting_input, nil, 'Guard failed: HS/PrimaryFuel. HeatingSource HeatingSource-44989520 PrimaryFuel ' \
                                                        "'Electricity' differs from its boiler, HeatingPlant HeatingPlant-1 PrimaryFuel 'Natural gas'."]]
    }.each do |label, ((plant_fuel, hs_fuel), (status, value, message))|
      { 'Hot water baseboard with cooling-only PTAC' => ->(systems) { baseboard_delivery(systems) },
        'PTAC with hot water coil' => ->(systems) { hot_water_coil(systems) } }.each do |configuration, shape|
        it "gives #{status} for #{configuration} with #{label}" do
          systems = hvac_systems(l200_path)
          swap_heating(systems, 'Natural gas', plant_fuel:, hs_fuel:)
          instance_exec(systems, &shape)
          result = match_systems(systems).first
          expect(result.status).to eq status
          if status == :match
            expect([result.configuration, result.measure_arguments['boiler_fuel'], result.basis]).to eq [configuration, value, nil]
            next
          end

          expect([result.configuration, result.blocking, result.basis]).to eq [value || configuration, nil, nil]
          # The pair prefixes conflicts with the heating delivery, as it does guard failures.
          prefix = status == :conflicting_input && configuration.start_with?('Hot water baseboard') ? 'Delivery-44989380: ' : ''
          expect(result.messages.length).to eq 1
          expect(result.messages.first).to start_with("#{prefix}#{message}")
        end
      end
    end

    it 'falls back for a hot-water baseboard pair whose boiler burns Fuel oil no 1, naming the fuel' do
      systems = hvac_systems(l200_path)
      swap_heating(systems, 'Fuel oil no 1')
      baseboard_delivery(systems)
      plan = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019')
      expect(plan.status).to eq :fallback
      expect(plan.messages.join("\n")).to include("Boiler fuel 'Fuel oil no 1' (HeatingPlant HeatingPlant-1)")
    end
  end

  describe 'BOSS::Boss.write_baseline_osw' do
    it 'writes the topology steps and a baseline report' do
      Dir.mktmpdir do |dir|
        osw_path = BOSS::Boss.write_baseline_osw(l200_path, dir, nil, ASHRAE90_1, require_detailed: ['hvac'])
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
        BOSS::Boss.write_baseline_osw(l200_path, dir, nil, ASHRAE90_1)
        report_path = File.join(dir, 'baseline', 'baseline_report.json')
        message = /\ADetailed HVAC required \(--require-detailed hvac\), but the baseline would use create_typical HVAC because:\n  - /
        expect { BOSS::Boss.write_baseline_osw(original_path, dir, nil, ASHRAE90_1, require_detailed: ['hvac']) }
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

  # These variants build no air loop (their PTACs ventilate themselves), so recovery has no host:
  # the linked zone-equipment deliveries keep the blocking reasons hvac_ptac gives.
  {
    'Electric baseboard with cooling-only PTAC' => [->(s) { [swap_heating(s, nil), baseboard_delivery(s)] },
                                                    ['Delivery-44989380', 'Delivery-44989400']],
    'Hot water baseboard with cooling-only PTAC' => [->(s) { [swap_heating(s, 'Natural gas'), baseboard_delivery(s)] },
                                                     ['Delivery-44989380', 'Delivery-44989400']],
    'PTAC with hot water coil' => [->(s) { [swap_heating(s, 'Natural gas'), hot_water_coil(s)] }, ['Delivery-44989400']]
  }.each do |configuration, (shape, deliveries)|
    it "gives #{configuration} no air loop, and blocks recovery on each of its deliveries" do
      systems = hvac_systems(l200_path)
      instance_exec(systems, &shape)
      expect(match_systems(systems).find { |r| r.status == :match }).to have_attributes(configuration:, air_loop: nil)

      links = deliveries.map { |id| [id] }
      links << deliveries if deliveries.length > 1
      links.product(['Integrated with central air distribution', nil]).each do |linked, integration|
        systems = hvac_systems(l200_path)
        instance_exec(systems, &shape)
        make_recovery(systems, 'Heat recovery ventilator', linked, integration)
        recovery = match_systems(systems).last
        if integration
          expect([recovery.status, recovery.messages]).to eq [:conflicting_input, linked.map { |id| "Delivery '#{id}' must be central air distribution" }]
        else
          expect(recovery.status).to eq :missing_input
          expect(recovery.messages.first).to start_with("Recovery ventilation has no Integration, and it can't be inferred: " \
                                                        "#{linked.map { |id| "Delivery '#{id}'" }.join(', ')}")
        end
      end
    end
  end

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

    it 'gives the pair a shared air loop that carries only the furnace delivery' do
      expect(match_systems(hvac_systems(l200_path)).first.air_loop).to eq(layout: :shared, delivery_ids: [furnace])
    end

    [nil, central].each do |integration|
      it "plans an HRV linked to the furnace delivery (Integration #{integration ? 'central' : 'absent'}) with ComStock and the latent-0 step" do
        systems = make_recovery(hvac_systems(l200_path), hrv, [furnace], integration)
        results = match_systems(systems)
        expect(results.map { |r| [r.status, r.measure, r.basis] }).to eq [[:match, 'hvac_heating_with_terminal_cooling', nil],
                                                                          [:match, 'upgrade_hvac_exhaust_air_energy_or_heat_recovery', :policy]]
        expect(results.last.messages.first.start_with?('Integration inferred')).to be integration.nil?
        plan = plan(systems)
        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.steps.first[:arguments]).to include(topology_measure: 'hvac_heating_with_terminal_cooling')
        expect(plan.steps.map { |s| s[:measure_dir_name] }.last(3)).to eq recovery_steps + ['modify_existing_heat_recovery']
      end
    end

    it 'leaves an ERV on the furnace loop to ComStock, with no latent-0 step' do
      plan = plan(make_recovery(hvac_systems(l200_path), 'Energy recovery ventilator', [furnace]))
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |s| s[:measure_dir_name] }.last(2)).to eq recovery_steps
    end

    it 'adds no kitchen and dining sentence for a PrimarySchool, since the furnace loop is shared' do
      plan = plan(make_recovery(hvac_systems(l200_path), hrv, [furnace]), building_type: 'PrimarySchool')
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      text = plan.note_entries.map { |n| n[:text] }.join(' ')
      expect(text).to include('Exhaust air heat / energy recovery')
      expect(text).not_to include('kitchen and dining zones have no audited recovery')
    end

    it 'falls back on row 83 when approximations are off' do
      plan = plan(make_recovery(hvac_systems(l200_path), hrv, [furnace]), allow_approximations: false)
      expect(plan.status).to eq :fallback
      expect(plan.messages).to eq ['Exhaust air heat / energy recovery (not_mappable): Exhaust air heat / energy recovery: no ' \
                                   'buildingsync-measures-gem measure (mapping doc row 83); BOSS models it with ComStock only when ' \
                                   'approximations are allowed.']
    end

    advice = "Delivery '#{ptac}' is a cooling-only PTAC paired with central furnace delivery '#{furnace}'. The PTACs take no " \
             'outdoor air in the model; all outdoor air goes through the furnace air loop, so recovery is modeled there. ' \
             "Link the recovery record to '#{furnace}' only."
    [[ptac], [furnace, ptac]].product([central, nil], [true, false]).each do |links, integration, allow|
      it "blocks recovery linked to #{links.join(' and ')} (Integration #{integration ? 'central' : 'absent'}, " \
         "approximations #{allow ? 'on' : 'off'}), advising the furnace delivery only" do
        systems = make_recovery(hvac_systems(l200_path), hrv, links, integration)
        recovery = BOSS::HvacConfigurationMatcher.new(allow_approximations: allow).match(systems).last
        expect([recovery.status, recovery.blocking, recovery.messages]).to eq [:conflicting_input, nil, [advice]]
        expect(plan(systems, allow_approximations: allow).status).to eq :fallback
      end
    end

    it 'writes ComStock and the latent-0 step into the report for an HRV on the furnace delivery' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'pair_hrv.xml')
        File.write(path, make_recovery(hvac_systems(l200_path), hrv, [furnace]).document.to_s)
        BOSS::Boss.write_baseline_osw(path, dir, nil, ASHRAE90_1, require_detailed: ['hvac'])
        hvac = JSON.parse(File.read(File.join(dir, 'baseline', 'baseline_report.json')))['hvac']
        expect(hvac['status']).to eq 'topology'
        expect(hvac['steps'].map { |s| s['measure_dir_name'] }).to eq ['apply_hvac_topology_to_zone_scope'] + recovery_steps + ['modify_existing_heat_recovery']
        expect(hvac['notes'].map { |n| [n['level'], n['basis']] }).to include(['warn', 'policy'])
      end
    end
  end
end

RSpec.describe 'Heating with terminal cooling: DOAS and Ventilation Only' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)
  ventilation = { 'Dedicated outdoor air system' => ['hvac_doas', 'Dedicated Outdoor Air System'],
                  'Supply only' => ['hvac_ventilation_only', 'Ventilation Only'] }
  # The sources that build no air loop: their PTACs take no outdoor air once a DOAS is planned.
  shapes = {
    'Electric baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, nil), baseboard_delivery(s)] },
    'Hot water baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, 'Natural gas'), baseboard_delivery(s)] },
    'PTAC with hot water coil' => ->(s) { [swap_heating(s, 'Natural gas'), hot_water_coil(s)] }
  }

  def plan(systems, operation: 'create') = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019', operation:)

  shapes.each do |configuration, shape|
    ventilation.each do |type, (measure, _)|
      it "plans #{configuration} with a stand-alone #{type}: conditioning, #{measure}, sizing" do
        systems = hvac_systems(l200_path)
        instance_exec(systems, &shape)
        result = plan(add_ventilation(systems, type))

        expect(result.status).to eq(:topology), result.messages.join("\n")
        expect(result.steps.map { |s| s[:arguments][:topology_measure] || s[:measure_dir_name] }).to eq(
          ['hvac_heating_with_terminal_cooling', measure, 'apply_standard_hvac_sizing_and_efficiency']
        )
      end
    end
  end

  ventilation.each do |type, (_, name)|
    it "falls back for the central furnace pair with a stand-alone #{type}, citing mapping doc line 96" do
      result = plan(add_ventilation(hvac_systems(l200_path), type))

      expect(result.status).to eq(:fallback)
      expect(result.messages).to eq(["#{name} cannot be added to Central furnace with cooling-only PTAC: the furnace air loop " \
                                     'already serves every zone in scope and supplies their outdoor air, and a separate ' \
                                     'ventilation loop cannot share zones with an air loop (mapping doc line 96).'])
    end
  end

  # The DOAS delivery is claimed as a ventilation delivery before pairing, so the NoHeating and
  # NoCooling sources it references (its own, or the pair's explicit-form ones) never make it a
  # pairing candidate, in either pair form.
  { 'Central furnace with cooling-only PTAC' => ->(_) {} }.merge(shapes.first(1).to_h).each do |configuration, shape|
    [[false, false], [false, true], [true, false]].each do |absent, shared|
      it "keeps #{configuration} (#{absent ? 'absent' : 'explicit'} form) apart from a DOAS delivery on " \
         "#{shared ? "the pair's" : 'its own'} NoHeating and NoCooling sources" do
        systems = hvac_systems(l200_path)
        instance_exec(systems, &shape)
        absent_form(systems) if absent
        pair, doas, *rest = BOSS::HvacConfigurationMatcher.new.match(add_ventilation(systems, 'Dedicated outdoor air system', shared:))

        expect(rest).to eq([])
        expect(pair).to have_attributes(status: :match, configuration:, basis: absent ? :policy : nil,
                                        group_key: [:delivery_pair, 'Delivery-44989380', 'Delivery-44989400'])
        expect(pair.record_ids & ['D-V', 'HS-V', 'CS-V']).to eq([])
        expect(doas).to have_attributes(status: :match, measure: 'hvac_doas', record_ids: ['OtherHVACSystemType-44989440', 'D-V'])
      end
    end
  end

  shapes.keys.unshift('Central furnace with cooling-only PTAC').each do |configuration|
    it "falls back as not_mappable for #{configuration} with operation replace" do
      systems = hvac_systems(l200_path)
      instance_exec(systems, &shapes[configuration]) if shapes.key?(configuration)
      result = plan(systems, operation: 'replace')

      expect(result.status).to eq(:fallback)
      expect(result.messages).to eq(["#{configuration} (not_mappable): hvac_heating_with_terminal_cooling can only create HVAC " \
                                     "in zones that have none apart from a DOAS; operation 'replace' is not supported."])
    end
  end
end

# buildingsync-measures-gem#12: with no DOAS or ventilation-only configuration, the pinned measure lets
# the baseboard heat before the ventilating PTAC, so the plan carries an approximation note.
RSpec.describe 'Heating with terminal cooling: baseboard heating priority without a DOAS' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)
  note = BOSS::BaselineHvacPlanner::BASEBOARD_PRIORITY_NOTE
  strict = BOSS::BaselineHvacPlanner::BASEBOARD_PRIORITY_STRICT
  baseboards = {
    'Electric baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, nil), baseboard_delivery(s)] },
    'Hot water baseboard with cooling-only PTAC' => ->(s) { [swap_heating(s, 'Natural gas'), baseboard_delivery(s)] }
  }

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  def approximations(plan) = plan.note_entries.select { |n| n[:basis] == :approximation }

  baseboards.each do |configuration, shape|
    it "notes #{configuration} without a DOAS at WARN, and falls back without approximations" do
      systems = hvac_systems(l200_path)
      instance_exec(systems, &shape)
      allowed = plan(systems)

      expect(allowed.status).to eq(:topology), allowed.messages.join("\n")
      expect(allowed.steps.first[:arguments][:topology_measure]).to eq 'hvac_heating_with_terminal_cooling'
      entries = approximations(allowed)
      expect(entries.map { |n| n.values_at(:level, :applied) }).to eq [[:warn, true]]
      expect(entries.first[:text]).to start_with("#{configuration} (match, approximation; Delivery-44989380, Delivery-44989400")
      expect(entries.first[:text]).to end_with(": #{note}")
      expect(note).to include('BuildingSync/buildingsync-measures-gem#12')

      systems = hvac_systems(l200_path)
      instance_exec(systems, &shape)
      blocked = plan(systems, allow_approximations: false)
      expect(blocked.status).to eq :fallback
      expect(blocked.messages).to eq ["#{configuration} (approximation): #{note} #{strict}"]
      expect(approximations(blocked)).to eq []
    end

    ['Dedicated outdoor air system', 'Supply only'].each do |type|
      it "adds no approximation note to #{configuration} with a stand-alone #{type}, in either mode" do
        [true, false].each do |allow|
          systems = hvac_systems(l200_path)
          instance_exec(systems, &shape)
          result = plan(add_ventilation(systems, type), allow_approximations: allow)

          expect(result.status).to eq(:topology), result.messages.join("\n")
          expect(approximations(result)).to eq []
        end
      end
    end
  end

  it 'adds no approximation note to the central furnace pair or the hot water coil, in either mode' do
    [->(_) {}, ->(s) { [swap_heating(s, 'Natural gas'), hot_water_coil(s)] }].product([true, false]).each do |shape, allow|
      systems = hvac_systems(l200_path)
      instance_exec(systems, &shape)
      result = plan(systems, allow_approximations: allow)

      expect(result.status).to eq(:topology), result.messages.join("\n")
      expect(approximations(result)).to eq []
    end
  end
end

RSpec.describe 'Heating with terminal cooling: single-delivery checks on the furnace and PTAC halves' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)

  def central_air(systems) = REXML::XPath.first(element(systems, 'Delivery-44989380'), ".//*[local-name()='CentralAirDistribution']")

  # Sets a CentralAirDistribution child, adding it in schema order when absent.
  def set_central(systems, name, text)
    order = ['AirDeliveryType', 'TerminalUnit', 'ReheatSource', 'ReheatControlMethod', 'ReheatPlantID', 'FanBased']
    cad = central_air(systems)
    existing = cad.elements["*[local-name()='#{name}']"]
    return existing.text = text if existing

    later = order[(order.index(name) + 1)..].filter_map { |n| cad.elements["*[local-name()='#{n}']"] }.first
    el = REXML::Element.new("auc:#{name}")
    el.text = text
    later ? cad.insert_before(later, el) : cad.add_element(el)
  end

  def zoning(systems, text) = REXML::XPath.first(systems, ".//*[local-name()='ZoningSystemType']").text = text

  def ptac_fan_coil(systems, type)
    fan = REXML::XPath.first(element(systems, 'Delivery-44989400'), ".//*[local-name()='FanBased']")
    distribution = REXML::Element.new('auc:FanBasedDistributionType')
    distribution.add_element('auc:FanCoil').add_element('auc:FanCoilType').text = type
    fan.insert_before(fan.elements.to_a.first, distribution)
  end

  def pair(systems, **options) = BOSS::HvacConfigurationMatcher.new(**options).match(systems).first

  it 'does not pair a VAV-no-reheat furnace, naming the reject row and both deliveries' do
    systems = hvac_systems(l200_path)
    zoning(systems, 'Multi zone')
    set_central(systems, 'TerminalUnit', 'VAV terminal box not fan powered no reheat')
    set_central(systems, 'ReheatSource', 'None')
    result = pair(systems)
    expect([result.status, result.configuration, result.blocking]).to eq [:not_mappable, 'VAV without terminal reheat', nil]
    expect(result.record_ids).to include('Delivery-44989380', 'Delivery-44989400')
    expect(result.messages).to eq ['VAV without terminal reheat: no buildingsync-measures-gem measure for this configuration ' \
                                   '(heating delivery Delivery-44989380), so it is not paired into Central furnace with cooling-only PTAC.']
    expect(BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019').status).to eq :fallback
  end

  {
    'CAV with reheat' => [{ 'TerminalUnit' => 'CAV terminal box with reheat' }, 'Multizone CAV / CAV with terminal reheat'],
    'underfloor air' => [{ 'AirDeliveryType' => 'Low pressure under floor' }, 'Underfloor air distribution'],
    'a fan-powered VAV box with local gas reheat' => [{ 'TerminalUnit' => 'VAV terminal box fan powered with reheat',
                                                        'ReheatSource' => 'Local gas' }, 'Unsupported VAV terminal / reheat pairing']
  }.each do |label, (values, row)|
    it "does not pair a furnace with #{label}" do
      systems = hvac_systems(l200_path)
      values.each { |name, text| set_central(systems, name, text) }
      result = pair(systems)
      expect([result.status, result.configuration]).to eq [:not_mappable, row]
      expect(result.messages.first).to include('heating delivery Delivery-44989380', 'not paired into')
    end
  end

  ['Manually controlled register', 'Powered induction unit', 'VAV terminal box not fan powered with reheat'].each do |terminal|
    it "fails the TerminalUnit guard for #{terminal}" do
      systems = hvac_systems(l200_path)
      set_central(systems, 'TerminalUnit', terminal)
      result = pair(systems)
      expect([result.status, result.configuration]).to eq [:conflicting_input, 'Central furnace with cooling-only PTAC']
      expect(result.messages).to eq ['Delivery-44989380: Guard failed: A/TerminalUnit']
    end
  end

  it 'fails the zoning guard for ZoningSystemType Unknown' do
    systems = hvac_systems(l200_path)
    zoning(systems, 'Unknown')
    expect(pair(systems).messages).to eq ['Delivery-44989380: Guard failed: HC/ZoningSystemType']
  end

  it 'pairs a multi-zone CAV-no-reheat furnace, which the measure builds, as a plain match in both modes' do
    [true, false].each do |allow|
      systems = hvac_systems(l200_path)
      zoning(systems, 'Multi zone')
      set_central(systems, 'TerminalUnit', 'CAV terminal box no reheat')
      set_central(systems, 'ReheatSource', 'None')
      result = pair(systems, allow_approximations: allow)
      expect([result.status, result.configuration, result.basis]).to eq [:match, 'Central furnace with cooling-only PTAC', nil]
    end
  end

  it 'needs one furnace, since the measure builds one shared furnace loop' do
    systems = hvac_systems(l200_path)
    quantity = element(systems, 'HeatingSource-44989520').elements['*[local-name()="Quantity"]']
    quantity.text = '3'
    result = pair(systems)
    expect([result.status, result.messages]).to eq [:conflicting_input, ['Delivery-44989380: Guard failed: HS/Quantity']]
    quantity.parent.delete_element(quantity)
    expect(pair(systems).status).to eq :match
  end

  it 'reports a half that fires two reject rows as conflicting' do
    systems = hvac_systems(l200_path)
    set_central(systems, 'AirDeliveryType', 'Low pressure under floor')
    set_central(systems, 'TerminalUnit', 'VAV terminal box fan powered no reheat')
    result = pair(systems)
    expect([result.status, result.configuration]).to eq [:conflicting_input, 'Central furnace with cooling-only PTAC']
    expect(result.messages).to eq ['Delivery Delivery-44989380 matches more than one configuration: ' \
                                   'VAV without terminal reheat, Underfloor air distribution']
  end

  it 'does not pair a mini-split PTAC delivery, naming the cooling delivery' do
    systems = hvac_systems(l200_path)
    ptac_fan_coil(systems, 'Mini-split')
    result = pair(systems)
    expect([result.status, result.configuration]).to eq [:not_mappable, 'Split / mini-split / multi-split heat pump']
    expect(result.messages.first).to include('(cooling delivery Delivery-44989400)')
  end

  it "reports the heating half's row, with one message per half, when both halves reject" do
    systems = hvac_systems(l200_path)
    set_central(systems, 'TerminalUnit', 'VAV terminal box not fan powered no reheat')
    ptac_fan_coil(systems, 'Mini-split')
    result = pair(systems)
    expect([result.status, result.configuration]).to eq [:not_mappable, 'VAV without terminal reheat']
    expect(result.messages.length).to eq 2
    expect(result.messages.last).to start_with('Split / mini-split / multi-split heat pump:')
    expect(result.messages.last).to include('(cooling delivery Delivery-44989400)')
  end

  it 'reports a broken plant reference resolved by the reject rows instead of matching' do
    systems = hvac_systems(l200_path)
    type = element(systems, 'HeatingSource-44989520').elements['*[local-name()="HeatingSourceType"]']
    type.add_element('auc:SourceHeatingPlantID', 'IDref' => 'HeatingPlant-missing')
    result = pair(systems)
    expect(result.status).to eq :conflicting_input
    expect(result.messages.join).to include("'HeatingPlant-missing' does not resolve")
  end
end

RSpec.describe 'Heating with terminal cooling: NoCooling / NoHeating references' do
  include TerminalCoolingFixture

  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)
  configuration = 'Central furnace with cooling-only PTAC'

  def pair(systems, **options) = BOSS::HvacConfigurationMatcher.new(**options).match(systems).first

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  it 'pairs the explicit form (mapping doc line 38) as a plain match in both modes, listing every source, heating delivery first' do
    [true, false].each do |allow|
      result = pair(hvac_systems(l200_path), allow_approximations: allow)
      expect([result.status, result.configuration, result.blocking, result.basis]).to eq [:match, configuration, nil, nil]
      expect(result.record_ids).to eq ['Delivery-44989380', 'Delivery-44989400', 'HeatingSource-44989520', 'CoolingSource-NoCooling',
                                       'HeatingSource-NoHeating', 'CoolingSource-44989500']
      expect(result.messages).to eq [TerminalCoolingFixture::FURNACE_PAIR_TEXT]
    end
  end

  {
    'absent/absent' => [{}, 'Delivery Delivery-44989380 has no CoolingSourceID and Delivery Delivery-44989400 has no HeatingSourceID; ' \
                            'BOSS reads the missing references as no cooling and no heating for hvac_heating_with_terminal_cooling. ' \
                            'This is BOSS policy: mapping doc line 38 requires an explicit NoCooling/NoHeating source. ' \
                            'Add both to remove this warning.',
                        'Missing Delivery-44989380/CoolingSourceID, Delivery-44989400/HeatingSourceID: mapping doc line 38 requires ' \
                        'a CoolingSource with NoCooling and a HeatingSource with NoHeating; BOSS reads a missing reference as none ' \
                        'only when approximations are allowed.'],
    'explicit NoCooling only' => [{ heating: false }, 'Delivery Delivery-44989400 has no HeatingSourceID; BOSS reads the missing ' \
                                                      'reference as no heating for hvac_heating_with_terminal_cooling. This is BOSS ' \
                                                      'policy: mapping doc line 38 requires an explicit NoCooling/NoHeating source. ' \
                                                      'Add one to remove this warning.',
                                  'Missing Delivery-44989400/HeatingSourceID: mapping doc line 38 requires a HeatingSource with ' \
                                  'NoHeating; BOSS reads a missing reference as none only when approximations are allowed.'],
    'explicit NoHeating only' => [{ cooling: false }, 'Delivery Delivery-44989380 has no CoolingSourceID; BOSS reads the missing ' \
                                                      'reference as no cooling for hvac_heating_with_terminal_cooling. This is BOSS ' \
                                                      'policy: mapping doc line 38 requires an explicit NoCooling/NoHeating source. ' \
                                                      'Add one to remove this warning.',
                                  'Missing Delivery-44989380/CoolingSourceID: mapping doc line 38 requires a CoolingSource with ' \
                                  'NoCooling; BOSS reads a missing reference as none only when approximations are allowed.']
  }.each do |form, (drop, warning, strict)|
    it "pairs the #{form} form as a policy match, and blocks it as missing input in strict mode" do
      result = pair(absent_form(hvac_systems(l200_path), **drop))
      expect([result.status, result.configuration, result.blocking, result.basis]).to eq [:match, configuration, nil, :policy]
      expect(result.measure_arguments).to eq('heating_source' => 'central_gas_furnace')
      expect(result.messages).to eq [TerminalCoolingFixture::FURNACE_PAIR_TEXT, warning]

      result = pair(absent_form(hvac_systems(l200_path), **drop), allow_approximations: false)
      expect([result.status, result.configuration, result.blocking, result.basis]).to eq [:missing_input, configuration, nil, nil]
      expect(result.record_ids.first(2)).to eq ['Delivery-44989380', 'Delivery-44989400']
      expect(result.messages).to eq [strict]
    end
  end

  it 'plans topology with no warning for the explicit form, and a policy warning or a fallback for the absent form' do
    expect(plan(hvac_systems(l200_path)).note_entries.map { |n| n[:level] }).not_to include(:warn)

    absent = plan(absent_form(hvac_systems(l200_path)))
    expect(absent.status).to eq :topology
    warning = absent.note_entries.find { |n| n[:level] == :warn }
    expect([warning[:basis], warning[:applied]]).to eq [:policy, true]
    expect(warning[:text]).to include('mapping doc line 38')

    strict = plan(absent_form(hvac_systems(l200_path)), allow_approximations: false)
    expect(strict.status).to eq :fallback
    expect(strict.messages.join("\n")).to include('Delivery-44989380/CoolingSourceID')
  end

  # An economizer-only delivery with the furnace's HeatingSource and no
  # CoolingSource, as the absent-form furnace delivery has.
  def add_economizer_delivery(systems)
    economizer = '<Delivery ID="D-ECON"><DeliveryType><ZoneEquipment><FanBased><AirSideEconomizer ID="ECON-1">' \
                 '<AirSideEconomizerType>Dry bulb temperature</AirSideEconomizerType></AirSideEconomizer></FanBased>' \
                 '</ZoneEquipment></DeliveryType><HeatingSourceID IDref="HeatingSource-44989520"/></Delivery>'
    deliveries = REXML::XPath.first(systems, ".//*[local-name()='Deliveries']")
    deliveries.add_element(REXML::Document.new(economizer).root)
    systems
  end

  it 'folds an HS-only economizer delivery into the absent-form furnace delivery, keeping the pair match' do
    results = BOSS::HvacConfigurationMatcher.new.match(add_economizer_delivery(absent_form(hvac_systems(l200_path))))
    expect([results.first.status, results.first.configuration, results.first.basis]).to eq [:match, configuration, :policy]
    folds = results.select { |r| r.configuration == 'Economizer-only delivery' }
    expect(folds.map { |r| [r.status, r.blocking, r.basis, r.record_ids] }).to eq [[:missing_input, false, :policy, ['D-ECON', 'Delivery-44989380']]]
    expect(folds.first.messages.first).to start_with('Delivery D-ECON has only air-side economizer and reset controls, and the same ' \
                                                     'heating source and no cooling source, as central delivery Delivery-44989380, ' \
                                                     "so it is read as Delivery-44989380's controls")
    expect(results.flat_map(&:messages).join).not_to include('Missing Delivery/CoolingSourceID')

    result = plan(add_economizer_delivery(absent_form(hvac_systems(l200_path))))
    expect(result.status).to eq :topology
    expect(result.note_entries.map { |n| n[:text] }.grep(/\AEconomizer-only delivery/).length).to eq 1
    expect(result.note_entries.map { |n| n[:text] }.grep(/\A#{configuration} \(match/).length).to eq 1

    strict = plan(add_economizer_delivery(absent_form(hvac_systems(l200_path))), allow_approximations: false)
    expect(strict.status).to eq :fallback
    expect(strict.messages.join("\n")).to include("Move them into Delivery-44989380's CentralAirDistribution/FanBased")
  end

  it 'names the cooling-only PTAC row for an explicit PTAC delivery left unpaired' do
    systems = hvac_systems(l200_path)
    element(systems, 'Delivery-44989380').elements['*[local-name()="CoolingSourceID"]'].add_attribute('IDref', 'CoolingSource-44989500')
    result = BOSS::HvacConfigurationMatcher.new.match(systems).find { |r| r.record_ids.first == 'Delivery-44989400' }
    expect([result.status, result.configuration]).to eq [:not_mappable, 'Cooling-only PTAC']
  end
end

# Synthetic HVACSystems for pairing cardinality, on Building B-1 with Sections S-A and S-B. Deliveries
# use the explicit form: every system has the NoHeating source HS-NH and the NoCooling source CS-NC.
module PairingCardinalityBuilder
  # The fallback reason for a baseboard pair with no DOAS when approximations are not allowed (buildingsync-measures-gem#12).
  def baseboard_strict_reason(configuration)
    "#{configuration} (approximation): #{BOSS::BaselineHvacPlanner::BASEBOARD_PRIORITY_NOTE} " \
      "#{BOSS::BaselineHvacPlanner::BASEBOARD_PRIORITY_STRICT}"
  end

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

  def hot_water(id, plant)
    "<HeatingSource ID=\"#{id}\"><HeatingSourceType><SourceHeatingPlantID IDref=\"#{plant}\"/></HeatingSourceType>" \
      '<HeatingMedium>Hot water</HeatingMedium></HeatingSource>'
  end

  def plants(*ids)
    boilers = ids.map do |id|
      "<HeatingPlant ID=\"#{id}\"><Boiler><BoilerType>Hot water</BoilerType></Boiler><PrimaryFuel>Natural gas</PrimaryFuel></HeatingPlant>"
    end
    "<Plants><HeatingPlants>#{boilers.join}</HeatingPlants></Plants>"
  end

  def ptac_source(id)
    "<CoolingSource ID=\"#{id}\"><CoolingSourceType><DX><DXSystemType>Packaged terminal air conditioner (PTAC)</DXSystemType>" \
      '</DX></CoolingSourceType><PrimaryFuel>Electricity</PrimaryFuel></CoolingSource>'
  end

  def baseboard(id, source, *links)
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><ZoneEquipment><Convection><ConvectionType>Perimeter baseboard</ConvectionType>" \
      "</Convection></ZoneEquipment></DeliveryType><HeatingSourceID IDref=\"#{source}\"/><CoolingSourceID IDref=\"CS-NC\"/></Delivery>"
  end

  def central(id, source, *links)
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><CentralAirDistribution><AirDeliveryType>Central fan</AirDeliveryType>" \
      "</CentralAirDistribution></DeliveryType><HeatingSourceID IDref=\"#{source}\"/><CoolingSourceID IDref=\"CS-NC\"/></Delivery>"
  end

  def ptac(id, source, *links)
    "<Delivery ID=\"#{id}\">#{prem(*links)}<DeliveryType><ZoneEquipment/></DeliveryType><HeatingSourceID IDref=\"HS-NH\"/>" \
      "<CoolingSourceID IDref=\"#{source}\"/></Delivery>"
  end

  # An HRV with no Integration, linked to the given deliveries.
  def hrv(id, *links)
    "<OtherHVACSystem ID=\"#{id}\"><OtherHVACType><MechanicalVentilation><VentilationType>Heat recovery ventilator</VentilationType>" \
      "</MechanicalVentilation></OtherHVACType><LinkedDeliveryIDs>#{links.map { |l| "<LinkedDeliveryID IDref=\"#{l}\"/>" }.join}" \
      '</LinkedDeliveryIDs></OtherHVACSystem>'
  end

  def system(id, sources, deliveries, premises: [['Building', 'B-1']], plant_xml: '', others: [])
    heating, cooling = sources.partition { |s| s.start_with?('<HeatingSource') }
    other_xml = others.empty? ? '' : "<OtherHVACSystems>#{others.join}</OtherHVACSystems>"
    "<HVACSystem ID=\"#{id}\">#{plant_xml}<HeatingAndCoolingSystems><ZoningSystemType>Single zone</ZoningSystemType><HeatingSources>" \
      "#{heating.join}<HeatingSource ID=\"HS-NH\"><HeatingSourceType><NoHeating/></HeatingSourceType></HeatingSource></HeatingSources>" \
      "<CoolingSources>#{cooling.join}<CoolingSource ID=\"CS-NC\"><CoolingSourceType><NoCooling/></CoolingSourceType></CoolingSource>" \
      "</CoolingSources><Deliveries>#{deliveries.join}</Deliveries></HeatingAndCoolingSystems>#{other_xml}#{prem(*premises)}</HVACSystem>"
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
end

RSpec.describe 'Heating with terminal cooling: pairing cardinality' do
  include PairingCardinalityBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']
  building = ['Building', 'B-1']
  electric_baseboard = 'Electric baseboard with cooling-only PTAC'
  hot_water_baseboard = 'Hot water baseboard with cooling-only PTAC'

  def match_systems(systems, **options) = BOSS::HvacConfigurationMatcher.new(**options).match(systems)

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  def steps(plan) = plan.steps.map { |s| s[:arguments][:topology_arguments_json] }.compact

  {
    'two baseboards on S-A and S-B with one PTAC delivery on the building' => [
      ->(b) { [b.baseboard('D-B1', 'HS-E', ['Section', 'S-A']), b.baseboard('D-B2', 'HS-E', ['Section', 'S-B']), b.ptac('D-P', 'CS-P')] },
      ['D-B1', 'D-B2', 'D-P', 'HS-E', 'CS-NC', 'HS-NH', 'CS-P'],
      'Heating deliveries D-B1, D-B2 and PTAC deliveries D-P serve the same premises together, so they are one configuration.'
    ],
    'one baseboard on the building with PTAC deliveries on S-A and S-B' => [
      ->(b) { [b.baseboard('D-B', 'HS-E'), b.ptac('D-P1', 'CS-P', ['Section', 'S-A']), b.ptac('D-P2', 'CS-P', ['Section', 'S-B'])] },
      ['D-B', 'D-P1', 'D-P2', 'HS-E', 'CS-NC', 'HS-NH', 'CS-P'],
      'Heating deliveries D-B and PTAC deliveries D-P1, D-P2 serve the same premises together, so they are one configuration.'
    ]
  }.each do |label, (deliveries, ids, union)|
    it "pairs #{label} as one configuration, a plain match in both modes" do
      [true, false].each do |allow|
        systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], deliveries.call(self)))
        results = match_systems(systems, allow_approximations: allow)
        expect(results.length).to eq 1
        result = results.first
        expect([result.status, result.configuration, result.blocking, result.basis]).to eq [:match, electric_baseboard, nil, nil]
        expect(result.record_ids).to eq ids
        expect(result.group_key).to eq [:delivery_pair, *ids.take_while { |id| id.start_with?('D-') }]
        expect(result.messages).to eq ['Generated: one electric baseboard and one cooling-only PTAC per zone in scope, including any ' \
                                       'zone without a thermostat, the PTACs supplying outdoor air unless a DOAS or ventilation-only ' \
                                       'system is also planned.', union]
        # Planned only with approximations: there is no DOAS (buildingsync-measures-gem#12).
        planned = plan(systems, allow_approximations: allow)
        expect(allow ? steps(planned) : planned.messages)
          .to eq(allow ? ['{"heating_source":"electric_baseboard"}'] : [baseboard_strict_reason(electric_baseboard)])
      end
    end
  end

  it 'pairs one-to-one by premises in one HVACSystem, and plans same-source pairs as one step' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')],
                              [baseboard('D-B1', 'HS-E', sa), ptac('D-P1', 'CS-P', sa), baseboard('D-B2', 'HS-E', sb), ptac('D-P2', 'CS-P', sb)]))
    results = match_systems(systems)
    expect(results.map(&:status)).to eq [:match, :match]
    expect(results.map(&:group_key)).to eq [[:delivery_pair, 'D-B1', 'D-P1'], [:delivery_pair, 'D-B2', 'D-P2']]
    expect(results.map { |r| r.messages.length }).to eq [1, 1]
    expect(steps(plan(systems))).to eq ['{"heating_source":"electric_baseboard"}']
  end

  # C9: every furnace delivery of a union is on the one furnace loop, so recovery must link them all.
  it 'gives a one-furnace union an air loop over every furnace delivery, which recovery must link' do
    union = lambda do |*links|
      facility(system('H-1', [furnace('HS-F'), ptac_source('CS-P')],
                      [central('D-F1', 'HS-F', sa), central('D-F2', 'HS-F', sb), ptac('D-P', 'CS-P')], others: [hrv('O-1', *links)]))
    end
    pair, recovery = match_systems(union.call('D-F1', 'D-F2'))
    expect([pair.status, pair.configuration, pair.air_loop]).to eq [:match, 'Central furnace with cooling-only PTAC',
                                                                    { layout: :shared, delivery_ids: ['D-F1', 'D-F2'] }]
    expect(pair.messages).to eq ['Generated: one constant-volume gas furnace air loop serving every zone in scope and supplying their ' \
                                 'outdoor air, and one cooling-only PTAC without outdoor air per zone in scope, including any ' \
                                 'zone without a thermostat.',
                                 'Heating deliveries D-F1, D-F2 and PTAC deliveries D-P serve the same premises together, so they are ' \
                                 'one configuration.']
    expect(recovery).to have_attributes(status: :match, measure: 'upgrade_hvac_exhaust_air_energy_or_heat_recovery')
    planned = plan(union.call('D-F1', 'D-F2'))
    expect(planned.status).to eq(:topology), planned.messages.join("\n")
    expect(planned.steps.map { |s| s[:measure_dir_name] }.last).to eq 'modify_existing_heat_recovery'

    expect(plan(union.call('D-F1')).messages).to include('Recovery ventilation does not serve deliveries D-F2.')
    expect(match_systems(union.call('D-F1', 'D-P')).last.messages)
      .to eq ["Delivery 'D-P' is a cooling-only PTAC paired with central furnace deliveries 'D-F1', 'D-F2'. The PTACs take no " \
              'outdoor air in the model; all outdoor air goes through the furnace air loop, so recovery is modeled there. ' \
              "Link the recovery record to 'D-F1', 'D-F2' only."]
  end

  it 'pairs hot-water baseboards on one boiler plant as one configuration' do
    systems = facility(system('H-1', [hot_water('HS-W1', 'HP-1'), hot_water('HS-W2', 'HP-1'), ptac_source('CS-P')],
                              [baseboard('D-B1', 'HS-W1', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P', 'CS-P')], plant_xml: plants('HP-1')))
    result = match_systems(systems).first
    expect([result.status, result.configuration]).to eq [:match, hot_water_baseboard]
    expect(result.measure_arguments).to eq('heating_source' => 'hot_water_baseboard', 'boiler_fuel' => 'NaturalGas')
    expect(result.record_ids.last).to eq 'HP-1'
    expect(result.messages).to eq ['Generated: one hot-water baseboard and one cooling-only PTAC per zone in scope, including any zone ' \
                                   'without a thermostat, the baseboards on a new NaturalGas boiler loop, the PTACs supplying outdoor ' \
                                   'air unless a DOAS or ventilation-only system is also planned.',
                                   'Heating deliveries D-B1, D-B2 and PTAC deliveries D-P serve the same premises together, so they are ' \
                                   'one configuration.']
  end

  {
    'a union of hot-water baseboards on two boiler plants' => [
      ->(b) { [b.hot_water('HS-W1', 'HP-1'), b.hot_water('HS-W2', 'HP-2')] },
      ->(b) { [b.baseboard('D-B1', 'HS-W1', ['Section', 'S-A']), b.baseboard('D-B2', 'HS-W2', ['Section', 'S-B']), b.ptac('D-P', 'CS-P')] },
      'Hot water baseboard with cooling-only PTAC', ['D-B1', 'D-B2', 'D-P', 'HP-1', 'HP-2'],
      'heating deliveries D-B1, D-B2 use different boiler plants (HP-1, HP-2); hvac_heating_with_terminal_cooling builds one ' \
      'boiler loop per call, so BOSS cannot keep them apart. Use one boiler plant for these deliveries.'
    ],
    'a union of two furnaces' => [
      ->(b) { [b.furnace('HS-F1'), b.furnace('HS-F2')] },
      ->(b) { [b.central('D-F1', 'HS-F1', ['Section', 'S-A']), b.central('D-F2', 'HS-F2', ['Section', 'S-B']), b.ptac('D-P', 'CS-P')] },
      'Central furnace with cooling-only PTAC', ['D-F1', 'D-F2', 'D-P', 'HS-F1', 'HS-F2'],
      'heating deliveries D-F1, D-F2 use different furnaces (HS-F1, HS-F2); hvac_heating_with_terminal_cooling builds one ' \
      'furnace air loop per call, so BOSS cannot keep them apart. Use one furnace for these deliveries.'
    ],
    'two hot-water pairs in one HVACSystem on two boiler plants' => [
      ->(b) { [b.hot_water('HS-W1', 'HP-1'), b.hot_water('HS-W2', 'HP-2')] },
      lambda { |b|
        [b.baseboard('D-B1', 'HS-W1', ['Section', 'S-A']), b.ptac('D-P1', 'CS-P', ['Section', 'S-A']),
         b.baseboard('D-B2', 'HS-W2', ['Section', 'S-B']), b.ptac('D-P2', 'CS-P', ['Section', 'S-B'])]
      },
      'Hot water baseboard with cooling-only PTAC', ['D-B1', 'D-B2', 'D-P1', 'D-P2', 'HP-1', 'HP-2'],
      'the pairs D-B1 with D-P1; D-B2 with D-P2 use different boiler plants (HP-1, HP-2); hvac_heating_with_terminal_cooling ' \
      'builds one boiler loop per call, so BOSS cannot keep them apart. Use one boiler plant for these deliveries.'
    ]
  }.each do |label, (sources, deliveries, configuration, ids, message)|
    it "blocks #{label}, which one measure call cannot keep apart" do
      # Only the boiler cases reference the plants; unreferenced plants would add an :unused note.
      plant_xml = ids.include?('HP-1') ? plants('HP-1', 'HP-2') : ''
      systems = facility(system('H-1', sources.call(self) + [ptac_source('CS-P')], deliveries.call(self), plant_xml:))
      results = match_systems(systems)
      expect(results.length).to eq 1
      result = results.first
      expect([result.status, result.configuration, result.blocking, result.basis]).to eq [:conflicting_input, configuration, nil, nil]
      expect(result.record_ids).to eq ids
      expect(result.messages).to eq ["Pairing heating-only and cooling-only PTAC deliveries: #{message}"]
      expect(plan(systems).status).to eq :fallback
    end
  end

  {
    'a Section pair and a Building pair' => [
      lambda { |b|
        [b.baseboard('D-B1', 'HS-E1', ['Section', 'S-A']), b.ptac('D-P1', 'CS-P1', ['Section', 'S-A']),
         b.baseboard('D-B2', 'HS-E2', ['Building', 'B-1']), b.ptac('D-P2', 'CS-P2', ['Building', 'B-1'])]
      },
      'D-B1 with D-P1 (Section S-A); D-B2 with D-P2 (Building B-1)'
    ],
    'a Section pair and a pair on two Sections that include it' => [
      lambda { |b|
        [b.baseboard('D-B1', 'HS-E1', ['Section', 'S-A']), b.ptac('D-P1', 'CS-P1', ['Section', 'S-A']),
         b.baseboard('D-B2', 'HS-E2', ['Section', 'S-A'], ['Section', 'S-B']), b.ptac('D-P2', 'CS-P2', ['Section', 'S-A'], ['Section', 'S-B'])]
      },
      'D-B1 with D-P1 (Section S-A); D-B2 with D-P2 (Building B-1)'
    ],
    'a Building pair and a pair on a Building that is not in the file' => [
      lambda { |b|
        [b.baseboard('D-B1', 'HS-E1', ['Building', 'B-1']), b.ptac('D-P1', 'CS-P1', ['Building', 'B-1']),
         b.baseboard('D-B2', 'HS-E2', ['Building', 'B-X']), b.ptac('D-P2', 'CS-P2', ['Building', 'B-X'])]
      },
      'D-B1 with D-P1 (Building B-1); D-B2 with D-P2 (Building B-X)'
    ]
  }.each do |label, (deliveries, named)|
    it "blocks #{label} on overlapping premises in both modes, since two configurations cannot serve the same zones" do
      [true, false].each do |allow|
        systems = facility(system('H-1', [electric('HS-E1'), electric('HS-E2'), ptac_source('CS-P1'), ptac_source('CS-P2')], deliveries.call(self)))
        results = match_systems(systems, allow_approximations: allow)
        expect(results.map { |r| [r.status, r.configuration, r.blocking, r.record_ids] })
          .to eq [[:conflicting_input, electric_baseboard, nil, ['D-B1', 'D-P1', 'D-B2', 'D-P2']]]
        expect(results.first.messages).to eq ["Pairing heating-only and cooling-only PTAC deliveries: the pairs #{named} serve overlapping " \
                                              'premises, and two hvac_heating_with_terminal_cooling configurations cannot serve the same ' \
                                              'zones (mapping doc line 97). Combine the deliveries that serve the same zones, or link each ' \
                                              'pair to premises distinct from the other pairs.']
        expect(plan(systems, allow_approximations: allow).status).to eq :fallback
      end
    end
  end

  it "does not union heating deliveries when one links the 'Whole building' Section" do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')],
                              [baseboard('D-B1', 'HS-E', ['Section', 'S-W']), baseboard('D-B2', 'HS-E', sa, sb), ptac('D-P', 'CS-P')]),
                       whole: true)
    results = match_systems(systems)
    expect(results.map { |r| [r.status, r.configuration, r.record_ids] }).to eq [[:conflicting_input, electric_baseboard, ['D-B1', 'D-B2', 'D-P']]]
    expect(results.first.messages.first).to include('BOSS cannot tell which heating delivery goes with which PTAC delivery')
  end

  it 'blocks a hot-water union whose HeatingSources give one fuel-less boiler plant different fuels' do
    fueled = ->(id, fuel) { hot_water(id, 'HP-1').sub('</HeatingSource>', "<PrimaryFuel>#{fuel}</PrimaryFuel></HeatingSource>") }
    systems = facility(system('H-1', [fueled.call('HS-W1', 'Natural gas'), fueled.call('HS-W2', 'Propane'), ptac_source('CS-P')],
                              [baseboard('D-B1', 'HS-W1', sa), baseboard('D-B2', 'HS-W2', sb), ptac('D-P', 'CS-P')],
                              plant_xml: plants('HP-1').sub('<PrimaryFuel>Natural gas</PrimaryFuel>', '')))
    results = match_systems(systems)
    expect(results.map { |r| [r.status, r.configuration, r.blocking] }).to eq [[:conflicting_input, hot_water_baseboard, nil]]
    expect(results.first.messages).to eq ['Pairing heating-only and cooling-only PTAC deliveries: heating deliveries D-B1, D-B2 use ' \
                                          "different boiler fuels (HeatingSource HS-W1 'Natural gas', HeatingSource HS-W2 'Propane'); " \
                                          'hvac_heating_with_terminal_cooling builds one boiler loop with one boiler_fuel. Use one ' \
                                          'PrimaryFuel for the boiler plant and its HeatingSources.']
  end

  {
    'two baseboards that both inherit the building' => [
      ->(b) { [b.electric('HS-E'), b.ptac_source('CS-P')] },
      ->(b) { [b.baseboard('D-B1', 'HS-E'), b.baseboard('D-B2', 'HS-E'), b.ptac('D-P', 'CS-P')] },
      'Electric baseboard with cooling-only PTAC', 'heating D-B1 (Building B-1), D-B2 (Building B-1); cooling-only PTAC D-P (Building B-1)',
      ['D-B1', 'D-B2', 'D-P']
    ],
    'a furnace and a baseboard on the same premises' => [
      ->(b) { [b.electric('HS-E'), b.furnace('HS-F'), b.ptac_source('CS-P')] },
      ->(b) { [b.central('D-F', 'HS-F'), b.baseboard('D-B', 'HS-E'), b.ptac('D-P', 'CS-P')] },
      'Central furnace with cooling-only PTAC', 'heating D-F (Building B-1), D-B (Building B-1); cooling-only PTAC D-P (Building B-1)',
      ['D-F', 'D-B', 'D-P']
    ],
    'a Site pair and a Facility pair whose one-building Site-1 and F-1 both read as Building B-1' => [
      ->(b) { [b.electric('HS-E1'), b.electric('HS-E2'), b.ptac_source('CS-P1'), b.ptac_source('CS-P2')] },
      lambda { |b|
        [b.baseboard('D-B1', 'HS-E1', ['Site', 'Site-1']), b.ptac('D-P1', 'CS-P1', ['Site', 'Site-1']),
         b.baseboard('D-B2', 'HS-E2', ['Facility', 'F-1']), b.ptac('D-P2', 'CS-P2', ['Facility', 'F-1'])]
      },
      'Electric baseboard with cooling-only PTAC',
      'heating D-B1 (Site Site-1, read as Building B-1), D-B2 (Facility F-1, read as Building B-1); cooling-only PTAC ' \
      'D-P1 (Site Site-1, read as Building B-1), D-P2 (Facility F-1, read as Building B-1)',
      ['D-B1', 'D-B2', 'D-P1', 'D-P2']
    ]
  }.each do |label, (sources, deliveries, configuration, named, ids)|
    it "blocks #{label}, since BOSS cannot tell which delivery pairs with the PTAC" do
      systems = facility(system('H-1', sources.call(self), deliveries.call(self)))
      result = match_systems(systems).first
      expect([result.status, result.configuration, result.blocking, result.record_ids]).to eq [:conflicting_input, configuration, nil, ids]
      expect(result.messages).to eq ["Pairing heating-only and cooling-only PTAC deliveries: #{named}. BOSS cannot tell which heating " \
                                     'delivery goes with which PTAC delivery: more than one serves the same premises. Give each heating ' \
                                     'delivery and its PTAC delivery the same LinkedPremises, distinct from the other pairs.']
      expect(plan(systems).status).to eq :fallback
    end
  end

  it 'names both deliveries and their premises when the premises differ' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E', sa), ptac('D-P', 'CS-P', sb)]))
    result = match_systems(systems).first
    expect([result.status, result.record_ids]).to eq [:conflicting_input, ['D-B', 'D-P']]
    expect(result.messages.first).to start_with('Pairing heating-only and cooling-only PTAC deliveries: heating D-B (Section S-A); ' \
                                                'cooling-only PTAC D-P (Section S-B). The heating and cooling deliveries must serve the same premises')
  end

  {
    'a broken HeatingSourceID' => '<HeatingSourceID IDref="HS-NOPE"/><CoolingSourceID IDref="CS-P"/>',
    'two CoolingSourceIDs' => '<HeatingSourceID IDref="HS-E"/><CoolingSourceID IDref="CS-P"/><CoolingSourceID IDref="CS-P"/>'
  }.each do |label, refs|
    it "still pairs when an unrelated delivery has #{label}, which keeps its own reason" do
      other = "<Delivery ID=\"D-X\"><DeliveryType><ZoneEquipment/></DeliveryType>#{refs}</Delivery>"
      systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P'), other]))
      expect(match_systems(systems).map { |r| [r.status, r.record_ids.first] }).to eq [[:match, 'D-B'], [:conflicting_input, 'D-X']]
      fallback = plan(systems)
      expect(fallback.messages.length).to eq 1
      expect(fallback.messages.first).to include('D-X/')
    end
  end

  it 'names a broken boiler plant reference on an unpaired hot-water baseboard, ahead of its missing CoolingSourceID' do
    heating = baseboard('D-B', 'HS-W').sub('<CoolingSourceID IDref="CS-NC"/>', '')
    systems = facility(system('H-1', [hot_water('HS-W', 'HP-NOPE'), ptac_source('CS-P')], [heating, ptac('D-P', 'CS-P')],
                              plant_xml: plants('HP-1')))
    result = match_systems(systems).find { |r| r.record_ids.first == 'D-B' }
    expect(result.status).to eq :conflicting_input
    expect(result.messages).to eq ["HeatingSourceType/SourceHeatingPlantID 'HP-NOPE' does not resolve to a heating_plant"]
  end

  it 'pairs each HVACSystem on its own, and plans same-argument pairs as one step' do
    systems = facility(system('H-1', [electric('HS-E1'), ptac_source('CS-P1')], [baseboard('D-B1', 'HS-E1'), ptac('D-P1', 'CS-P1')], premises: [sa]),
                       system('H-2', [electric('HS-E2'), ptac_source('CS-P2')], [baseboard('D-B2', 'HS-E2'), ptac('D-P2', 'CS-P2')], premises: [sb]))
    expect(match_systems(systems).map(&:status)).to eq [:match, :match]
    expect(steps(plan(systems))).to eq ['{"heating_source":"electric_baseboard"}']
  end
end

# buildingsync-measures-gem#12 note (see 'baseboard heating priority without a DOAS'): how it is reported
# with several pair matches, and when the plan falls back for another reason.
RSpec.describe 'Heating with terminal cooling: baseboard heating priority note with other records' do
  include PairingCardinalityBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']
  electric_baseboard = 'Electric baseboard with cooling-only PTAC'
  note = BOSS::BaselineHvacPlanner::BASEBOARD_PRIORITY_NOTE

  def plan(systems, **options) = BOSS::BaselineHvacPlanner.new(**options).plan(systems, '90.1-2019')

  def approximations(plan) = plan.note_entries.select { |n| n[:basis] == :approximation }

  def electric_pair(id, suffix, premises)
    system(id, [electric("HS-E#{suffix}"), ptac_source("CS-P#{suffix}")],
           [baseboard("D-B#{suffix}", "HS-E#{suffix}"), ptac("D-P#{suffix}", "CS-P#{suffix}")], premises: [premises])
  end

  it 'gives two same-argument pair matches one note entry with every record ID, and one strict reason' do
    systems = facility(electric_pair('H-1', '1', sa), electric_pair('H-2', '2', sb))
    ids = BOSS::HvacConfigurationMatcher.new.match(systems).flat_map(&:record_ids).uniq
    expect(ids).to include('D-B1', 'D-P1', 'D-B2', 'D-P2')

    allowed = plan(systems)
    expect(allowed.status).to eq(:topology), allowed.messages.join("\n")
    expect(approximations(allowed).map { |n| n.values_at(:level, :applied, :text) })
      .to eq [[:warn, true, "#{electric_baseboard} (match, approximation; #{ids.join(', ')}): #{note}"]]

    blocked = plan(facility(electric_pair('H-1', '1', sa), electric_pair('H-2', '2', sb)), allow_approximations: false)
    expect(blocked.status).to eq :fallback
    expect(blocked.messages).to eq [baseboard_strict_reason(electric_baseboard)]
  end

  it 'marks the note not applied when the plan falls back at the compatibility check for another reason' do
    furnace_pair = system('H-2', [furnace('HS-F'), ptac_source('CS-P2')], [central('D-F', 'HS-F'), ptac('D-P2', 'CS-P2')], premises: [sb])
    result = plan(facility(electric_pair('H-1', '1', sa), furnace_pair))

    expect(result.status).to eq :fallback
    expect(result.messages.first).to start_with('Expected one conditioning configuration, found 2')
    entries = approximations(result)
    expect(entries.map { |n| n.values_at(:level, :applied) }).to eq [[:warn, false]]
    expect(entries.first[:text]).to start_with("#{electric_baseboard} (match, approximation; D-B1, D-P1")
    expect(entries.first[:text]).to end_with(": #{note} (not applied)")
  end

  it 'adds no note when the plan falls back at the matching stage, before the check runs' do
    broken = system('H-2', [hot_water('HS-W', 'HP-NOPE'), ptac_source('CS-P2')], [baseboard('D-B2', 'HS-W'), ptac('D-P2', 'CS-P2')],
                    premises: [sb], plant_xml: plants('HP-1'))
    result = plan(facility(electric_pair('H-1', '1', sa), broken))

    expect(result.status).to eq :fallback
    expect(result.messages.join("\n")).to include("'HP-NOPE' does not resolve")
    expect(approximations(result)).to eq []
  end
end

RSpec.describe 'Heating with terminal cooling: the modeled building' do
  include PairingCardinalityBuilder

  sa = ['Section', 'S-A']
  sb = ['Section', 'S-B']
  building = ['Building', 'B-1']

  def match_systems(systems) = BOSS::HvacConfigurationMatcher.new.match(systems)

  def plan(systems) = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019')

  # Site-1 also holds B-2, so it stays a Site, which is taken to share every building (_terminal_cooling_overlap).
  it 'blocks a pair on a Site that holds two buildings beside a Section pair, on overlapping premises' do
    systems = facility(system('H-1', [electric('HS-E1'), electric('HS-E2'), ptac_source('CS-P1'), ptac_source('CS-P2')],
                              [baseboard('D-B1', 'HS-E1', ['Site', 'Site-1']), ptac('D-P1', 'CS-P1', ['Site', 'Site-1']),
                               baseboard('D-B2', 'HS-E2', sa), ptac('D-P2', 'CS-P2', sa)]),
                       extra_building: true)
    results = match_systems(systems)
    expect(results.map { |r| [r.status, r.record_ids] }).to eq [[:conflicting_input, ['D-B1', 'D-P1', 'D-B2', 'D-P2']]]
    expect(results.first.messages.first)
      .to include('the pairs D-B1 with D-P1 (Site Site-1); D-B2 with D-P2 (Section S-A) serve overlapping premises')
    expect(plan(systems).status).to eq :fallback
  end

  it 'pairs a Site-linked heating delivery with a Building-linked PTAC, since the one-building Site-1 reads as Building B-1' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')],
                              [baseboard('D-B', 'HS-E', ['Site', 'Site-1']), ptac('D-P', 'CS-P', building)]))
    expect(match_systems(systems).map(&:status)).to eq [:match]
    expect(plan(systems).status).to eq :topology
  end

  {
    'a Building link plus its own Section' => [[building], [building, sa]],
    'Sections that cover the building' => [[building], [sa, sb]],
    'the same Sections in another order' => [[sa, sb], [sb, sa]]
  }.each do |label, (heating, cooling)|
    it "pairs deliveries whose premises normalize to the same scope: #{label}" do
      systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E', *heating), ptac('D-P', 'CS-P', *cooling)]))
      expect(match_systems(systems).map(&:status)).to eq [:match]
      expect(plan(systems).status).to eq :topology
    end
  end

  it 'pairs Sections that cover the modeled building when the file has another Building' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E', building), ptac('D-P', 'CS-P', sa, sb)]),
                       extra_building: true)
    expect(match_systems(systems).map(&:status)).to eq [:match]
    expect(plan(systems).status).to eq(:topology), plan(systems).messages.join("\n")
  end

  it 'keeps those Sections apart from the Building without a modeled building, or when another building is modeled' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E', building), ptac('D-P', 'CS-P', sa, sb)]),
                       extra_building: true)
    b2 = REXML::XPath.first(systems.document, "//*[local-name()='Building'][@ID='B-2']")
    [nil, b2, BOSS::PremisesScope::ModeledBuilding.from(b2)].each do |modeled|
      results = BOSS::HvacConfigurationMatcher.new.match(systems, building: modeled)
      expect(results.map(&:status)).to eq([:conflicting_input]), modeled.class.to_s
      expect(results.first.messages.first).to include('must serve the same premises')
    end
  end
end

RSpec.describe 'Heating with terminal cooling: pairing failure reasons' do
  include PairingCardinalityBuilder
  include TerminalCoolingFixture

  pairing = 'Pairing heating-only and cooling-only PTAC deliveries'
  heating_rule = 'BOSS pairs it with a cooling-only PTAC delivery on the same premises in the same HVACSystem'
  cooling_rule = 'BOSS pairs it with a heating-only central gas furnace or perimeter baseboard delivery on the same premises in the same HVACSystem'
  baseboard_row = 'Baseboard / radiator: Delivery D-B is heating-only perimeter baseboard (NoCooling). buildingsync-measures-gem builds ' \
                  'perimeter baseboard only as the heating half of hvac_heating_with_terminal_cooling, with cooling-only PTACs, not on its own.'
  ptac_row = 'Cooling-only PTAC: Delivery D-P has a PTAC CoolingSource and a NoHeating HeatingSource. buildingsync-measures-gem builds ' \
             'a cooling-only PTAC only as the cooling half of hvac_heating_with_terminal_cooling, not on its own.'
  l200_path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)

  def match_systems(systems) = BOSS::HvacConfigurationMatcher.new.match(systems)

  def by_id(results, id) = results.find { |r| r.record_ids.first == id }

  def warm_air_furnace(id, *links)
    central(id, 'HS-F', *links).sub('</AirDeliveryType>', '</AirDeliveryType><TerminalUnit>CAV terminal box no reheat</TerminalUnit>' \
                                                          '<ReheatSource>None</ReheatSource>')
  end

  def other_system(systems, id, type_xml, delivery_id)
    others = REXML::XPath.first(systems, ".//*[local-name()='OtherHVACSystems']")
    others.add_element(REXML::Document.new("<auc:OtherHVACSystem xmlns:auc='http://buildingsync.net/schemas/bedes-auc/2019' ID='#{id}'>" \
                                           "<auc:OtherHVACType>#{type_xml}</auc:OtherHVACType>" \
                                           "<auc:LinkedDeliveryIDs><auc:LinkedDeliveryID IDref='#{delivery_id}'/></auc:LinkedDeliveryIDs>" \
                                           '</auc:OtherHVACSystem>').root)
    systems
  end

  it 'adds the one-side hint to an unpaired baseboard and an unpaired PTAC' do
    alone = match_systems(facility(system('H-1', [electric('HS-E')], [baseboard('D-B', 'HS-E')])))
    expect(alone.map { |r| [r.status, r.configuration, r.blocking, r.basis] }).to eq [[:not_mappable, 'Baseboard / radiator', nil, nil]]
    expect(alone.first.messages).to eq [baseboard_row, "#{pairing}: D-B is a heating-only electric baseboard delivery on Building B-1. " \
                                                       "#{heating_rule}, and H-1 has no other usable cooling-only PTAC delivery on those premises."]
    ptac_alone = match_systems(facility(system('H-1', [ptac_source('CS-P')], [ptac('D-P', 'CS-P')])))
    expect(ptac_alone.map { |r| [r.status, r.configuration] }).to eq [[:not_mappable, 'Cooling-only PTAC']]
    expect(ptac_alone.first.messages).to eq [ptac_row, "#{pairing}: D-P is a cooling-only PTAC delivery on Building B-1. " \
                                                       "#{cooling_rule}, and H-1 has no other usable heating-only delivery on those premises."]
  end

  it 'adds no hint to an unpaired explicit furnace that matches Warm Air Furnace on its own' do
    results = match_systems(facility(system('H-1', [furnace('HS-F')], [warm_air_furnace('D-F')])))
    expect(results.map { |r| [r.status, r.configuration, r.messages] }).to eq [[:match, 'Warm Air Furnace', []]]
  end

  it 'reports a furnace and a PTAC on different premises as one conflict, in place of the furnace match' do
    results = match_systems(facility(system('H-1', [furnace('HS-F'), ptac_source('CS-P')],
                                            [warm_air_furnace('D-F', ['Section', 'S-A']), ptac('D-P', 'CS-P', ['Section', 'S-B'])])))
    expect(results.map { |r| [r.status, r.configuration, r.record_ids] })
      .to eq [[:conflicting_input, 'Central furnace with cooling-only PTAC', ['D-F', 'D-P']]]
    expect(results.first.messages.first).to start_with("#{pairing}: heating D-F (Section S-A); cooling-only PTAC D-P (Section S-B). " \
                                                       'The heating and cooling deliveries must serve the same premises')
  end

  it 'notes a partner dropped for its own conflict: a broken CoolingSourceID or boiler plant' do
    results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-NOPE')])))
    expect(by_id(results, 'D-P').messages).to eq ["D-P/CoolingSourceID 'CS-NOPE' does not resolve to a cooling_source"]
    expect(by_id(results, 'D-B').messages.last).to eq "#{pairing}: D-B is a heating-only electric baseboard delivery on Building B-1. " \
                                                      "#{heating_rule}, and H-1 has no other usable cooling-only PTAC delivery on those " \
                                                      'premises (D-P has its own conflict; see its reason).'

    results = match_systems(facility(system('H-1', [hot_water('HS-W', 'HP-NOPE'), ptac_source('CS-P')], [baseboard('D-B', 'HS-W'), ptac('D-P', 'CS-P')],
                                            plant_xml: plants('HP-1'))))
    expect(by_id(results, 'D-B').messages).to eq ["HeatingSourceType/SourceHeatingPlantID 'HP-NOPE' does not resolve to a heating_plant"]
    expect(by_id(results, 'D-P').messages).to eq [ptac_row, "#{pairing}: D-P is a cooling-only PTAC delivery on Building B-1. #{cooling_rule}, " \
                                                            'and H-1 has no other usable heating-only delivery on those premises ' \
                                                            '(D-B has its own conflict; see its reason).']
  end

  it 'notes a partner whose NoHeating or NoCooling reference is broken' do
    broken_ptac = ptac('D-P', 'CS-P').sub('HS-NH', 'HS-MISSING')
    results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E'), broken_ptac])))
    expect(by_id(results, 'D-P').messages).to eq ["D-P/HeatingSourceID 'HS-MISSING' does not resolve to a heating_source"]
    expect(by_id(results, 'D-B').messages.last).to end_with('on those premises (D-P has its own conflict; see its reason).')

    broken_baseboard = baseboard('D-B', 'HS-E').sub('CS-NC', 'CS-MISSING')
    results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [broken_baseboard, ptac('D-P', 'CS-P')])))
    expect(by_id(results, 'D-B').messages).to eq ["D-B/CoolingSourceID 'CS-MISSING' does not resolve to a cooling_source"]
    expect(by_id(results, 'D-P').messages.last).to end_with('on those premises (D-B has its own conflict; see its reason).')
  end

  it 'does not name pairs blocked as a whole as already paired' do
    results = match_systems(facility(system('H-1', [hot_water('HS-1', 'HP-1'), hot_water('HS-2', 'HP-2'), ptac_source('CS-P')],
                                            [baseboard('D-B1', 'HS-1', ['Section', 'S-A']), ptac('D-P1', 'CS-P', ['Section', 'S-A']),
                                             baseboard('D-B2', 'HS-2', ['Section', 'S-B']), ptac('D-P2', 'CS-P', ['Section', 'S-B']),
                                             baseboard('D-B3', 'HS-1')], plant_xml: plants('HP-1', 'HP-2'))))
    expect(results.map(&:status)).to eq [:conflicting_input, :not_mappable]
    expect(by_id(results, 'D-B3').messages.last).to end_with('has no other usable cooling-only PTAC delivery on those premises.')
  end

  it 'names the existing pair when a heating delivery is left over beside it' do
    results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')],
                                            [baseboard('D-B1', 'HS-E'), baseboard('D-B2', 'HS-E', ['Section', 'S-A']), ptac('D-P', 'CS-P')])))
    expect(results.map(&:status)).to eq [:match, :not_mappable]
    expect(results.last.messages.last).to eq "#{pairing}: D-B2 is a heating-only electric baseboard delivery on Section S-A. #{heating_rule}, " \
                                             'and H-1 has no other usable cooling-only PTAC delivery on those premises. Every cooling-only PTAC ' \
                                             'delivery in H-1 is already paired (D-B1 with D-P); if these premises overlap a pair, combine the ' \
                                             'deliveries that serve the same zones.'
  end

  it 'gives each candidate without premises its own hint' do
    systems = facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E'), ptac('D-P', 'CS-P')], premises: []))
    results = match_systems(systems)
    expect(results.map { |r| [r.status, r.record_ids.first, r.blocking] }).to eq [[:missing_input, 'D-B', nil], [:missing_input, 'D-P', nil]]
    expect(results.map(&:messages)).to eq [
      ['Missing LinkedPremises on Delivery or HVACSystem',
       "#{pairing}: D-B is a heating-only electric baseboard delivery, but neither it nor HVACSystem H-1 has LinkedPremises, so BOSS " \
       'cannot pair it. Link it and its cooling-only PTAC delivery (or their HVACSystem) to the premises they serve.'],
      ['Missing LinkedPremises on Delivery or HVACSystem',
       "#{pairing}: D-P is a cooling-only PTAC delivery, but neither it nor HVACSystem H-1 has LinkedPremises, so BOSS cannot pair it. " \
       'Link it and its heating-only delivery (or their HVACSystem) to the premises they serve.']
    ]
  end

  it 'explains a heating-only baseboard whose boiler is not a hot-water boiler, beside a PTAC' do
    steam = baseboard('D-B', 'HS-W').sub('<CoolingSourceID IDref="CS-NC"/>', '')
    results = match_systems(facility(system('H-1', [hot_water('HS-W', 'HP-1'), ptac_source('CS-P')], [steam, ptac('D-P', 'CS-P')],
                                            plant_xml: plants('HP-1').sub('Hot water', 'Steam'))))
    expect(by_id(results, 'D-B').messages).to eq [
      'Missing Delivery/CoolingSourceID',
      "#{pairing}: D-B is a heating-only delivery on Building B-1, but not one hvac_heating_with_terminal_cooling can pair: the heating " \
      'half must be a natural gas Furnace (HeatingMedium Air) on CentralAirDistribution, or a perimeter baseboard on ElectricResistance ' \
      "or on a 'Hot water' boiler plant. So BOSS did not pair it with cooling-only PTAC delivery D-P."
    ]
    expect(by_id(results, 'D-P').messages.last).to end_with('on those premises (D-B cannot be paired; see its reason).')
  end

  it 'explains a PTAC delivery whose zone equipment also has Convection, beside a baseboard' do
    ptac_delivery = ptac('D-P', 'CS-P').sub('<HeatingSourceID IDref="HS-NH"/>', '')
                                       .sub('<ZoneEquipment/>', '<ZoneEquipment><Convection><ConvectionType>Other</ConvectionType></Convection></ZoneEquipment>')
    results = match_systems(facility(system('H-1', [electric('HS-E'), ptac_source('CS-P')], [baseboard('D-B', 'HS-E'), ptac_delivery])))
    expect(by_id(results, 'D-P').messages).to eq [
      'Missing Delivery/HeatingSourceID',
      "#{pairing}: D-P is a cooling-only PTAC delivery on Building B-1, but not one hvac_heating_with_terminal_cooling can pair: the " \
      'cooling half must be a packaged, air-cooled PTAC on ZoneEquipment with no Convection, Radiant or Other. So BOSS did not pair it ' \
      'with heating-only delivery D-B.'
    ]
    expect(by_id(results, 'D-B').messages).to eq [baseboard_row, "#{pairing}: D-B is a heating-only electric baseboard delivery on Building " \
                                                                 "B-1. #{heating_rule}, and H-1 has no other usable cooling-only PTAC " \
                                                                 'delivery on those premises (D-P cannot be paired; see its reason).']
  end

  {
    'a SpotExhaust linked to the furnace delivery' => [
      'O-SPOT', '<auc:SpotExhaust><auc:ExhaustLocation>Restroom</auc:ExhaustLocation></auc:SpotExhaust>', 'Delivery-44989380',
      'Delivery-44989400', :not_mappable, 'Cooling-only PTAC',
      'Delivery-44989400 is a cooling-only PTAC delivery on Building BuildingType-44987420. Its heating-only partner Delivery-44989380 ' \
      'is linked by O-SPOT (SpotExhaust)'
    ],
    'a DOAS linked to the PTAC delivery' => [
      'O-DOAS', '<auc:MechanicalVentilation><auc:VentilationType>Dedicated outdoor air system</auc:VentilationType>' \
                '</auc:MechanicalVentilation>', 'Delivery-44989400',
      'Delivery-44989380', :missing_input, nil,
      'Delivery-44989380 is a heating-only central gas furnace delivery on Building BuildingType-44987420. Its cooling-only PTAC partner ' \
      'Delivery-44989400 is linked by O-DOAS (MechanicalVentilation)'
    ]
  }.each do |label, (other_id, type_xml, linked, left_id, status, configuration, hint)|
    it "names the OtherHVACSystem that took the partner when #{label}" do
      results = match_systems(other_system(hvac_systems(l200_path), other_id, type_xml, linked))
      result = by_id(results, left_id)
      expect([result.status, result.configuration, result.blocking]).to eq [status, configuration, nil]
      expect(result.messages.last).to eq "#{pairing}: #{hint}, which takes it out of conditioning, so they were not paired."
      expect(results.flat_map(&:messages).grep(/Missing Delivery/)).to eq []
    end
  end

  it 'says when a heating delivery and a PTAC delivery on the same premises sit in different HVACSystems' do
    results = match_systems(facility(system('H-1', [electric('HS-E')], [baseboard('D-B', 'HS-E')]),
                                     system('H-2', [ptac_source('CS-P')], [ptac('D-P', 'CS-P')])))
    cross = "#{pairing}: heating-only D-B (HVACSystem H-1) and cooling-only PTAC D-P (HVACSystem H-2) serve the same premises, but BOSS " \
            'pairs deliveries only within one HVACSystem (IDs resolve only inside their own HVACSystem). Put the paired deliveries and ' \
            'their sources in one HVACSystem.'
    expect(results.map { |r| [r.hvac_system_id, r.configuration, r.messages] })
      .to eq [['H-1', 'Baseboard / radiator', [baseboard_row, cross]], ['H-2', 'Cooling-only PTAC', [ptac_row, cross]]]
  end

  # The planner passes the HVACSystems it plans; a proposed system it leaves out must not be named.
  it 'keeps the one-side hint when only one of the two HVACSystems is planned' do
    systems = facility(system('H-1', [electric('HS-E')], [baseboard('D-B', 'HS-E')]),
                       system('H-2', [ptac_source('CS-P')], [ptac('D-P', 'CS-P')]))
    heating_hint = "#{pairing}: D-B is a heating-only electric baseboard delivery on Building B-1. #{heating_rule}, and H-1 has no " \
                   'other usable cooling-only PTAC delivery on those premises.'
    results = BOSS::HvacConfigurationMatcher.new.match(systems, system_ids: ['H-1'])
    expect(results.find { |r| r.hvac_system_id == 'H-1' }.messages).to eq [baseboard_row, heating_hint]
    expect(results.flat_map(&:messages).grep(/HVACSystem H-2/)).to eq []

    excluded = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019', exclude_system_ids: ['H-2'])
    expect(excluded.messages).to eq ["Baseboard / radiator (not_mappable): #{baseboard_row} #{heating_hint}"]
    included = BOSS::BaselineHvacPlanner.new.plan(systems, '90.1-2019', include_system_ids: ['H-2'])
    expect(included.messages.join).to include("#{pairing}: D-P is a cooling-only PTAC")
    expect(included.messages.join).not_to include('H-1', 'D-B')
  end
end
