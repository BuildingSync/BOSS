# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/hvac_configuration_matcher'
require 'BOSS/baseline_hvac_planner'

RSpec.describe BOSS::HvacConfigurationMatcher do
  dx = lambda do |type, condenser = 'CN-AIR'|
    "<CoolingSourceType><DX><DXSystemType>#{type}</DXSystemType>" \
      "<CondenserPlantIDs><CondenserPlantID IDref=\"#{condenser}\"/></CondenserPlantIDs></DX></CoolingSourceType>"
  end
  heat_pump = lambda do |type, backup = 'Electricity'|
    backup_xml = backup ? "<HeatPumpBackupSystemFuel>#{backup}</HeatPumpBackupSystemFuel>" : ''
    "<HeatingSourceType><HeatPump>#{type ? "<HeatPumpType>#{type}</HeatPumpType>" : ''}" \
      "<CoolingSourceID IDref=\"CS-1\"/>#{backup_xml}</HeatPump></HeatingSourceType>"
  end
  central_air = lambda do |terminal, reheat, extra = ''|
    "<CentralAirDistribution><AirDeliveryType>Central fan</AirDeliveryType><TerminalUnit>#{terminal}</TerminalUnit>" \
      "<ReheatSource>#{reheat}</ReheatSource>#{extra}</CentralAirDistribution>"
  end

  electric_resistance = '<HeatingSourceType><ElectricResistance/></HeatingSourceType>'
  gas_furnace = '<PrimaryFuel>Natural gas</PrimaryFuel><HeatingMedium>Air</HeatingMedium><HeatingSourceType><Furnace><FurnaceType>Warm air</FurnaceType></Furnace></HeatingSourceType>'
  hot_water = '<HeatingMedium>Hot water</HeatingMedium><HeatingSourceType><SourceHeatingPlantID IDref="HP-1"/></HeatingSourceType>'
  chilled_water = '<CoolingMedium>Chilled water</CoolingMedium><CoolingSourceType><CoolingPlantID IDref="CP-1"/></CoolingSourceType>'
  no_cooling = '<CoolingSourceType><NoCooling/></CoolingSourceType>'
  no_heating = '<HeatingSourceType><NoHeating/></HeatingSourceType>'
  single_zone_cav = central_air.call('CAV terminal box no reheat', 'None')
  vav_hw = central_air.call('VAV terminal box not fan powered with reheat', 'Heating plant', '<ReheatPlantID IDref="HP-1"/>')
  fan_coil = ->(type) { "<ZoneEquipment><FanBased><FanBasedDistributionType><FanCoil><FanCoilType>#{type}</FanCoilType></FanCoil></FanBasedDistributionType></FanBased></ZoneEquipment>" }

  air_condenser = '<CondenserPlants><CondenserPlant ID="CN-AIR"><AirCooled/></CondenserPlant></CondenserPlants>'
  hydronic_plants = '<HeatingPlants><HeatingPlant ID="HP-1"><Boiler><BoilerType>Hot water</BoilerType></Boiler>' \
                    '<PrimaryFuel>Natural gas</PrimaryFuel></HeatingPlant></HeatingPlants>' \
                    '<CoolingPlants><CoolingPlant ID="CP-1"><Chiller><ChillerType>Vapor compression</ChillerType>' \
                    '<ChillerCompressorDriver>Electric Motor</ChillerCompressorDriver>' \
                    '<CondenserPlantIDs><CondenserPlantID IDref="CN-TOWER"/></CondenserPlantIDs></Chiller></CoolingPlant></CoolingPlants>' \
                    '<CondenserPlants><CondenserPlant ID="CN-TOWER"><WaterCooled>' \
                    '<WaterCooledCondenserType>Cooling tower</WaterCooledCondenserType></WaterCooled></CondenserPlant></CondenserPlants>'
  all_plants = hydronic_plants + air_condenser
  premises = '<LinkedPremises><ThermalZone><LinkedThermalZoneID IDref="TZ-1"/></ThermalZone></LinkedPremises>'

  # One HVACSystem with a single HS/CS/Delivery triple plus optional plants and other systems.
  system_xml = lambda do |delivery:, heating:, cooling:, zoning: nil, plants: all_plants, others: '', delivery_refs: nil,
                          delivery_premises: premises, cooling_extra: ''|
    refs = delivery_refs || '<HeatingSourceID IDref="HS-1"/><CoolingSourceID IDref="CS-1"/>'
    zoning_xml = zoning ? "<ZoningSystemType>#{zoning}</ZoningSystemType>" : ''
    '<HeatingAndCoolingSystems>' \
      "#{zoning_xml}<HeatingSources><HeatingSource ID=\"HS-1\">#{heating}</HeatingSource></HeatingSources>" \
      "<CoolingSources><CoolingSource ID=\"CS-1\">#{cooling}#{cooling_extra}</CoolingSource></CoolingSources>" \
      "<Deliveries><Delivery ID=\"D-1\">#{delivery_premises}<DeliveryType>#{delivery}</DeliveryType>#{refs}</Delivery></Deliveries>" \
      "</HeatingAndCoolingSystems><Plants>#{plants}</Plants>#{others}"
  end

  # system_xml carries every plant for every case, so most cases leave plants unreferenced; their
  # :unused note is dropped unless keep_unused is true (see 'unreferenced sources and plants').
  def match_from(body, prefix: nil, keep_unused: false, **options)
    ns = prefix ? "xmlns:#{prefix}=\"http://buildingsync.net/schemas/bedes-auc/2019\"" : ''
    xml = "<BuildingSync #{ns}><HVACSystems><HVACSystem ID=\"HVAC-1\">#{body}</HVACSystem></HVACSystems></BuildingSync>"
    xml = xml.gsub(%r{<(/?)([A-Za-z])}, "<\\1#{prefix}:\\2") if prefix
    doc = REXML::Document.new(xml)
    results = described_class.new(**options).match(doc.root.elements.to_a.first)
    keep_unused ? results : results.reject { |result| result.basis == :unused }
  end

  exact_cases = {
    'Packaged Terminal Air Conditioner' => ['hvac_ptac', { delivery: '<ZoneEquipment/>', heating: electric_resistance,
                                                           cooling: dx.call('Packaged terminal air conditioner (PTAC)') }],
    'Packaged Terminal Heat Pump' => ['hvac_pthp', { delivery: '<ZoneEquipment/>', heating: heat_pump.call('Packaged Terminal'),
                                                     cooling: dx.call('Packaged terminal heat pump (PTHP)') }],
    'Packaged Rooftop Air Conditioner' => ['hvac_packaged_rooftop_ac', { delivery: single_zone_cav, heating: gas_furnace,
                                                                         cooling: dx.call('Packaged/unitary direct expansion/RTU'),
                                                                         zoning: 'Single zone' }],
    'Packaged Rooftop Heat Pump' => ['hvac_packaged_rooftop_heat_pump', { delivery: single_zone_cav,
                                                                          heating: heat_pump.call('Packaged Unitary'),
                                                                          cooling: dx.call('Packaged/unitary heat pump'),
                                                                          zoning: 'Single zone' }],
    'Warm Air Furnace' => ['hvac_warm_air_furnace', { delivery: single_zone_cav, heating: gas_furnace, cooling: no_cooling,
                                                      zoning: 'Single zone' }],
    'Four Pipe Fan Coil Unit' => ['hvac_four_pipe_fan_coil', { delivery: fan_coil.call('Fan coil 4 pipe'), heating: hot_water,
                                                               cooling: chilled_water }],
    'VAV with Hot Water Reheat' => ['hvac_vav_hw_reheat', { delivery: vav_hw, heating: hot_water, cooling: chilled_water,
                                                            zoning: 'Multi zone', cooling_extra: '<Quantity>1</Quantity>' }],
    'Packaged Rooftop VAV with Hot Water Reheat' => ['hvac_packaged_rooftop_vav_hw_reheat', {
      delivery: vav_hw, heating: hot_water, cooling: dx.call('Packaged/unitary direct expansion/RTU'), zoning: 'Multi zone',
      cooling_extra: '<Quantity>1</Quantity>'
    }],
    'VRF Terminal Unit' => ['hvac_vrf', { delivery: fan_coil.call('VRF terminal units'), heating: heat_pump.call(nil, nil),
                                          cooling: dx.call('Variable refrigerant flow'), cooling_extra: '<Quantity>1</Quantity>' }]
  }

  describe 'exact matches' do
    exact_cases.each do |configuration, (measure, args)|
      it "matches #{measure} for #{configuration}" do
        results = match_from(system_xml.call(**args))
        expect(results.length).to eq(1)
        result = results.first
        expect(result.messages).to eq([])
        expect(result).to have_attributes(status: :match, configuration: configuration, measure: measure,
                                          hvac_system_id: 'HVAC-1', premises: [{ type: 'ThermalZone', id: 'TZ-1' }])
      end
    end

    it 'groups VAV by cooling source and fan coils by plant tuple' do
      vav = match_from(system_xml.call(**exact_cases['VAV with Hot Water Reheat'][1])).first
      fcu = match_from(system_xml.call(**exact_cases['Four Pipe Fan Coil Unit'][1])).first
      expect(vav.group_key).to eq([:cooling_source, 'CS-1'])
      expect(fcu.group_key).to eq([:plants, 'HP-1', 'CP-1', 'CN-TOWER'])
    end

    it 'treats an empty FanBasedDistributionType as absent' do
      args = exact_cases['Packaged Terminal Air Conditioner'][1]
      delivery = '<ZoneEquipment><FanBased><FanBasedDistributionType/></FanBased></ZoneEquipment>'
      expect(match_from(system_xml.call(**args, delivery:)).first.status).to eq(:match)
    end

    it 'accepts FurnaceType Other or absent and rejects other furnace types' do
      args = exact_cases['Warm Air Furnace'][1]
      other = match_from(system_xml.call(**args, heating: gas_furnace.sub('Warm air', 'Other'))).first
      absent = match_from(system_xml.call(**args, heating: gas_furnace.sub('<FurnaceType>Warm air</FurnaceType>', ''))).first
      steam = match_from(system_xml.call(**args, heating: gas_furnace.sub('Warm air', 'Steam'))).first
      expect([other.status, absent.status, steam.status]).to eq([:match, :match, :conflicting_input])
    end

    it 'passes the heat pump backup fuel as a measure argument' do
      args = exact_cases['Packaged Rooftop Heat Pump'][1]
      electric = match_from(system_xml.call(**args)).first
      gas = match_from(system_xml.call(**args, heating: heat_pump.call('Packaged Unitary', 'Natural gas'))).first
      expect(electric.measure_arguments).to eq('supplemental_heating_fuel' => 'Electricity')
      expect(gas).to have_attributes(status: :match, measure_arguments: { 'supplemental_heating_fuel' => 'NaturalGas' })
    end

    it 'treats CS/Quantity as a guard on VAV and VRF rows' do
      ['VAV with Hot Water Reheat', 'VRF Terminal Unit'].each do |configuration|
        args = exact_cases[configuration][1]
        expect(match_from(system_xml.call(**args, cooling_extra: '')).first.status).to eq(:match)
        expect(match_from(system_xml.call(**args, cooling_extra: '<Quantity>2</Quantity>')).first.status).to eq(:conflicting_input)
      end
    end

    it 'reads an omitted condenser reference as air-cooled for packaged DX but not VRF' do
      strip = ->(xml) { xml.sub(%r{<CondenserPlantIDs>.*?</CondenserPlantIDs>}, '') }
      ['Packaged Terminal Air Conditioner', 'Packaged Rooftop Heat Pump', 'Packaged Rooftop VAV with Hot Water Reheat'].each do |configuration|
        args = exact_cases[configuration][1]
        expect(match_from(system_xml.call(**args, cooling: strip.call(args[:cooling]))).first.status).to eq(:match)
      end
      vrf = exact_cases['VRF Terminal Unit'][1]
      expect(match_from(system_xml.call(**vrf, cooling: strip.call(vrf[:cooling]))).first.status).not_to eq(:match)
    end

    it 'ignores namespace prefixes' do
      result = match_from(system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1]), prefix: 'auc').first
      expect(result).to have_attributes(status: :match, measure: 'hvac_ptac')
    end

    # The outdoor-air air loop each match builds: one per zone, one for all zones, or none (zone equipment).
    per_zone = ['Packaged Rooftop Air Conditioner', 'Packaged Rooftop Heat Pump', 'Warm Air Furnace']
    shared = ['VAV with Hot Water Reheat', 'Packaged Rooftop VAV with Hot Water Reheat']
    exact_cases.each do |configuration, (_, args)|
      layout = { per_zone => :per_zone, shared => :shared }.find { |list, _| list.include?(configuration) }&.last
      it "gives #{configuration} #{layout ? "a #{layout} air loop on its delivery" : 'no air loop'}" do
        expect(match_from(system_xml.call(**args)).first.air_loop).to eq(layout && { layout:, delivery_ids: ['D-1'] })
      end
    end
  end

  describe 'shared plant references' do
    let(:vav) { system_xml.call(**exact_cases['VAV with Hot Water Reheat'][1], plants: '') }
    let(:owner) { "<HVACSystem ID='Owner'><Plants>#{hydronic_plants}</Plants></HVACSystem>" }
    let(:consumer) { "<HVACSystem ID='Consumer'>#{vav}</HVACSystem>" }
    let(:matcher) { described_class.new }

    def shared_systems(body, extra: '', prefix: false)
      xml = "<BuildingSync xmlns:b='urn:buildingsync'>#{extra}<HVACSystems>#{body}</HVACSystems></BuildingSync>"
      xml = xml.gsub(%r{<(/?)([A-Za-z])}, '<\1b:\2') if prefix
      described_class::Context.nodes(REXML::Document.new(xml).root, 'HVACSystems').first
    end

    def consumer_result(body, **options)
      matcher.match(shared_systems(body, **options)).find { |r| r.hvac_system_id == 'Consumer' }
    end

    it 'resolves shared heat, reheat, chilled water and tower in either order, even with prefixes' do
      [owner + consumer, consumer + owner].each do |body|
        results = matcher.match(shared_systems(body, prefix: true))
        expect(results.select(&:blocking?)).to contain_exactly(have_attributes(status: :match, measure: 'hvac_vav_hw_reheat',
          plant_ids: { heating_plant: 'HP-1', cooling_plant: 'CP-1', condenser_plant: 'CN-TOWER' }))
        expect(results.map(&:basis)).not_to include(:unused)
      end
      expect(consumer_result(consumer).status).to eq(:conflicting_input) # no registry from the previous call
    end

    it 'follows the chiller to a third system, leaving genuinely unused records on its owner' do
      split = owner.sub('<CondenserPlants>', "</Plants></HVACSystem><HVACSystem ID='Tower'><Plants>#{air_condenser}<CondenserPlants>")
      results = matcher.match(shared_systems(split + consumer))
      expect(results.select(&:blocking?).map(&:status)).to eq([:match])
      expect(results.select { |r| r.basis == :unused }).to contain_exactly(have_attributes(hvac_system_id: 'Tower', record_ids: ['CN-AIR']))
    end

    it 'counts remote use on an owner with its own unrelated delivery, but not when the consumer is excluded' do
      ptac = system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1])
                       .gsub(/(HS|CS|D)-1/, '\1-local')
      systems = shared_systems("<HVACSystem ID='Local'>#{ptac}</HVACSystem>#{consumer}")
      expect(matcher.match(systems).map(&:status)).to eq([:match, :match])
      local = matcher.match(systems, system_ids: ['Local']).select { |r| r.hvac_system_id == 'Local' }
      expect(local.last).to have_attributes(basis: :unused, record_ids: %w[HP-1 CP-1 CN-TOWER])
    end

    it 'resolves an explicit remote DX condenser but never borrows a source or delivery' do
      ptac = system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1], plants: '')
      body = consumer.sub(vav, ptac) + owner.sub(hydronic_plants, air_condenser)
      expect(consumer_result(body)).to have_attributes(status: :match, plant_ids: { dx_condenser: 'CN-AIR' })
      source = body[/<HeatingSources>.*?<\/HeatingSources>/]
      moved = body.sub(source, '').sub("ID='Owner'>", "ID='Owner'><HeatingAndCoolingSystems>#{source}</HeatingAndCoolingSystems>")
      expect(consumer_result(moved).messages.join).to include("'HS-1' does not resolve to a heating_source")
      ventilation = '<OtherHVACSystems><OtherHVACSystem ID="OA"><OtherHVACType><MechanicalVentilation/></OtherHVACType>' \
                    '<Integration>Integrated</Integration><LinkedDeliveryIDs><LinkedDeliveryID IDref="D-1"/></LinkedDeliveryIDs>' \
                    '</OtherHVACSystem></OtherHVACSystems>'
      linked = body.sub("ID='Owner'>", "ID='Owner'>#{ventilation}")
      expect(matcher.match(shared_systems(linked)).flat_map(&:messages).join).to include("LinkedDeliveryID 'D-1' does not resolve")
    end

    it 'rejects duplicate IDs anywhere in the document, even when a local record would otherwise match' do
      local = consumer.sub('<Plants></Plants>', "<Plants>#{hydronic_plants}</Plants>")
      ["<Space ID='HP-1'/>", "<HeatingPlant ID='HP-1'/>", "<CondenserPlant ID='CN-TOWER'/>"].each do |extra|
        result = consumer_result(local, extra:)
        expect(result.status).to eq(:conflicting_input)
        expect(result.messages.join).to include('ambiguous')
      end
      expect(consumer_result(local + owner).status).to eq(:conflicting_input)
    end

    it 'reports broken, blank, wrong-kind and repeated plant references as conflicts' do
      %w[SourceHeatingPlantID ReheatPlantID CoolingPlantID CondenserPlantID].each do |name|
        body = consumer + owner
        tag = body[%r{<#{name} IDref="[^"]+"/>}]
        ["<#{name}/>", "<#{name} IDref=' '/>", "<#{name} IDref='missing'/>", "<#{name} IDref='HS-1'/>", tag * 2].each do |bad|
          result = consumer_result(body.sub(tag, bad))
          expect(result.status).to eq(:conflicting_input), bad
          expect(result.messages.join).to include(name)
        end
      end
    end

    it 'does not use different heating and reheat plants even if both are boilers' do
      second = owner[/<HeatingPlant ID=.*?<\/HeatingPlant>/].sub('HP-1', 'HP-2')
      body = consumer.sub('ReheatPlantID IDref="HP-1"', 'ReheatPlantID IDref="HP-2"') + owner.sub('</HeatingPlants>', "#{second}</HeatingPlants>")
      expect(consumer_result(body)).to have_attributes(status: :conflicting_input, messages: [include('ReheatPlantID', 'HP-2', 'HP-1')])
    end

    it 'does not import excluded or proposed plants or count excluded consumers as users' do
      systems = shared_systems(consumer + owner)
      expect(matcher.match(systems, system_ids: ['Consumer']).first.status).to eq(:conflicting_input)
      expect(matcher.match(systems, system_ids: ['Owner']).last).to have_attributes(status: :missing_input, blocking?: true)
      %w[Owner HP-1 CP-1 CN-TOWER].each do |id|
        extra = "<Measure><TypeOfMeasure><ModifiedSystem IDref='#{id}'/></TypeOfMeasure></Measure>"
        expect(consumer_result(consumer + owner, extra:)).to have_attributes(status: :conflicting_input, messages: include(include('proposed')))
      end
    end

    it 'permits different sections of the modeled building but not a foreign plant owner' do
      extra = '<Facilities><Facility ID="F"><Sites><Site ID="S"><Buildings><Building ID="B"><Sections>' \
              '<Section ID="A"/><Section ID="B2"/></Sections></Building><Building ID="Other"><Sections><Section ID="X"/>' \
              '</Sections></Building></Buildings></Site></Sites></Facility></Facilities>'
      link = ->(id) { "<LinkedPremises><Section><LinkedSectionID IDref='#{id}'/></Section></LinkedPremises>" }
      body = consumer.sub(premises, link.call('A')) + owner.sub('<Plants>', "#{link.call('B2')}<Plants>")
      expect(consumer_result(body, extra:).status).to eq(:match)
      expect(consumer_result(body.sub(link.call('B2'), link.call('X')), extra:).status).to eq(:conflicting_input)
    end
  end

  describe 'non-match results' do
    {
      'mapping gap for fan-powered VAV with electric reheat' => [
        :mapping_gap, 'hvac_packaged_rooftop_vav_electric_reheat',
        { delivery: central_air.call('VAV terminal box fan powered with reheat', 'Local electric resistance'),
          heating: electric_resistance, cooling: dx.call('Packaged/unitary direct expansion/RTU'), zoning: 'Multi zone' }
      ],
      'mapping gap for ground source heat pump' => [
        :mapping_gap, 'hvac_ground_source_heat_pump',
        { delivery: '<ZoneEquipment/>', heating: heat_pump.call(nil, nil), cooling: dx.call('Other', 'CN-G'),
          plants: '<CondenserPlants><CondenserPlant ID="CN-G"><GroundSource/></CondenserPlant></CondenserPlants>' }
      ],
      'not mappable for split DX' => [
        :not_mappable, nil,
        { delivery: single_zone_cav, heating: gas_furnace, cooling: dx.call('Split DX air conditioner'), zoning: 'Single zone' }
      ],
      'not mappable for two-pipe fan coil' => [
        :not_mappable, nil, { delivery: fan_coil.call('Fan coil 2 pipe'), heating: hot_water, cooling: chilled_water }
      ],
      'not mappable for air-cooled chiller' => [
        :not_mappable, nil,
        { delivery: fan_coil.call('Fan coil 4 pipe'), heating: hot_water, cooling: chilled_water,
          plants: all_plants.sub('<WaterCooled><WaterCooledCondenserType>Cooling tower</WaterCooledCondenserType></WaterCooled>',
                                 '<AirCooled/>') }
      ],
      'missing input when the cooling source reference is absent' => [
        :missing_input, nil,
        { delivery: '<ZoneEquipment/>', heating: electric_resistance, cooling: dx.call('Packaged terminal air conditioner (PTAC)'),
          delivery_refs: '<HeatingSourceID IDref="HS-1"/>' }
      ],
      'missing input when the delivery has no linked premises' => [
        :missing_input, nil,
        { delivery: '<ZoneEquipment/>', heating: electric_resistance, cooling: dx.call('Packaged terminal air conditioner (PTAC)'),
          delivery_premises: '' }
      ],
      'missing input when detailed data identifies no configuration' => [
        :missing_input, nil, { delivery: '<ZoneEquipment/>', heating: electric_resistance, cooling: no_cooling }
      ],
      'conflicting input for a broken condenser reference' => [
        :conflicting_input, nil,
        { delivery: '<ZoneEquipment/>', heating: electric_resistance,
          cooling: dx.call('Packaged terminal air conditioner (PTAC)', 'CN-MISSING') }
      ],
      'conflicting input for a failed fuel guard' => [
        :conflicting_input, nil,
        { delivery: '<ZoneEquipment/>', heating: "<PrimaryFuel>Natural gas</PrimaryFuel>#{electric_resistance}",
          cooling: dx.call('Packaged terminal air conditioner (PTAC)') }
      ],
      'conflicting input for a required-absent element' => [
        :conflicting_input, nil,
        { delivery: fan_coil.call('Fan coil 4 pipe'),
          heating: electric_resistance, cooling: dx.call('Packaged terminal air conditioner (PTAC)') }
      ],
      'conflicting input for four-pipe fan coil with 2 pipe configuration' => [
        :conflicting_input, nil,
        { delivery: fan_coil.call('Fan coil 4 pipe').sub('</FanCoilType>', '</FanCoilType><HVACPipeConfiguration>2 pipe</HVACPipeConfiguration>'),
          heating: hot_water, cooling: chilled_water }
      ]
    }.each do |description, (status, measure, args)|
      it "reports #{description}" do
        results = match_from(system_xml.call(**args))
        expect(results.length).to eq(1)
        expect(results.first.status).to eq(status)
        expect(results.first.measure).to eq(measure)
        expect(results.first.messages).not_to be_empty
      end
    end

    it 'names a cooling-only PTAC ahead of the generic row, which keeps fan coils, VRF and radiant' do
      ptac = match_from(system_xml.call(delivery: '<ZoneEquipment/>', heating: no_heating,
                                        cooling: dx.call('Packaged terminal air conditioner (PTAC)'))).first
      expect([ptac.status, ptac.configuration]).to eq([:not_mappable, 'Cooling-only PTAC'])
      four_pipe = match_from(system_xml.call(delivery: fan_coil.call('Fan coil 4 pipe'), heating: no_heating, cooling: chilled_water)).first
      expect([four_pipe.status, four_pipe.configuration]).to eq([:not_mappable, 'Heating-only or cooling-only paired system'])
    end

    it 'reports family-only data as missing input' do
      result = match_from('<PrincipalHVACSystemType>Packaged Rooftop Air Conditioner</PrincipalHVACSystemType>').first
      expect(result.status).to eq(:missing_input)
      expect(result.messages.first).to include('family-level data')
    end

    it 'names the sources and plants of an HVACSystem without deliveries as its records, so it is not family-level' do
      body = "<HeatingAndCoolingSystems><HeatingSources><HeatingSource ID=\"HS-1\">#{gas_furnace}</HeatingSource></HeatingSources>" \
             "</HeatingAndCoolingSystems><Plants>#{hydronic_plants}</Plants>" \
             '<PrincipalHVACSystemType>Packaged Rooftop Air Conditioner</PrincipalHVACSystemType>'
      results = match_from(body, keep_unused: true)
      expect(results.length).to eq(1)
      expect(results.first).to have_attributes(status: :missing_input, record_ids: ['HS-1', 'HP-1', 'CP-1', 'CN-TOWER'], blocking: nil)
      expect(results.first.messages).to eq(['HVACSystem has HeatingSource, CoolingSource or plant records (HS-1, HP-1, CP-1, CN-TOWER; ' \
                                            'family-level: Packaged Rooftop Air Conditioner) but no Delivery or OtherHVACSystem records ' \
                                            'in this HVACSystem; add one that references them to select a topology.'])
    end

    it 'keeps an HVACSystem whose only sources are NoHeating and NoCooling placeholders family-level' do
      body = "<HeatingAndCoolingSystems><HeatingSources><HeatingSource ID=\"HS-NH\">#{no_heating}</HeatingSource></HeatingSources>" \
             "<CoolingSources><CoolingSource ID=\"CS-NC\">#{no_cooling}</CoolingSource></CoolingSources></HeatingAndCoolingSystems>" \
             '<PrincipalHVACSystemType>Packaged Terminal Air Conditioner</PrincipalHVACSystemType>'
      results = match_from(body, keep_unused: true)
      expect(results.length).to eq(1)
      expect(results.first).to have_attributes(status: :missing_input, record_ids: ['HVAC-1'])
      expect(results.first.messages).to eq(['Only family-level data (Packaged Terminal Air Conditioner); detailed records are ' \
                                            'required to select a topology.'])
    end

    it 'names the sibling HVACSystem that references the plants of a plants-only HVACSystem' do
      xml = '<BuildingSync><HVACSystems><HVACSystem ID="H-P"><Plants><HeatingPlants><HeatingPlant ID="HP-1"><Boiler/></HeatingPlant>' \
            '</HeatingPlants></Plants></HVACSystem><HVACSystem ID="H-D"><HeatingAndCoolingSystems><HeatingSources>' \
            "<HeatingSource ID=\"HS-B\">#{hot_water}</HeatingSource></HeatingSources></HeatingAndCoolingSystems></HVACSystem>" \
            '</HVACSystems></BuildingSync>'
      results = described_class.new.match(REXML::Document.new(xml).root.elements.to_a.first)
      expect(results.first).to have_attributes(hvac_system_id: 'H-P', status: :missing_input, record_ids: ['HP-1'])
      expect(results.first.messages).to eq(['HVACSystem has HeatingSource, CoolingSource or plant records (HP-1) but no Delivery or ' \
                                            'OtherHVACSystem records in this HVACSystem; referenced from H-D, but no retained delivery ' \
                                            'reaches them. Only plants can be shared; sources and deliveries must be local.'])
    end

    it 'reports duplicate IDs as conflicting input' do
      body = system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1]).sub('CN-AIR"><AirCooled/>', 'HS-1"><AirCooled/>')
      expect(match_from(body).first.status).to eq(:conflicting_input)
    end

    it 'inherits HVACSystem linked premises when the delivery has none' do
      system_premises = '<LinkedPremises><Building><LinkedBuildingID IDref="B-1"/></Building></LinkedPremises>'
      body = system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1], delivery_premises: '') + system_premises
      expect(match_from(body).first).to have_attributes(status: :match, premises: [{ type: 'Building', id: 'B-1' }])
    end

    it 'keeps delivery linked premises over HVACSystem linked premises' do
      system_premises = '<LinkedPremises><Building><LinkedBuildingID IDref="B-1"/></Building></LinkedPremises>'
      body = system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1]) + system_premises
      expect(match_from(body).first.premises).to eq([{ type: 'ThermalZone', id: 'TZ-1' }])
    end
  end

  describe 'ventilation and other HVAC systems' do
    ventilation_delivery = "<Delivery ID=\"D-V\">#{premises}<DeliveryType>#{single_zone_cav}</DeliveryType>" \
                           '<HeatingSourceID IDref="HS-V"/><CoolingSourceID IDref="CS-V"/></Delivery>'
    other = lambda do |type_xml, links: '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-V"/></LinkedDeliveryIDs>',
                       integration: 'Stand-alone'|
      "<OtherHVACSystems><OtherHVACSystem ID=\"O-1\"><OtherHVACType>#{type_xml}</OtherHVACType>" \
        "<Integration>#{integration}</Integration>#{links}</OtherHVACSystem></OtherHVACSystems>"
    end
    mechanical = ->(type) { "<MechanicalVentilation><VentilationType>#{type}</VentilationType></MechanicalVentilation>" }

    with_ventilation = lambda do |others, ventilation_heating: no_heating|
      system_xml.call(**exact_cases['Packaged Terminal Air Conditioner'][1], others: others)
                .sub('</HeatingSources>', "<HeatingSource ID=\"HS-V\">#{ventilation_heating}</HeatingSource></HeatingSources>")
                .sub('</CoolingSources>', "<CoolingSource ID=\"CS-V\">#{no_cooling}</CoolingSource></CoolingSources>")
                .sub('</Deliveries>', "#{ventilation_delivery}</Deliveries>")
    end

    it 'matches PTAC plus DOAS as separate results' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Dedicated outdoor air system'))))
      expect(results.map { |r| [r.status, r.measure] }).to eq([[:match, 'hvac_ptac'], [:match, 'hvac_doas']])
      expect(results.last.group_key).to eq([:other, 'O-1'])
      expect(results.last.record_ids).to eq(['O-1', 'D-V'])
    end

    it 'matches ventilation only for supply-only ventilation' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Supply only'))))
      expect(results.last).to have_attributes(status: :match, measure: 'hvac_ventilation_only')
    end

    describe 'premises of DOAS, ventilation-only and recovery records' do
      section = ->(id) { "<LinkedPremises><Section><LinkedSectionID IDref=\"#{id}\"/></Section></LinkedPremises>" }
      system_premises = '<LinkedPremises><Building><LinkedBuildingID IDref="B-1"/></Building></LinkedPremises>'
      # The ventilation delivery D-V on Section S-1 instead of ThermalZone TZ-1.
      on_section = ->(body) { body.sub("<Delivery ID=\"D-V\">#{premises}", "<Delivery ID=\"D-V\">#{section.call('S-1')}") }

      it 'gives a DOAS without LinkedPremises the premises of the delivery it links' do
        body = on_section.call(with_ventilation.call(other.call(mechanical.call('Dedicated outdoor air system')))) + system_premises
        expect(match_from(body).last).to have_attributes(status: :match, measure: 'hvac_doas', premises: [{ type: 'Section', id: 'S-1' }])
      end

      it 'gives a ventilation-only record the union of its linked deliveries premises' do
        second = "<Delivery ID=\"D-V2\">#{section.call('S-2')}<DeliveryType>#{single_zone_cav}</DeliveryType>" \
                 '<HeatingSourceID IDref="HS-V"/><CoolingSourceID IDref="CS-V"/></Delivery>'
        links = '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-V"/><LinkedDeliveryID IDref="D-V2"/></LinkedDeliveryIDs>'
        body = on_section.call(with_ventilation.call(other.call(mechanical.call('Supply only'), links:))).sub('</Deliveries>', "#{second}</Deliveries>")
        expect(match_from(body).last).to have_attributes(status: :match, measure: 'hvac_ventilation_only',
                                                         premises: [{ type: 'Section', id: 'S-1' }, { type: 'Section', id: 'S-2' }])
      end

      it "keeps the record's own LinkedPremises, and the HVACSystem's when no link resolves" do
        doas = on_section.call(with_ventilation.call(other.call(mechanical.call('Dedicated outdoor air system'))))
        own = doas.sub('<Integration>', "#{section.call('S-9')}<Integration>")
        expect(match_from(own).last.premises).to eq([{ type: 'Section', id: 'S-9' }])
        broken = with_ventilation.call(other.call(mechanical.call('Dedicated outdoor air system'),
                                                  links: '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-X"/></LinkedDeliveryIDs>'))
        expect(match_from(broken + system_premises).last).to have_attributes(status: :conflicting_input,
                                                                             premises: [{ type: 'Building', id: 'B-1' }])
      end

      it 'gives integrated recovery without LinkedPremises the premises of the delivery it links' do
        hrv = "<OtherHVACSystems><OtherHVACSystem ID='O-1'><OtherHVACType>#{mechanical.call('Heat recovery ventilator')}</OtherHVACType>" \
              '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-1"/></LinkedDeliveryIDs>' \
              '<Integration>Integrated with central air distribution</Integration></OtherHVACSystem></OtherHVACSystems>'
        args = exact_cases['Packaged Rooftop Heat Pump'][1].merge(delivery_premises: section.call('S-1'), others: hrv)
        results = match_from(system_xml.call(**args) + system_premises)
        expect(results.last).to have_attributes(status: :match, measure: 'upgrade_hvac_exhaust_air_energy_or_heat_recovery',
                                                premises: [{ type: 'Section', id: 'S-1' }])
      end
    end

    it 'reports conditioned DOAS as not mappable' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Dedicated outdoor air system')),
                                                 ventilation_heating: electric_resistance))
      expect(results.last.status).to eq(:not_mappable)
    end

    it 'lets a stand-alone energy recovery ventilator own its delivery and reports it as not mappable' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Energy recovery ventilator'))))
      expect(results.map { |r| [r.status, r.measure] }).to eq([[:match, 'hvac_ptac'], [:not_mappable, nil]])
      expect(results.last).to have_attributes(record_ids: ['O-1', 'D-V'], blocking: nil)
      expect(results.last.messages.join).to include('Stand-alone HRV/ERV', 'no measure creates one')
    end

    ['', 'Integrated with central air distribution'].each do |integration|
      it "reports an ERV on its own unconditioned air path (Integration '#{integration}') as not mappable, with no ComStock match" do
        record = other.call(mechanical.call('Energy recovery ventilator'), integration:)
        record = record.sub('<Integration></Integration>', '')
        results = match_from(with_ventilation.call(record))
        expect(results.map { |r| [r.status, r.measure] }).to eq([[:match, 'hvac_ptac'], [:not_mappable, nil]])
        expect(results.last.messages.join).to include('ventilation-only air path', 'D-V')
      end
    end

    rtu_hp = exact_cases['Packaged Rooftop Heat Pump'][1]
    recovery = lambda do |type: 'Energy recovery ventilator', integration: 'Integrated with central air distribution', links: ['D-1'], extra: '', id: 'O-1'|
      link_xml = links.map { |l| "<LinkedDeliveryID IDref=\"#{l}\"/>" }.join
      integration_xml = integration ? "<Integration>#{integration}</Integration>" : ''
      "<OtherHVACSystem ID=\"#{id}\"><OtherHVACType><MechanicalVentilation><VentilationType>#{type}</VentilationType>" \
        "#{extra}</MechanicalVentilation></OtherHVACType><LinkedDeliveryIDs>#{link_xml}</LinkedDeliveryIDs>" \
        "#{integration_xml}</OtherHVACSystem>"
    end
    with_recovery = lambda do |*records, args: rtu_hp|
      system_xml.call(**args, others: "<OtherHVACSystems>#{records.join}</OtherHVACSystems>")
    end

    ['Energy recovery ventilator', 'Heat recovery ventilator'].each do |type|
      it "matches integrated #{type} to the ComStock measure and keeps the conditioning delivery" do
        results = match_from(with_recovery.call(recovery.call(type:)))
        expect(results.map { |r| [r.status, r.measure] }).to eq(
          [[:match, 'hvac_packaged_rooftop_heat_pump'], [:match, 'upgrade_hvac_exhaust_air_energy_or_heat_recovery']]
        )
        expect(results.last).to have_attributes(record_ids: ['O-1', 'D-1'], group_key: [:recovery, 'O-1'],
                                                measure_arguments: { 'ventilation_type' => type })
      end
    end

    it 'infers central integration when every linked delivery is central air' do
      results = match_from(with_recovery.call(recovery.call(integration: nil)))
      expect(results.map(&:status)).to eq([:match, :match])
      expect(results.last.messages.join).to match(/Integration inferred/)
    end

    it 'reports missing integration without linked deliveries as missing links' do
      results = match_from(with_recovery.call(recovery.call(integration: nil, links: [])))
      expect(results.map(&:status)).to eq([:match, :missing_input])
      expect(results.last.messages).to eq(['Missing LinkedDeliveryIDs.'])
    end

    it 'reports the broken link, not the missing integration, when both are wrong' do
      results = match_from(with_recovery.call(recovery.call(integration: nil, links: ['D-X'])))
      expect(results.last.status).to eq(:conflicting_input)
      expect(results.last.messages.join).to match(/'D-X' does not resolve/)
    end

    it 'says why integration cannot be inferred for a zone-equipment link' do
      results = match_from(with_recovery.call(recovery.call(integration: nil), args: exact_cases['Packaged Terminal Air Conditioner'][1]))
      expect(results.last.status).to eq(:missing_input)
      expect(results.last.messages.join).to match(/can't be inferred: Delivery 'D-1' is not central/)
    end

    it 'keeps explicit local-air recovery not mappable even without links' do
      results = match_from(with_recovery.call(recovery.call(integration: 'Integrated with local air distribution', links: [])))
      expect(results.last.status).to eq(:not_mappable)
    end

    {
      'Heat recovery ventilator' => 'latent effectiveness to 0',
      'Energy recovery ventilator' => 'the comstock_erv preset to every heat exchanger, including those 90.1 requires'
    }.each do |type, text|
      it "explains what ComStock and BOSS build for a #{type}" do
        messages = match_from(with_recovery.call(recovery.call(type:))).last.messages.join(' ')
        expect(messages).to include(text, 'Where 90.1 requires energy recovery', 'kitchen or dining')
      end
    end

    ['FullServiceRestaurant', 'quickservicerestaurant'].each do |building_type|
      it "reports recovery in a #{building_type} as a non-blocking policy note, since ComStock skips it" do
        results = match_from(with_recovery.call(recovery.call), building_type:)
        expect(results.first).to have_attributes(status: :match, measure: 'hvac_packaged_rooftop_heat_pump')
        expect(results.last).to have_attributes(status: :not_mappable, measure: nil, blocking: false, basis: :policy)
        expect(results.last.messages.join).to include("excludes building type '#{building_type}'")
      end
    end

    it 'keeps the strict no-measure result for a restaurant when approximations are off' do
      results = match_from(with_recovery.call(recovery.call), building_type: 'FullServiceRestaurant', allow_approximations: false)
      expect(results.last).to have_attributes(status: :not_mappable, blocking: nil)
      expect(results.last.messages.join).to include('no buildingsync-measures-gem measure')
    end

    it 'reports local-air recovery as not mappable' do
      results = match_from(with_recovery.call(recovery.call(integration: 'Integrated with local air distribution')))
      expect(results.map(&:status)).to eq([:match, :not_mappable])
    end

    it 'reports missing links as missing input' do
      expect(match_from(with_recovery.call(recovery.call(links: []))).last.status).to eq(:missing_input)
    end

    it 'reports broken and overlapping links as conflicting input' do
      expect(match_from(with_recovery.call(recovery.call(links: ['D-X']))).last.status).to eq(:conflicting_input)
      results = match_from(with_recovery.call(recovery.call, recovery.call(id: 'O-2')))
      expect(results.map(&:status)).to eq([:match, :conflicting_input, :conflicting_input])
    end

    it 'reports recovery on zone equipment deliveries as conflicting input' do
      results = match_from(with_recovery.call(recovery.call, args: exact_cases['Packaged Terminal Air Conditioner'][1]))
      expect(results.map(&:status)).to eq([:match, :conflicting_input])
    end

    {
      'DemandControlVentilation true' => ['<DemandControlVentilation>true</DemandControlVentilation>', 'MV/DemandControlVentilation'],
      'DemandControlVentilation 1' => ['<DemandControlVentilation>1</DemandControlVentilation>', 'MV/DemandControlVentilation'],
      'CO2 sensor control' => ['<VentilationControlMethods><VentilationControlMethod>CO2 Sensors</VentilationControlMethod>' \
                               '</VentilationControlMethods>', 'MV/VentilationControlMethods'],
      'zone control' => ['<VentilationZoneControl>Average flow</VentilationZoneControl>', 'MV/VentilationZoneControl']
    }.each do |label, (extra, property)|
      ['Energy recovery ventilator', 'Heat recovery ventilator'].each do |type|
        it "names #{label} on a #{type} in the policy note instead of blocking" do
          results = match_from(with_recovery.call(recovery.call(type:, extra:)))
          expect(results.last).to have_attributes(status: :match, basis: :policy)
          expect(results.last.messages.join).to include("Not transferred: #{property}")
        end
      end
    end

    it 'reports the missing measure, not a control-property conflict, for recovery with DCV when approximations are off' do
      dcv = '<DemandControlVentilation>true</DemandControlVentilation>'
      results = match_from(with_recovery.call(recovery.call(extra: dcv)), allow_approximations: false)
      expect(results.last.status).to eq(:not_mappable)
      expect(results.last.messages.join).to include('no buildingsync-measures-gem measure')
    end

    it 'keeps a makeup-air source blocking on recovery, with its own reason' do
      makeup = '<MakeupAirSourceID IDref="O-9"/>'
      results = match_from(with_recovery.call(recovery.call(extra: makeup)))
      expect(results.last.status).to eq(:conflicting_input)
      expect(results.last.messages.join).to include('names another system as the air source')
      strict = match_from(with_recovery.call(recovery.call(extra: makeup)), allow_approximations: false)
      expect(strict.last.status).to eq(:not_mappable)
    end

    economizer_only = '<Delivery ID="E-1"><DeliveryType><ZoneEquipment><FanBased><AirSideEconomizer>' \
                      '<AirSideEconomizerType>Dry bulb temperature</AirSideEconomizerType></AirSideEconomizer></FanBased>' \
                      '</ZoneEquipment></DeliveryType><HeatingSourceID IDref="HS-1"/><CoolingSourceID IDref="CS-1"/></Delivery>'
    with_economizer = -> { system_xml.call(**rtu_hp).sub('</Deliveries>', "#{economizer_only}</Deliveries>") }

    it 'reads an economizer-only delivery as its central delivery controls, with a policy note' do
      results = match_from(with_economizer.call)
      expect(results.first).to have_attributes(status: :match, measure: 'hvac_packaged_rooftop_heat_pump')
      expect(results.last).to have_attributes(status: :missing_input, blocking: false, basis: :policy,
                                              configuration: 'Economizer-only delivery', record_ids: ['E-1', 'D-1'])
      expect(results.last.messages.join).to include("read as D-1's controls", 'an extra delivery mechanism is rejected')
    end

    it 'blocks an economizer-only delivery when approximations are off, saying how to fix the file' do
      results = match_from(with_economizer.call, allow_approximations: false)
      expect(results.last).to have_attributes(status: :missing_input, blocking: nil, record_ids: ['E-1', 'D-1'])
      expect(results.last.messages.join).to include('Delivery E-1', "Move them into D-1's CentralAirDistribution/FanBased")
    end

    it 'does not fold an economizer-only delivery whose sources match no central delivery' do
      body = with_economizer.call.sub('<CoolingSourceID IDref="CS-1"/></Delivery><', '</Delivery><')
      results = match_from(body)
      expect(results.find { |r| r.record_ids.first == 'E-1' }).to have_attributes(status: :missing_input, blocking: nil)
    end

    it 'folds an economizer-only delivery into a central delivery with the same single source, naming the missing side' do
      body = with_economizer.call.gsub('<HeatingSourceID IDref="HS-1"/>', '')
      results = match_from(body).select { |r| r.record_ids.first == 'E-1' }
      expect(results.map { |r| [r.status, r.blocking, r.basis, r.record_ids] }).to eq([[:missing_input, false, :policy, ['E-1', 'D-1']]])
      expect(results.first.messages.join).to include('and the same cooling source and no heating source, as central delivery D-1,')
    end

    {
      'Example_NYC_Energy_Efficiency_Report_Property.xml' => ['Delivery-44966620', 'Delivery-44966600'],
      'Example_San_Francisco_Audit_Report.xml' => ['Delivery-45005200', 'Delivery-45005180']
    }.each do |file_name, ids|
      it "gives the folded economizer delivery in #{file_name} one policy note" do
        path = File.expand_path("../../files/v2.7.0/#{file_name}", __dir__)
        doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
        systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
        notes = described_class.new.match(systems).select { |r| r.record_ids.first == ids.first }
        expect(notes.map { |r| [r.status, r.blocking, r.basis, r.record_ids] }).to eq([[:missing_input, false, :policy, ids]])
      end
    end

    it 'reports humidifiers as not mappable' do
      results = match_from(with_ventilation.call(other.call('<Humidifier/>', links: '')))
      expect(results.last).to have_attributes(status: :not_mappable,
                                              configuration: 'Humidification / dehumidification / air cleaning')
    end

    it 'reports a broken linked delivery as conflicting input' do
      links = '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-MISSING"/></LinkedDeliveryIDs>'
      results = match_from(with_ventilation.call(other.call(mechanical.call('Supply only'), links: links)))
      expect(results.last.status).to eq(:conflicting_input)
    end

    conditioning_link = '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-1"/></LinkedDeliveryIDs>'
    notes = ->(results) { results.reject(&:blocking?).map { |r| [r.status, r.basis] } }

    it 'still matches conditioning deliveries linked by VentilationType None, as a non-blocking note' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('None'), links: conditioning_link)))
      expect(results.map(&:status)).to eq([:match, :missing_input, :no_hvac])
      expect(results.first.measure).to eq('hvac_ptac')
      expect(results.last).to have_attributes(configuration: 'No separate ventilation equipment', blocking: false, basis: :doc)
      expect(results[1].blocking?).to be true
    end

    it 'still matches conditioning deliveries linked by an untyped ventilation record, as a non-blocking note' do
      untyped = '<MechanicalVentilation><DemandControlVentilation>false</DemandControlVentilation></MechanicalVentilation>'
      results = match_from(with_ventilation.call(other.call(untyped, links: conditioning_link)))
      expect(results.first).to have_attributes(status: :match, measure: 'hvac_ptac')
      expect(results.last).to have_attributes(status: :missing_input, blocking: false, basis: :doc)
      expect(results.last.messages.join).to include('Not transferred: MV/DemandControlVentilation')
    end

    it 'reads every MechanicalVentilation child on a None record as an annotation and keeps the conditioning match' do
      extra = '<MechanicalVentilation><VentilationRate>500</VentilationRate><VentilationType>None</VentilationType>' \
              '<Capacity>2</Capacity></MechanicalVentilation>'
      results = match_from(with_ventilation.call(other.call(extra, links: conditioning_link)))
      expect(results.first).to have_attributes(status: :match, measure: 'hvac_ptac')
      expect(notes.call(results)).to eq([[:no_hvac, :doc]])
      expect(results.last.messages.join).to include('MV/VentilationRate', 'MV/Capacity')
    end

    # Appends copies of the first OtherHVACSystem, each with the given ID and inner XML.
    add_others = lambda do |xml, *extra|
      extra.reduce(xml) { |acc, (id, body)| acc.sub('</OtherHVACSystems>', "<OtherHVACSystem ID=\"#{id}\">#{body}</OtherHVACSystem></OtherHVACSystems>") }
    end

    it 'gives several untyped or None ventilation records on one conditioned delivery one note each, without a shared-link conflict' do
      untyped = '<MechanicalVentilation><VentilationRate>500</VentilationRate></MechanicalVentilation>'
      xml = add_others.call(other.call(mechanical.call('None'), links: conditioning_link),
                            ['O-2', "<OtherHVACType>#{untyped}</OtherHVACType><Integration>Stand-alone</Integration>#{conditioning_link}"])
      results = match_from(with_ventilation.call(xml))
      expect(results.first).to have_attributes(status: :match, measure: 'hvac_ptac')
      expect(notes.call(results)).to eq([[:no_hvac, :doc], [:missing_input, :doc]])
    end

    it 'blocks VentilationType None on a ventilation delivery another record owns (None needs a conditioned delivery)' do
      xml = add_others.call(other.call(mechanical.call('Dedicated outdoor air system')),
                            ['O-2', "<OtherHVACType>#{mechanical.call('None')}</OtherHVACType><Integration>Stand-alone</Integration>" \
                                    '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-V"/></LinkedDeliveryIDs>'])
      results = match_from(with_ventilation.call(xml))
      expect(results.map { |r| [r.status, r.measure] }).to eq([[:match, 'hvac_ptac'], [:match, 'hvac_doas'], [:conflicting_input, nil]])
      expect(results.last.blocking?).to be true
      expect(results.last.messages.join).to include('only unconditioned ventilation deliveries (D-V)', 'needs at least one conditioned delivery')
    end

    it 'words an unlinked integrated note without naming linked deliveries' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Supply only'), links: '',
                                                                                            integration: 'Integrated with central air distribution')))
      expect(results.last).to have_attributes(status: :integrated, blocking: false, basis: :doc)
      expect(results.last.messages.join).to include('no separate ventilation equipment is modeled')
      expect(results.last.messages.join).not_to include('linked deliveries')
    end

    # A DOAS or ventilation-only unit plus an HRV/ERV record on the same delivery (an energy-recovery wheel).
    ['', 'Integrated with central air distribution', 'Stand-alone'].each do |integration|
      ['Dedicated outdoor air system', 'Supply only'].each do |unit|
        it "reports an ERV on a #{unit} unit (Integration '#{integration}') as recovery on ventilation equipment, " \
           'without a shared-link conflict' do
          erv = "<OtherHVACType>#{mechanical.call('Energy recovery ventilator')}</OtherHVACType>" \
                "#{integration.empty? ? '' : "<Integration>#{integration}</Integration>"}" \
                '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-V"/></LinkedDeliveryIDs>'
          xml = add_others.call(other.call(mechanical.call(unit)).sub('ID="O-1"', 'ID="O-D"'), ['O-1', erv])
          results = match_from(with_ventilation.call(xml))
          expect(results.map(&:status)).to eq([:match, :match, :not_mappable])
          expect(results.last.messages.join).to include('Recovery on ventilation equipment O-D')
          doc = REXML::Document.new("<BuildingSync><HVACSystems><HVACSystem ID=\"HVAC-1\">#{with_ventilation.call(xml)}" \
                                    '</HVACSystem></HVACSystems></BuildingSync>')
          plan = BOSS::BaselineHvacPlanner.new.plan(doc.root.elements.to_a.first, '90.1-2019')
          expect(plan.status).to eq(:fallback)
          expect(plan.messages.length).to eq(1)
          expect(plan.messages.first).to include('Recovery on ventilation equipment O-D')
        end
      end
    end

    it 'lets an own-path ERV linked through a folded economizer delivery own the host delivery' do
      economizer = '<Delivery ID="E-V"><DeliveryType><ZoneEquipment><FanBased><AirSideEconomizer>' \
                   '<AirSideEconomizerType>Dry bulb temperature</AirSideEconomizerType></AirSideEconomizer></FanBased>' \
                   '</ZoneEquipment></DeliveryType><HeatingSourceID IDref="HS-V"/><CoolingSourceID IDref="CS-V"/></Delivery>'
      erv = other.call(mechanical.call('Energy recovery ventilator'),
                       links: '<LinkedDeliveryIDs><LinkedDeliveryID IDref="E-V"/></LinkedDeliveryIDs>').sub('<Integration>Stand-alone</Integration>', '')
      results = match_from(with_ventilation.call(erv).sub('</Deliveries>', "#{economizer}</Deliveries>"))
      expect(results.map { |r| r.record_ids.first }).not_to include('D-V')
      expect(results.last).to have_attributes(status: :not_mappable, record_ids: ['O-1', 'D-V'])
      expect(results.last.messages.join).to include('ventilation-only air path')
    end

    [[], ['D-X']].each do |links|
      it "reports stand-alone recovery as not mappable before checking links #{links.inspect}" do
        results = match_from(with_recovery.call(recovery.call(integration: 'Stand-alone', links:)))
        expect(results.last.status).to eq(:not_mappable)
        expect(results.last.messages.join).to include('Stand-alone HRV/ERV')
      end
    end

    {
      'DOAS with DCV' => ['Dedicated outdoor air system', '<DemandControlVentilation>true</DemandControlVentilation>',
                          'Guard failed: MV/DemandControlVentilation'],
      'ventilation only with CO2 control' => ['Supply only', '<VentilationControlMethods><VentilationControlMethod>CO2 Sensors' \
                                                              '</VentilationControlMethod></VentilationControlMethods>',
                                              'MV/VentilationControlMethods must be absent']
    }.each do |label, (type, extra, message)|
      it "keeps the control-property guards blocking for a stand-alone #{label}" do
        mv = "<MechanicalVentilation><VentilationType>#{type}</VentilationType>#{extra}</MechanicalVentilation>"
        results = match_from(with_ventilation.call(other.call(mv)))
        expect(results.last.status).to eq(:conflicting_input)
        expect(results.last.messages).to include(message)
      end
    end

    it 'still matches conditioning deliveries linked by integrated outdoor air records, as non-blocking notes' do
      integrated = other.call(mechanical.call('Supply only'), links: conditioning_link,
                                                              integration: 'Integrated with central air distribution')
      second = integrated[%r{<OtherHVACSystem .*</OtherHVACSystem>}].sub('O-1', 'O-2')
      results = match_from(with_ventilation.call(integrated.sub('</OtherHVACSystems>', "#{second}</OtherHVACSystems>")))
      expect(results.map(&:status)).to eq([:match, :missing_input, :integrated, :integrated])
      expect(results.first.measure).to eq('hvac_ptac')
      expect(notes.call(results)).to eq([[:integrated, :doc], [:integrated, :doc]])
    end

    it 'treats an untyped integrated record as integrated outdoor air, not missing input' do
      untyped = '<MechanicalVentilation><DemandControlVentilation>true</DemandControlVentilation></MechanicalVentilation>'
      results = match_from(with_ventilation.call(other.call(untyped, links: conditioning_link,
                                                                     integration: 'Integrated with local air distribution')))
      expect(results.last).to have_attributes(status: :integrated, blocking: false, basis: :doc)
    end

    it 'blocks an integrated record whose link does not resolve' do
      broken = '<LinkedDeliveryIDs><LinkedDeliveryID IDref="Nope"/></LinkedDeliveryIDs>'
      record = other.call(mechanical.call('Supply only'), links: broken, integration: 'Integrated with central air distribution')
      results = match_from(with_ventilation.call(record))
      expect(results.last).to have_attributes(status: :conflicting_input, blocking: nil)
      expect(results.last.messages.join).to include("'Nope' does not resolve")
    end

    it 'blocks an integrated DOAS' do
      record = other.call(mechanical.call('Dedicated outdoor air system'), links: conditioning_link,
                                                                           integration: 'Integrated with central air distribution')
      results = match_from(with_ventilation.call(record))
      expect(results.last).to have_attributes(status: :conflicting_input, blocking: nil)
      expect(results.last.messages.join).to include('cannot be integrated with the linked deliveries')
    end

    it 'keeps an integrated ERV on the recovery rules instead of an integrated-outdoor-air note' do
      record = other.call(mechanical.call('Energy recovery ventilator'), links: conditioning_link,
                                                                         integration: 'Integrated with local air distribution')
      results = match_from(with_ventilation.call(record))
      expect(results.last).to have_attributes(status: :not_mappable, configuration: 'Exhaust air heat / energy recovery')
      expect(results.last.blocking?).to be true
    end

    it 'lets VentilationType None own explicitly unconditioned deliveries and blocks with a real message' do
      body = with_ventilation.call(other.call(mechanical.call('None'))).sub("<DeliveryType>#{single_zone_cav}</DeliveryType>", '')
      results = match_from(body)
      expect(results.map(&:status)).to eq([:match, :no_hvac])
      expect(results.last).to have_attributes(configuration: 'Explicitly no HVAC', blocking: nil)
      expect(results.last.messages.join).to include('D-V', 'would condition them')
    end

    it 'blocks an untyped record on explicitly unconditioned deliveries' do
      untyped = '<MechanicalVentilation><DemandControlVentilation>false</DemandControlVentilation></MechanicalVentilation>'
      body = with_ventilation.call(other.call(untyped)).sub("<DeliveryType>#{single_zone_cav}</DeliveryType>", '')
      results = match_from(body)
      expect(results.last).to have_attributes(status: :missing_input, blocking: nil)
      expect(results.last.messages.join).to include('marks them as having no HVAC')
    end

    it 'blocks a None record linking both explicitly unconditioned and conditioned deliveries' do
      both = '<LinkedDeliveryIDs><LinkedDeliveryID IDref="D-1"/><LinkedDeliveryID IDref="D-V"/></LinkedDeliveryIDs>'
      body = with_ventilation.call(other.call(mechanical.call('None'), links: both)).sub("<DeliveryType>#{single_zone_cav}</DeliveryType>", '')
      results = match_from(body)
      expect(results.first).to have_attributes(status: :match, measure: 'hvac_ptac')
      expect(results.last).to have_attributes(status: :missing_input, blocking: nil)
      expect(results.last.messages.join).to include('both explicitly unconditioned')
    end

    it 'reads VentilationType Unknown as untyped by policy, and blocks it when approximations are off' do
      body = with_ventilation.call(other.call(mechanical.call('Unknown'), links: conditioning_link))
      expect(match_from(body).last).to have_attributes(status: :missing_input, blocking: false, basis: :policy)
      strict = match_from(body, allow_approximations: false)
      expect(strict.first).to have_attributes(status: :match, measure: 'hvac_ptac')
      expect(strict.last).to have_attributes(status: :missing_input, blocking: nil, basis: nil)
    end

    it 'keeps VentilationType Other blocking' do
      results = match_from(with_ventilation.call(other.call(mechanical.call('Other'), links: conditioning_link)))
      expect(results.last).to have_attributes(status: :missing_input, blocking: nil)
    end

    it 'keeps spot exhaust and humidifiers blocking' do
      spot = match_from(with_ventilation.call(other.call('<SpotExhaust/>')))
      humidifier = match_from(with_ventilation.call(other.call('<Humidifier/>', links: '')))
      expect([spot.last, humidifier.last].map { |r| [r.status, r.blocking?] }).to eq([[:not_mappable, true], [:not_mappable, true]])
    end

    it 'marks ComStock recovery as a policy match, and not mappable when approximations are off' do
      body = with_recovery.call(recovery.call)
      expect(match_from(body).last).to have_attributes(status: :match, basis: :policy)
      expect(match_from(body).last.messages.join).to include('which buildingsync-measures-gem does not provide')
      strict = match_from(body, allow_approximations: false)
      expect(strict.map(&:status)).to eq([:match, :not_mappable])
      expect(strict.last.blocking?).to be true
    end
  end

  describe 'result invariants' do
    matcher = described_class.new
    build = lambda do |status, **options|
      matcher.send(:_result, status, 'HVAC-1', ['X-1'], [], nil, options.delete(:messages) || ['why'], **options)
    end

    it 'rejects a match without a measure, or a non-blocking match' do
      expect { build.call(:match) }.to raise_error(ArgumentError, /must name a measure/)
      expect { build.call(:match, measure: 'hvac_ptac', blocking: false, basis: :doc) }.to raise_error(ArgumentError, /non-blocking/)
    end

    it 'rejects a non-blocking result without a basis, or a basis without a message' do
      expect { build.call(:integrated, blocking: false) }.to raise_error(ArgumentError, /needs a basis/)
      expect { build.call(:integrated, blocking: false, basis: :doc, messages: []) }.to raise_error(ArgumentError, /needs a message/)
    end

    it 'rejects an approximation that is not a match, and unknown values' do
      expect { build.call(:not_mappable, blocking: false, basis: :approximation) }.to raise_error(ArgumentError, /Only a match/)
      expect { build.call(:maybe) }.to raise_error(ArgumentError, /Unknown status/)
      expect { build.call(:integrated, blocking: false, basis: :guess) }.to raise_error(ArgumentError, /Unknown basis/)
      expect { build.call(:integrated, blocking: true) }.to raise_error(ArgumentError, /nil or false/)
    end

    it 'gives every exact match row the checks the matcher calls' do
      rows = described_class::DELIVERY_RULES.select { |rule| rule[:status] == :match }
      expect(rows.reject { |rule| rule.key?(:absent) && rule.key?(:guards) }).to be_empty
    end

    it 'lets only a match carry an air loop, with a known layout and its deliveries' do
      air_loop = { layout: :shared, delivery_ids: ['D-1'] }
      expect(build.call(:match, measure: 'hvac_vav_hw_reheat', air_loop:).air_loop).to eq(air_loop)
      expect { build.call(:mapping_gap, measure: 'hvac_vav_electric_reheat', air_loop:) }
        .to raise_error(ArgumentError, 'Only a match can carry an air loop')
      expect { build.call(:match, measure: 'hvac_ptac', air_loop: { layout: :ducted, delivery_ids: ['D-1'] }) }
        .to raise_error(ArgumentError, /needs a layout/)
      expect { build.call(:match, measure: 'hvac_ptac', air_loop: { layout: :shared, delivery_ids: [] }) }
        .to raise_error(ArgumentError, /needs a layout/)
      expect { build.call(:match, measure: 'hvac_ptac', air_loop: { layout: :shared, delivery_ids: 'D-1' }) }
        .to raise_error(ArgumentError, /needs a layout/)
      expect { build.call(:match, measure: 'hvac_ptac', air_loop: [:shared, ['D-1']]) }
        .to raise_error(ArgumentError, /needs a layout/)
    end

    # Recovery hosts and the kitchen/dining sentence read these roles; mapping-gap rows stay unset
    # until a PR promotes them (electric reheat and Chilled Beam would build air loops).
    it 'sets the air loop role on the per-zone and shared air-loop match rows only' do
      roles = described_class::DELIVERY_RULES.select { |rule| rule.key?(:air_loop) }.to_h { |rule| [rule[:measure], rule[:air_loop]] }
      expect(roles).to eq('hvac_packaged_rooftop_ac' => :per_zone, 'hvac_packaged_rooftop_heat_pump' => :per_zone,
                          'hvac_warm_air_furnace' => :per_zone, 'hvac_packaged_rooftop_vav_hw_reheat' => :shared,
                          'hvac_vav_hw_reheat' => :shared)
      halves = described_class::TERMINAL_COOLING_HALVES.select { |_, half| half.key?(:air_loop) }.transform_values { |half| half[:air_loop] }
      expect(halves).to eq('central_gas_furnace' => :shared)
    end

    it 'gives every pairing half its checks, and supersedes only reject rows' do
      halves = described_class::TERMINAL_COOLING_HALVES
      # Heating halves in the order a heating-only delivery is tried, then the cooling half.
      expect(halves.keys).to eq ['central_gas_furnace', 'electric_baseboard', 'hot_water_baseboard', :cooling]
      expect(halves.values.reject { |half| [:required, :supersedes, :absent, :guards].all? { |key| half.key?(key) } }).to be_empty
      expect(halves.values.flat_map { |half| half[:supersedes].keys } - described_class::NOT_MAPPABLE_DELIVERY.map(&:first)).to be_empty
    end
  end

  describe 'unreferenced sources and plants' do
    ptac = exact_cases['Packaged Terminal Air Conditioner'][1]
    unused = ->(results) { results.select { |result| result.basis == :unused } }

    it 'lists the plants no delivery reaches in one non-blocking unused note, in both approximation modes' do
      [true, false].each do |allow|
        results = match_from(system_xml.call(**ptac), keep_unused: true, allow_approximations: allow)
        expect(results.map(&:status)).to eq([:match, :missing_input])
        expect(results.last).to have_attributes(configuration: 'Unreferenced records', hvac_system_id: 'HVAC-1',
                                                record_ids: ['HP-1', 'CP-1', 'CN-TOWER'], blocking: false, basis: :unused)
        expect(results.last.messages).to eq(['Not modeled: HP-1, CP-1, CN-TOWER are not referenced by any Delivery in HVAC-1.'])
      end
    end

    it 'follows source, cooling plant and chiller condenser references' do
      results = match_from(system_xml.call(**exact_cases['VAV with Hot Water Reheat'][1]), keep_unused: true)
      expect(results.first.status).to eq(:match)
      expect(unused.call(results).map(&:messages)).to eq([['Not modeled: CN-AIR is not referenced by any Delivery in HVAC-1.']])
    end

    it 'follows a reheat plant reference' do
      args = exact_cases['Packaged Rooftop VAV with Hot Water Reheat'][1].merge(heating: gas_furnace)
      expect(unused.call(match_from(system_xml.call(**args), keep_unused: true)).map(&:record_ids)).to eq([['CP-1', 'CN-TOWER']])
    end

    it 'lists an extra HeatingSource, but not a NoHeating or NoCooling placeholder' do
      body = system_xml.call(**ptac, plants: air_condenser)
                       .sub('</HeatingSources>', "<HeatingSource ID=\"HS-2\">#{gas_furnace}</HeatingSource>" \
                                                 "<HeatingSource ID=\"HS-NH\">#{no_heating}</HeatingSource></HeatingSources>")
                       .sub('</CoolingSources>', "<CoolingSource ID=\"CS-NC\">#{no_cooling}</CoolingSource></CoolingSources>")
      expect(unused.call(match_from(body, keep_unused: true)).map(&:messages))
        .to eq([['Not modeled: HS-2 is not referenced by any Delivery in HVAC-1.']])
    end

    it 'names the sibling HVACSystem that references an unused plant' do
      body = system_xml.call(**ptac)
      sibling = "<HVACSystem ID=\"HVAC-2\"><HeatingAndCoolingSystems><HeatingSources><HeatingSource ID=\"HS-2\">#{hot_water}" \
                '</HeatingSource></HeatingSources></HeatingAndCoolingSystems></HVACSystem>'
      xml = "<BuildingSync><HVACSystems><HVACSystem ID=\"HVAC-1\">#{body}</HVACSystem>#{sibling}</HVACSystems></BuildingSync>"
      results = described_class.new.match(REXML::Document.new(xml).root.elements.to_a.first)
      expect(unused.call(results).map(&:messages))
        .to eq([['Not modeled: HP-1, CP-1, CN-TOWER are not referenced by any Delivery in HVAC-1 (referenced from HVAC-2, ' \
           'but not reached by a retained delivery).']])
    end

    it 'lists the sources of an HVACSystem that has OtherHVACSystems but no Deliveries' do
      body = "<HeatingAndCoolingSystems><HeatingSources><HeatingSource ID=\"HS-F\">#{gas_furnace}</HeatingSource></HeatingSources>" \
             '</HeatingAndCoolingSystems><OtherHVACSystems><OtherHVACSystem ID="O-1"><OtherHVACType><MechanicalVentilation>' \
             '<VentilationType>Dedicated outdoor air system</VentilationType></MechanicalVentilation></OtherHVACType>' \
             '<Integration>Stand-alone</Integration></OtherHVACSystem></OtherHVACSystems>'
      results = match_from(body, keep_unused: true)
      expect(results.map { |r| [r.status, r.record_ids, r.messages] })
        .to eq([[:missing_input, ['O-1'], ['Missing LinkedDeliveryIDs.']],
                [:missing_input, ['HS-F'], ['Not modeled: HS-F is not referenced by any Delivery in HVAC-1.']]])
      expect(results.last).to have_attributes(blocking: false, basis: :unused)
    end

    it 'gives no note when every record is referenced' do
      expect(unused.call(match_from(system_xml.call(**ptac, plants: air_condenser), keep_unused: true))).to eq([])
    end
  end
end
