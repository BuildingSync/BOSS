# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/baseline_hvac_planner'
require 'BOSS/boss_logger'
require 'BOSS/buildingsync_reader/buildingsync_reader'
require 'BOSS/constants'
require 'json'
require 'openstudio-standards'

# Fixtures and premises edits for the planner's modeled-building examples, which plan BuildingSync
# files whose other Buildings do not change which building BOSS models.
module ModeledBuildingPlanBuilder
  NAMESPACE = 'http://buildingsync.net/schemas/bedes-auc/2019'
  MODELED = 'Building-Small-Office-Prototype'
  B2_FULL = "<Building ID='Building-2'><OccupancyClassification>Office</OccupancyClassification>" \
            "<Sections><Section ID='Section-B2'><SectionType>Space function</SectionType></Section></Sections></Building>"
  SITE2 = "<Site ID='Site-2'><Buildings>#{B2_FULL}</Buildings></Site>".freeze

  def load_fixture(name = 'l200_ptac.xml')
    path = File.expand_path("../../files/v2.7.0/l200_hvac/#{name}", __dir__)
    REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
  end

  # XPath by local name: each capitalized path step becomes *[local-name()='Step'].
  def find(node, path) = REXML::XPath.first(node, path.gsub(/\b([A-Z][A-Za-z]+)\b(?![('])/) { "*[local-name()='#{Regexp.last_match(1)}']" })

  def find_all(node, path) = REXML::XPath.match(node, path.gsub(/\b([A-Z][A-Za-z]+)\b(?![('])/) { "*[local-name()='#{Regexp.last_match(1)}']" })

  def element(xml) = REXML::Document.new("<r xmlns='#{NAMESPACE}'>#{xml}</r>", ignore_whitespace_nodes: :all).root.elements.to_a.first

  # Adds a Building to the first Site, after its Buildings or (first: true) before them.
  def add_building(doc, xml, first: false)
    buildings = find(doc, '//Site/Buildings')
    first ? buildings.unshift(element(xml)) : buildings.add_element(element(xml))
  end

  def add_site(doc, xml) = find(doc, '//Facility/Sites').add_element(element(xml))

  def set_premises(node, inner)
    node.elements.delete(find(node, 'LinkedPremises')) while find(node, 'LinkedPremises')
    node.add_element(element("<LinkedPremises>#{inner}</LinkedPremises>"))
  end

  def building_link(id) = "<Building><LinkedBuildingID IDref='#{id}'/></Building>"

  def section_links(*ids) = "<Section>#{ids.map { |id| "<LinkedSectionID IDref='#{id}'/>" }.join}</Section>"

  def site_link(id) = "<Site><LinkedSiteID IDref='#{id}'/></Site>"

  def facility_link(id) = "<Facility><LinkedFacilityID IDref='#{id}'/></Facility>"

  # Adds a copy of the fixture's PTAC HVACSystem-1 with fresh IDs (HVACSystem-2), linked to premises.
  def add_twin(doc, premises)
    xml = find(doc, '//HVACSystem').to_s.gsub(/\b(HVACSystem|HeatingSource|CoolingSource|Delivery)-1\b/, '\\1-2')
    twin = find(doc, '//HVACSystems').add_element(element(xml))
    set_premises(twin, premises)
  end

  # Plans as boss.rb does (plan_baseline_hvac).
  def plan_as_boss(doc)
    reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    BOSS::BaselineHvacPlanner.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template, building: reader.building_xml)
  end
end

RSpec.describe BOSS::BaselineHvacPlanner do
  building = [{ type: 'Building', id: 'B-1' }]
  # A matcher Result double; any Result member may be overridden (air_loop included).
  defaults = { status: :match, measure: 'hvac_ptac', configuration: 'PTAC', group_key: [:delivery, 'D-1'], premises: building,
               messages: [], record_ids: [] }
  result = ->(**members) { BOSS::HvacConfigurationMatcher::Result.new(hvac_system_id: 'HVAC-1', **defaults, **members) }
  # Facility F-1 / Site Site-1 / Building B-1, so B-1 is the modeled building.
  hvac_systems = REXML::XPath.first(
    REXML::Document.new('<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"><Buildings><Building ID="B-1"/>' \
                        '</Buildings></Site></Sites><Systems><HVACSystems/></Systems></Facility></Facilities></BuildingSync>'),
    "//*[local-name()='HVACSystems']"
  )

  def plan_for(results, systems, template = '90.1-2019', operation: 'create', **options)
    matcher = instance_double(BOSS::HvacConfigurationMatcher, match: results)
    described_class.new(matcher:).plan(systems, template, operation:, **options)
  end

  describe 'physical identity before merging' do
    include ModeledBuildingPlanBuilder

    # Two disjoint, jointly whole-building scopes. Give the second system its own sources
    # and deliveries; either share the first system's plants or clone them with new IDs.
    def split_systems(name, share: true)
      doc = load_fixture("l200_#{name}.xml")
      find(doc, '//Sections').add_element(element('<Section ID="Section-next"><SectionType>Space function</SectionType></Section>'))
      xml = find(doc, '//HVACSystem').to_s.gsub(/\b(HVACSystem|HeatingSource|CoolingSource|Delivery)-([\w-]+)/, '\1-next-\2')
      xml = xml.gsub(/\b(HeatingPlant|CoolingPlant|CondenserPlant)-([\w-]+)/, '\1-next-\2') unless share
      twin = find(doc, '//HVACSystems').add_element(element(xml))
      twin.delete_element(find(twin, 'Plants')) if share
      set_premises(twin, section_links('Section-next'))
      doc
    end

    %w[ptac_hot_water_coil hot_water_baseboard_ptac four_pipe_fan_coil].each do |name|
      it "merges #{name} only with the same water plants" do
        compatible = plan_as_boss(split_systems(name))
        expect(compatible.status).to eq(:topology), compatible.messages.join("\n")
        expect(compatible.steps.size).to eq(2)

        separate = plan_as_boss(split_systems(name, share: false))
        expect(separate.status).to eq(:fallback)
        expect(separate.steps).to be_empty
        expect(separate.messages.join).to include('HVACSystem-1', 'HVACSystem-next-1', 'HeatingPlant-1', 'HeatingPlant-next-1')
        next unless name == 'four_pipe_fan_coil'

        expect(separate.messages.join).to include('CoolingPlant-next-1', 'CondenserPlant-next-Tower')
      end
    end

    %w[packaged_vav_hw_reheat vav_hw_reheat].each do |name|
      it "does not collapse two #{name} air systems sharing a plant" do
        plan = plan_as_boss(split_systems(name))
        expect(plan.status).to eq(:fallback)
        expect(plan.messages.join).to include('distinct air systems', 'CoolingSource-1', 'CoolingSource-next-1')
        expect(plan.messages.join).not_to include('distinct heating plants')
      end
    end

    it 'does not split per-zone equipment on different air-cooled DX condensers' do
      terminals = %w[1 2].map do |id|
        result.call(hvac_system_id: "H-#{id}", group_key: [:delivery, "D-#{id}"], plant_ids: { dx_condenser: "CN-#{id}" })
      end
      expect(plan_for(terminals, hvac_systems).status).to eq(:topology)
    end

    it 'distinguishes a shared air handler from split chillers, towers or cooling sources within one system' do
      plants = { heating_plant: 'HP', cooling_plant: 'CP', condenser_plant: 'Tower' }
      vav = result.call(measure: 'hvac_vav_hw_reheat', plant_ids: plants, group_key: [:cooling_source, 'CS'],
                        air_loop: { layout: :shared, delivery_ids: ['D-1'] })
      second = vav.dup
      second.air_loop = { layout: :shared, delivery_ids: ['D-2'] }
      expect(plan_for([vav, second], hvac_systems).status).to eq(:topology)
      [:cooling_plant, :condenser_plant].each do |kind|
        second.plant_ids = plants.merge(kind => 'Other')
        expect(plan_for([vav, second], hvac_systems).messages.join).to include(plants[kind], 'Other')
      end
      second.plant_ids = plants
      second.group_key = [:cooling_source, 'CS-2']
      expect(plan_for([vav, second], hvac_systems).messages.join).to include('distinct air systems', 'CS-2')
    end

    it 'does not borrow a plant when inclusion or exclusion removes its owner' do
      systems = find(split_systems('ptac_hot_water_coil'), '//HVACSystems')
      [{ include_system_ids: ['HVACSystem-next-1'] }, { exclude_system_ids: ['HVACSystem-1'] }].each do |options|
        plan = described_class.new.plan(systems, '90.1-2019', **options)
        expect(plan.status).to eq(:fallback)
        expect(plan.messages.join).to include('HeatingPlant-1', 'excluded')
      end
    end
  end

  describe 'building:' do
    def stub_matcher(results)
      instance_double(BOSS::HvacConfigurationMatcher).tap { |matcher| allow(matcher).to receive(:match).and_return(results) }
    end

    it 'passes the modeled building to the matcher by default' do
      matcher = stub_matcher([result.call])
      plan = described_class.new(matcher:).plan(hvac_systems, '90.1-2019')

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(matcher).to have_received(:match).with(hvac_systems, building: have_attributes(id: 'B-1'), system_ids: nil)
    end

    it 'passes an explicit ModeledBuilding through' do
      matcher = stub_matcher([result.call])
      building_element = REXML::XPath.first(hvac_systems.document, "//*[local-name()='Building']")
      modeled = BOSS::PremisesScope::ModeledBuilding.from(building_element)
      described_class.new(matcher:).plan(hvac_systems, '90.1-2019', building: modeled)

      expect(matcher).to have_received(:match).with(hvac_systems, building: equal(modeled), system_ids: nil)
    end

    it 'converts a Building element, as boss.rb passes BuildingSyncReader#building_xml' do
      matcher = stub_matcher([result.call])
      building_element = REXML::XPath.first(hvac_systems.document, "//*[local-name()='Building']")
      described_class.new(matcher:).plan(hvac_systems, '90.1-2019', building: building_element)

      expect(matcher).to have_received(:match)
        .with(hvac_systems, building: an_instance_of(BOSS::PremisesScope::ModeledBuilding).and(have_attributes(id: 'B-1')), system_ids: nil)
    end

    it 'rejects anything else' do
      expect { described_class.new(matcher: stub_matcher([result.call])).plan(hvac_systems, '90.1-2019', building: 'B-1') }
        .to raise_error(ArgumentError, /building: expects a PremisesScope::ModeledBuilding, a Building REXML::Element or nil, got String/)
    end
  end

  it 'plans whole-building create steps, ventilation last, then sizing' do
    doas = result.call(measure: 'hvac_doas', configuration: 'DOAS', group_key: [:other, 'O-1'])
    plan = plan_for([doas, result.call, result.call(group_key: [:delivery, 'D-1'])], hvac_systems, '90.1-2016')

    expect(plan.status).to eq(:topology)
    expect(plan.steps.map { |step| step[:measure_dir_name] }).to eq(
      ['apply_hvac_topology_to_zone_scope', 'apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency']
    )
    expect(plan.steps.map { |step| step[:arguments][:topology_measure] }.compact).to eq(['hvac_ptac', 'hvac_doas'])
    expect(plan.steps.map { |step| step[:arguments][:operation] }.compact).to eq(['create', 'create'])
    expect(plan.steps.map { |step| step[:arguments][:standards_template] }.uniq).to eq(['90.1-2016'])
  end

  {
    'no HVACSystems' => [[], nil, '90.1-2019', /No HVACSystems/],
    'an unsupported template' => [[], :systems, 'DEER 2017', /Template 'DEER 2017'/],
    'family-only data' => [[{ status: :missing_input, messages: ['Only family-level data'] }], :systems, '90.1-2019',
                           /missing_input.*family-level/],
    'two conditioning configurations' => [[{}, { measure: 'hvac_pthp', group_key: [:delivery, 'D-2'] }], :systems, '90.1-2019',
                                          /one conditioning configuration, found 2/],
    'ventilation on air-loop HVAC' => [[{ measure: 'hvac_warm_air_furnace', configuration: 'Furnace',
                                          air_loop: { layout: :per_zone, delivery_ids: ['D-1'] } },
                                        { measure: 'hvac_doas', configuration: 'DOAS', group_key: [:other, 'O-1'] }],
                                       :systems, '90.1-2019', /DOAS cannot be added.*Furnace/],
    'zone-linked premises' => [[{ premises: [{ type: 'ThermalZone', id: 'TZ-1' }] }], :systems, '90.1-2019',
                               /only whole-building premises/]
  }.each do |label, (specs, systems, template, message)|
    it "falls back for #{label}" do
      plan = plan_for(specs.map { |spec| result.call(**spec) }, systems && hvac_systems, template)

      expect(plan.status).to eq(:fallback)
      expect(plan.steps).to be_empty
      expect(plan.messages.join("\n")).to match(message)
    end
  end

  describe 'ventilation beside heating with terminal cooling' do
    terminal = 'hvac_heating_with_terminal_cooling'
    ventilation = { 'hvac_doas' => 'Dedicated Outdoor Air System', 'hvac_ventilation_only' => 'Ventilation Only' }
    # The pair (or the hot-water PTAC coil row) for a heating_source; only the furnace builds an air loop.
    pair = lambda do |source|
      air_loop = source == 'central_gas_furnace' ? { layout: :shared, delivery_ids: ['D-H'] } : nil
      result.call(measure: terminal, configuration: "#{source} pair", group_key: [:delivery_pair, 'D-H', 'D-C'],
                  record_ids: ['D-H', 'D-C'], measure_arguments: { 'heating_source' => source }, air_loop:)
    end
    vent = ->(measure) { result.call(measure:, configuration: ventilation[measure], group_key: [:other, 'O-1']) }

    ['electric_baseboard', 'hot_water_baseboard', 'hot_water_ptac_coil'].product(ventilation.keys).each do |source, measure|
      it "plans #{source} with #{measure}: the pair, then ventilation, then sizing" do
        plan = plan_for([vent.call(measure), pair.call(source)], hvac_systems)

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.steps.map { |step| step[:arguments].values_at(:topology_measure, :operation).compact }).to eq(
          [[terminal, 'create'], [measure, 'create'], []]
        )
        expect(plan.steps.last[:measure_dir_name]).to eq('apply_standard_hvac_sizing_and_efficiency')
        expect(plan.steps.first[:arguments][:topology_arguments_json]).to eq(JSON.generate('heating_source' => source))
      end
    end

    ventilation.each do |measure, name|
      it "falls back for the central furnace pair with #{measure}, saying why" do
        plan = plan_for([pair.call('central_gas_furnace'), vent.call(measure)], hvac_systems)

        expect(plan.status).to eq(:fallback)
        expect(plan.messages).to eq(["#{name} cannot be added to central_gas_furnace pair: the furnace air loop already serves " \
                                     'every zone in scope and supplies their outdoor air, and a separate ventilation loop ' \
                                     'cannot share zones with an air loop.'])
      end
    end

    ['central_gas_furnace', 'electric_baseboard', 'hot_water_baseboard', 'hot_water_ptac_coil'].each do |source|
      it "falls back as not_mappable for #{source} with operation replace" do
        plan = plan_for([pair.call(source)], hvac_systems, operation: 'replace')

        expect(plan.status).to eq(:fallback)
        expect(plan.messages.join("\n")).to match(/\(not_mappable\): #{terminal} can only create .*operation 'replace' is not supported\./)
      end
    end

    # The gate is Result#air_loop. Before it, ventilation was allowed only beside hvac_ptac, hvac_pthp,
    # hvac_four_pipe_fan_coil and hvac_vrf. Every matcher match row and pair half keeps that answer,
    # apart from the heating_with_terminal_cooling sources that build no air loop.
    it 'allows ventilation beside every match without an air loop: the old zone-equipment list plus the terminal-cooling sources' do
      before = ['hvac_ptac', 'hvac_pthp', 'hvac_four_pipe_fan_coil', 'hvac_vrf']
      rows = BOSS::HvacConfigurationMatcher::DELIVERY_RULES.select { |rule| rule[:status] == :match }
      halves = BOSS::HvacConfigurationMatcher::TERMINAL_COOLING_HALVES.except(:cooling)
      candidates = rows.map { |rule| [rule[:configuration], rule[:measure], rule[:air_loop]] } +
                   halves.map { |name, half| [name, terminal, half[:air_loop]] }
      allowed = candidates.to_h do |configuration, measure, layout|
        host = result.call(measure:, configuration:, air_loop: layout && { layout:, delivery_ids: ['D-1'] })
        [configuration, plan_for([host, vent.call('hvac_doas')], hvac_systems).topology?]
      end

      expect(allowed).to eq(rows.to_h { |rule| [rule[:configuration], before.include?(rule[:measure])] }
                              .merge('PTAC with hot water coil' => true, 'central_gas_furnace' => false,
                                     'electric_baseboard' => true, 'hot_water_baseboard' => true))
      expect(allowed.count { |_, ok| !ok }).to eq(6)
    end
  end

  ptac_xml = '<HVACSystems><HVACSystem ID="HVAC-1"><HeatingAndCoolingSystems>' \
             '<HeatingSources><HeatingSource ID="HS-1"><HeatingSourceType><ElectricResistance/></HeatingSourceType></HeatingSource></HeatingSources>' \
             '<CoolingSources><CoolingSource ID="CS-1"><CoolingSourceType><DX><DXSystemType>Packaged terminal air conditioner (PTAC)</DXSystemType>' \
             '<CondenserPlantIDs><CondenserPlantID IDref="CN-AIR"/></CondenserPlantIDs></DX></CoolingSourceType></CoolingSource></CoolingSources>' \
             '<Deliveries><Delivery ID="D-1"><LinkedPremises><Building><LinkedBuildingID IDref="B-1"/></Building></LinkedPremises>' \
             '<DeliveryType><ZoneEquipment/></DeliveryType><HeatingSourceID IDref="HS-1"/><CoolingSourceID IDref="CS-1"/></Delivery></Deliveries>' \
             '</HeatingAndCoolingSystems><Plants><CondenserPlants><CondenserPlant ID="CN-AIR"><AirCooled/></CondenserPlant></CondenserPlants>' \
             '</Plants></HVACSystem></HVACSystems>'

  it 'plans a building-linked PTAC from BuildingSync XML' do
    doc = REXML::Document.new('<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"><Buildings><Building ID="B-1"/>' \
                              "</Buildings></Site></Sites><Systems>#{ptac_xml}</Systems></Facility></Facilities></BuildingSync>")
    plan = described_class.new.plan(REXML::XPath.first(doc, "//*[local-name()='HVACSystems']"), '90.1-2019')

    expect(plan.status).to eq(:topology), plan.messages.join("\n")
    expect(plan.steps.first[:arguments][:topology_measure]).to eq('hvac_ptac')
  end

  it 'falls back for a building-linked PTAC in an HVACSystems fragment, which has no Building BOSS can model' do
    systems = REXML::Document.new(ptac_xml).root
    plan = described_class.new.plan(systems, '90.1-2019')

    expect(plan.status).to eq(:fallback)
    expect(plan.messages).to eq(['Packaged Terminal Air Conditioner (HVACSystem HVAC-1) links Building B-1, but the file has no ' \
                                 'Building that BOSS can model (the first Building in the first Site of the first Facility must exist ' \
                                 'and have an ID).'])
  end

  describe 'premises that name another building' do
    b2 = [{ type: 'Building', id: 'B-2' }]
    missing = ' links Building B-2, but the file has no Building with that ID; BOSS models only Building B-1 ' \
              '(the first Building in the first Site of the first Facility).'

    it 'names each HVACSystem once' do
      same = plan_for([result.call(premises: b2), result.call(premises: b2, group_key: [:delivery, 'D-2'])], hvac_systems)
      two = plan_for([result.call(premises: b2), result.call(premises: b2, hvac_system_id: 'HVAC-2', group_key: [:delivery, 'D-2'])],
                     hvac_systems)

      expect(same.status).to eq(:fallback)
      expect(same.messages).to eq(["PTAC (HVACSystem HVAC-1)#{missing}"])
      expect(two.messages).to eq(["PTAC (HVACSystem HVAC-1)#{missing}", "PTAC (HVACSystem HVAC-2)#{missing}"])
    end
  end

  sectioned = REXML::Document.new(
    '<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"><Buildings><Building ID="B-1"><Sections>' \
    '<Section ID="S-1"><SectionType>Space function</SectionType></Section>' \
    '<Section ID="S-2"><SectionType>Space function</SectionType></Section>' \
    '</Sections></Building></Buildings></Site></Sites><Systems><HVACSystems/></Systems></Facility></Facilities></BuildingSync>'
  )
  sectioned_systems = REXML::XPath.first(sectioned, "//*[local-name()='HVACSystems']")
  section = ->(id) { [{ type: 'Section', id: }] }

  it 'merges same-configuration deliveries whose Section links cover the building' do
    results = [result.call(premises: section.call('S-1')),
               result.call(premises: section.call('S-2'), group_key: [:delivery, 'D-2'])]
    plan = plan_for(results, sectioned_systems)

    expect(plan.status).to eq(:topology), plan.messages.join("\n")
    expect(plan.steps.map { |step| step[:arguments][:topology_measure] }.compact).to eq(['hvac_ptac'])
    expect(plan.steps.first[:arguments][:zone_scope]).to eq('all_model_zones')
  end

  it 'reads covering Section links as whole-building only for a modeled building' do
    results = [result.call(premises: section.call('S-1')),
               result.call(premises: section.call('S-2'), group_key: [:delivery, 'D-2'])]
    plan = plan_for(results, sectioned_systems, building: nil)

    expect(plan.status).to eq(:fallback)
    expect(plan.messages.join("\n")).to match(/Section S-1, Section S-2.*only whole-building premises/)
    expect(plan_for(results, sectioned_systems).status).to eq(:topology)
  end

  it 'falls back when Section links leave part of the building unserved' do
    plan = plan_for([result.call(premises: section.call('S-1'))], sectioned_systems)

    expect(plan.status).to eq(:fallback)
    expect(plan.messages.join("\n")).to match(/Section S-1.*only whole-building premises/)
  end

  it 'falls back for a furnace + PTAC pair whose furnace has a VAV-no-reheat terminal, naming the row and delivery' do
    path = File.expand_path('../../files/v2.7.0/l200_hvac/Example_NYC_Energy_Efficiency_Report_Property_2_l200.xml', __dir__)
    doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
    air = REXML::XPath.first(doc, "//*[@ID='Delivery-44989380']//*[local-name()='CentralAirDistribution']")
    air.add_element('auc:TerminalUnit').text = 'VAV terminal box not fan powered no reheat'
    plan = described_class.new.plan(REXML::XPath.first(doc, "//*[local-name()='HVACSystems']"), '90.1-2019')

    expect(plan.status).to eq(:fallback)
    expect(plan.messages.join("\n")).to include('VAV without terminal reheat (not_mappable)', 'heating delivery Delivery-44989380')
  end

  it 'keeps different measure arguments as separate configurations' do
    results = [['D-1', 'NaturalGas'], ['D-2', 'Electricity']].map do |id, fuel|
      result.call(measure: 'hvac_packaged_rooftop_heat_pump', group_key: [:delivery, id])
            .tap { |r| r.measure_arguments = { 'supplemental_heating_fuel' => fuel } }
    end
    plan = plan_for(results, hvac_systems)

    expect(plan.messages.join("\n")).to match(/one conditioning configuration, found 2/)
  end

  {
    'example-smalloffice-level2.xml' => 'DOE Ref 1980-2004',
    'example-smalloffice-level2-built-2012.xml' => '90.1-2010'
  }.each do |file_name, template|
    it "plans topology HVAC for #{file_name} with #{template}" do
      path = File.expand_path("../../files/v2.7.0/#{file_name}", __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      step = plan.steps.first[:arguments]
      expect(step).to include(topology_measure: 'hvac_packaged_rooftop_heat_pump', zone_scope: 'all_model_zones',
                              standards_template: template,
                              topology_arguments_json: '{"supplemental_heating_fuel":"NaturalGas"}')
      expect(plan.steps.last).to eq(measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency',
                                    arguments: { standards_template: template })
    end
  end

  # Plans BuildingSync files whose other Buildings do not change which building BOSS models.
  describe 'modeled building: topology' do
    include ModeledBuildingPlanBuilder

    modeled = ModeledBuildingPlanBuilder::MODELED
    b2_full = ModeledBuildingPlanBuilder::B2_FULL
    site2 = ModeledBuildingPlanBuilder::SITE2

    {
      'an empty Building B-2 in the same Site, with the PTAC on Section-office' => lambda do |spec|
        spec.load_fixture.tap { |doc| spec.add_building(doc, "<Building ID='B-2'/>") }
      end,
      'an empty Building B-2 in the same Site, with the PTAC on Section-Whole-building' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.add_building(doc, "<Building ID='B-2'/>")
          spec.set_premises(spec.find(doc, '//HVACSystem'), spec.section_links('Section-Whole-building'))
        end
      end,
      'a second Building in a second Facility' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.find(doc, '//Facilities').add_element(
            spec.element("<Facility ID='Facility-2'><Sites><Site ID='Site-2'><Buildings>#{b2_full}</Buildings></Site></Sites></Facility>")
          )
        end
      end,
      'a heating and PTAC pair on Section-office beside an empty Building B-2' => lambda do |spec|
        spec.load_fixture('l200_electric_baseboard_ptac.xml').tap { |doc| spec.add_building(doc, "<Building ID='B-2'/>") }
      end,
      'a heating delivery on the Building and its PTAC on Section-office beside an empty Building B-2' => lambda do |spec|
        spec.load_fixture('l200_electric_baseboard_ptac.xml').tap do |doc|
          heating, cooling = spec.find_all(doc, '//Delivery')
          spec.set_premises(heating, spec.building_link(modeled))
          spec.set_premises(cooling, spec.section_links('Section-office'))
          spec.add_building(doc, "<Building ID='B-2'/>")
        end
      end,
      # Item 5: premises that cover the modeled building normalize to that Building.
      'two PTAC HVACSystems, one on the modeled Building and one on its Section-office' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled))
          spec.add_twin(doc, spec.section_links('Section-office'))
        end
      end,
      'two PTAC HVACSystems, one on the modeled Building and one on its Section-office, beside an empty Building B-2' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled))
          spec.add_twin(doc, spec.section_links('Section-office'))
          spec.add_building(doc, "<Building ID='B-2'/>")
        end
      end,
      'one HVACSystem linking the modeled Building and its Section-office' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled) + spec.section_links('Section-office'))
        end
      end,
      'a Delivery linking the modeled Building and its Section-office' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.set_premises(spec.find(doc, '//Delivery'), spec.building_link(modeled) + spec.section_links('Section-office'))
        end
      end,
      'a LinkedBuildingID with FloorAreas, which stays whole-building (recorded default)' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.set_premises(spec.find(doc, '//HVACSystem'),
                            "<Building><LinkedBuildingID IDref='#{modeled}'><FloorAreas><FloorArea><FloorAreaType>Gross</FloorAreaType>" \
                            '<FloorAreaValue>1000</FloorAreaValue></FloorArea></FloorAreas></LinkedBuildingID></Building>')
        end
      end,
      # Item 3: a Site or Facility link counts when it holds only the modeled building.
      'the PTAC on its Site, which holds only the modeled building' => lambda do |spec|
        spec.load_fixture.tap { |doc| spec.set_premises(spec.find(doc, '//HVACSystem'), spec.site_link('Site-1')) }
      end,
      'the PTAC on its Facility, which holds only the modeled building' => lambda do |spec|
        spec.load_fixture.tap { |doc| spec.set_premises(spec.find(doc, '//HVACSystem'), spec.facility_link('Facility-1')) }
      end,
      'the PTAC on its Site, which holds only the modeled building, while Site-2 holds Building-2' => lambda do |spec|
        spec.load_fixture.tap do |doc|
          spec.add_site(doc, site2)
          spec.set_premises(spec.find(doc, '//HVACSystem'), spec.site_link('Site-1'))
        end
      end
    }.each do |label, build|
      it "plans topology for #{label}" do
        doc = build.call(self)
        plan = plan_as_boss(doc)

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.steps.first[:arguments][:zone_scope]).to eq('all_model_zones')
      end
    end

    it 'plans recovery for an ERV whose HVACSystem links its one-building Site' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      set_premises(find(doc, '//HVACSystem'), site_link(find(doc, '//Site').attributes['ID']))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.first[:arguments][:zone_scope]).to eq('all_model_zones')
      expect(plan.steps.map { |step| step[:measure_dir_name] }.last(3))
        .to eq(['apply_standard_hvac_sizing_and_efficiency', 'upgrade_hvac_exhaust_air_energy_or_heat_recovery',
                'modify_existing_heat_recovery'])
      expect(plan.steps.last[:arguments]).to eq(target_heat_exchanger_names: '*', effectiveness_metric: 'comstock_erv')
    end
  end

  # Premises that name anything other than the modeled building fall back before binding.
  describe 'modeled building: fallback' do
    include ModeledBuildingPlanBuilder

    modeled = ModeledBuildingPlanBuilder::MODELED
    b2_full = ModeledBuildingPlanBuilder::B2_FULL
    site2 = ModeledBuildingPlanBuilder::SITE2
    only = "BOSS models only Building #{modeled} (the first Building in the first Site of the first Facility)"
    ptac = 'Packaged Terminal Air Conditioner (HVACSystem HVACSystem-1)'

    it 'does not read another Building plus its own Section as a whole building, and names both' do
      doc = load_fixture.tap do |d|
        add_building(d, b2_full)
        set_premises(find(d, '//HVACSystem'), building_link('Building-2') + section_links('Section-B2'))
      end
      plan = plan_as_boss(doc)

      expect(plan.status).to eq :fallback
      expect(plan.messages).to eq [
        "#{ptac} links Building Building-2, but #{only}.",
        "#{ptac} links Section Section-B2, which is in Building Building-2; #{only}."
      ]
    end

    # Item 3: premises that name anything other than the modeled building fall back before binding.
    {
      'a LinkedBuildingID to Building-2, after the modeled building in Site-1' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link('Building-2'))
          end
        end,
        ["#{ptac} links Building Building-2, but #{only}."]
      ],
      'a LinkedBuildingID to Building-2 in Site-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_site(doc, site2)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link('Building-2'))
          end
        end,
        ["#{ptac} links Building Building-2, but #{only}."]
      ],
      'a LinkedBuildingID that is not in the file' => [
        ->(spec) { spec.load_fixture.tap { |doc| spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link('Building-nope')) } },
        ["#{ptac} links Building Building-nope, but the file has no Building with that ID; #{only}."]
      ],
      'a LinkedSiteID that is not in the file' => [
        ->(spec) { spec.load_fixture.tap { |doc| spec.set_premises(spec.find(doc, '//HVACSystem'), spec.site_link('Site-nope')) } },
        ["#{ptac} links Site Site-nope, but the file has no Site with that ID; #{only}."]
      ],
      'a LinkedFacilityID that is not in the file' => [
        ->(spec) { spec.load_fixture.tap { |doc| spec.set_premises(spec.find(doc, '//HVACSystem'), spec.facility_link('Facility-nope')) } },
        ["#{ptac} links Facility Facility-nope, but the file has no Facility with that ID; #{only}."]
      ],
      'a LinkedSiteID to Site-1, which holds both buildings' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.site_link('Site-1'))
          end
        end,
        ["#{ptac} links Site Site-1, which holds 2 buildings (#{modeled}, Building-2); #{only}."]
      ],
      'a LinkedFacilityID to Facility-1, whose Site-1 holds both buildings' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.facility_link('Facility-1'))
          end
        end,
        ["#{ptac} links Facility Facility-1, which holds 2 buildings (#{modeled}, Building-2); #{only}."]
      ],
      'a LinkedFacilityID to Facility-1, whose Site-1 and Site-2 hold one building each' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_site(doc, site2)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.facility_link('Facility-1'))
          end
        end,
        ["#{ptac} links Facility Facility-1, which holds 2 buildings (#{modeled}, Building-2); #{only}."]
      ],
      'a LinkedSiteID to Site-2, which holds only Building-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_site(doc, site2)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.site_link('Site-2'))
          end
        end,
        ["#{ptac} links Site Site-2, but #{only}, which is in Site Site-1."]
      ],
      'the modeled Building plus Building-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled) + spec.building_link('Building-2'))
          end
        end,
        ["#{ptac} links Building Building-2, but #{only}."]
      ],
      'the modeled Building plus Site-1, which holds both buildings' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled) + spec.site_link('Site-1'))
          end
        end,
        ["#{ptac} links Site Site-1, which holds 2 buildings (#{modeled}, Building-2); #{only}."]
      ],
      'the modeled Building plus Section-B2 of Building-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled) + spec.section_links('Section-B2'))
          end
        end,
        ["#{ptac} links Section Section-B2, which is in Building Building-2; #{only}."]
      ],
      'two PTAC HVACSystems, one on the modeled Building and one on Section-B2 of Building-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link(modeled))
            spec.add_twin(doc, spec.section_links('Section-B2'))
          end
        end,
        ["Packaged Terminal Air Conditioner (HVACSystem HVACSystem-2) links Section Section-B2, which is in Building Building-2; #{only}."]
      ],
      'Building-2 plus Section-office of the modeled building' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link('Building-2') + spec.section_links('Section-office'))
          end
        end,
        ["#{ptac} links Building Building-2, but #{only}."]
      ],
      'Section-office when Building-2 comes first in Site-1, so BOSS models Building-2' => [
        lambda do |spec|
          spec.load_fixture.tap do |doc|
            # The reader needs a YearOfConstruction on the building it models.
            spec.add_building(doc, b2_full.sub('<Sections>', '<YearOfConstruction>2005</YearOfConstruction><Sections>'), first: true)
          end
        end,
        ["#{ptac} links Section Section-office, which is in Building #{modeled}; BOSS models only Building Building-2 " \
         '(the first Building in the first Site of the first Facility).']
      ],
      'a heating and PTAC pair whose HVACSystem links Building-2' => [
        lambda do |spec|
          spec.load_fixture('l200_electric_baseboard_ptac.xml').tap do |doc|
            spec.add_building(doc, b2_full)
            spec.set_premises(spec.find(doc, '//HVACSystem'), spec.building_link('Building-2'))
          end
        end,
        ["Electric baseboard with cooling-only PTAC (HVACSystem HVACSystem-1) links Building Building-2, but #{only}."]
      ]
    }.each do |label, (build, messages)|
      it "falls back for #{label}, naming both buildings" do
        plan = plan_as_boss(build.call(self))

        expect(plan.status).to eq(:fallback)
        expect(plan.messages).to eq(messages)
      end
    end

    it 'falls back for an ERV whose HVACSystem links Building-2, naming the host and the recovery' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      add_building(doc, b2_full)
      system = find(doc, '//HVACSystem')
      set_premises(system, building_link('Building-2'))
      plan = plan_as_boss(doc)
      id = system.attributes['ID']
      erv_only = "BOSS models only Building #{find(doc, '//Building').attributes['ID']} " \
                 '(the first Building in the first Site of the first Facility)'

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq [
        "Packaged Rooftop Heat Pump (HVACSystem #{id}) links Building Building-2, but #{erv_only}.",
        "Exhaust air heat / energy recovery (HVACSystem #{id}) links Building Building-2, but #{erv_only}.",
        'Recovery ventilation and conditioning must both serve the whole building.'
      ]
    end
  end

  describe 'exhaust air recovery' do
    rtu = lambda do |id = 'D-1'|
      result.call(measure: 'hvac_packaged_rooftop_heat_pump', configuration: 'RTU HP', group_key: [:delivery, id],
                  record_ids: [id, 'HS-1', 'CS-1'], air_loop: { layout: :per_zone, delivery_ids: [id] })
    end
    # A furnace + cooling-only PTAC pair: furnace deliveries first, then PTAC deliveries, then sources.
    pair = lambda do |furnaces = ['D-H'], ptacs = ['D-C']|
      result.call(measure: 'hvac_heating_with_terminal_cooling', configuration: 'Central furnace with cooling-only PTAC',
                  group_key: [:delivery_pair, *furnaces, *ptacs], record_ids: furnaces + ptacs + ['HS-F', 'CS-P'],
                  air_loop: { layout: :shared, delivery_ids: furnaces })
            .tap { |r| r.measure_arguments = { 'heating_source' => 'central_gas_furnace' } }
    end
    recovery = lambda do |links = ['D-1'], id: 'O-1', premises: building, type: 'Heat recovery ventilator'|
      result.call(measure: 'upgrade_hvac_exhaust_air_energy_or_heat_recovery', configuration: 'Recovery',
                  group_key: [:recovery, id], record_ids: [id] + links, premises:)
            .tap { |r| r.measure_arguments = { 'ventilation_type' => type } }
    end

    it 'appends the ComStock recovery step and the latent-0 HRV step after sizing for a heat recovery ventilator' do
      plan = plan_for([rtu.call, rtu.call('D-2'), recovery.call(['D-1']), recovery.call(['D-2'], id: 'O-2')], hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }).to eq(
        ['apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency',
         'upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery']
      )
      expect(plan.steps[-2][:arguments]).to eq({})
      expect(plan.steps.last).to eq(
        measure_dir_name: 'modify_existing_heat_recovery',
        arguments: { target_heat_exchanger_names: '*', effectiveness_metric: 'latent_effectiveness', effectiveness: 0.0 }
      )
    end

    it 'appends one ComStock ERV preset after sizing and recovery for audited energy recovery ventilators' do
      plan = plan_for([rtu.call, rtu.call('D-2'), recovery.call(type: 'Energy recovery ventilator'),
                       recovery.call(['D-2'], id: 'O-2', type: 'Energy recovery ventilator')], hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }).to eq(
        ['apply_hvac_topology_to_zone_scope', 'apply_standard_hvac_sizing_and_efficiency',
         'upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery']
      )
      expect(plan.steps[-2][:arguments]).to eq({})
      expect(plan.steps.last).to eq(
        measure_dir_name: 'modify_existing_heat_recovery',
        arguments: { target_heat_exchanger_names: '*', effectiveness_metric: 'comstock_erv' }
      )
    end

    it "covers a furnace pair through its air loop's furnace deliveries, leaving the PTAC deliveries unlinked" do
      plan = plan_for([pair.call(['D-H1', 'D-H2'], ['D-C1', 'D-C2']), recovery.call(['D-H1', 'D-H2'])], hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }.last(3)).to eq(
        ['apply_standard_hvac_sizing_and_efficiency', 'upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery']
      )
    end

    # The sentence follows the host's air_loop layout, not its measure name.
    {
      ['PrimarySchool', 'hvac_packaged_rooftop_heat_pump', :per_zone] => true,
      ['PrimarySchool', 'hvac_vav_hw_reheat', :shared] => false,
      ['PrimarySchool', 'hvac_heating_with_terminal_cooling', :shared] => false,
      ['MediumOffice', 'hvac_packaged_rooftop_heat_pump', :per_zone] => false
    }.each do |(building_type, host, layout), expected|
      it "#{expected ? 'adds' : 'does not add'} the kitchen and dining note for #{building_type} on #{host} (#{layout} air loop)" do
        host_result = result.call(measure: host, configuration: 'Host', group_key: [:delivery, 'D-1'], record_ids: ['D-1'],
                                  air_loop: { layout:, delivery_ids: ['D-1'] })
        rec = recovery.call
        rec.basis = :policy
        rec.messages = ['ComStock recovery.']
        matcher = instance_double(BOSS::HvacConfigurationMatcher, match: [host_result, rec])
        step_builder = instance_double(BOSS::HvacStepBuilder)
        allow(step_builder).to receive(:build) do |r, **|
          BOSS::HvacStepBuilder::Binding.new(status: :bound, step: { measure_dir_name: r.measure, arguments: {} }, messages: [])
        end
        plan = described_class.new(matcher:, step_builder:, building_type:).plan(hvac_systems, '90.1-2019')

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        text = plan.note_entries.map { |n| n[:text] }.join
        expect(text.include?("the #{building_type} kitchen and dining zones have no audited recovery")).to be expected
        expect(rec.messages).to eq(['ComStock recovery.'])
      end
    end

    {
      'partial delivery coverage' => [-> { [rtu.call, rtu.call('D-2'), recovery.call] }, /does not serve deliveries D-2/],
      'zone equipment hosts' => [-> { [result.call(record_ids: ['D-1']), recovery.call] },
                                 /not supported with PTAC: it builds no air loop with outdoor air/],
      'a furnace pair whose second furnace delivery is unlinked' => [-> { [pair.call(['D-H1', 'D-H2']), recovery.call(['D-H1'])] },
                                                                     /does not serve deliveries D-H2\./],
      'non-building scope' => [-> { [rtu.call, recovery.call(premises: [{ type: 'ThermalZone', id: 'TZ-1' }])] },
                               /must both serve the whole building/],
      'separate ventilation' => [-> { [rtu.call, recovery.call, result.call(measure: 'hvac_doas', group_key: [:other, 'O-9'])] },
                                 /cannot be combined with separate ventilation/],
      'mixed recovery types' => [lambda {
        [rtu.call, rtu.call('D-2'), recovery.call(['D-1']), recovery.call(['D-2'], id: 'O-2', type: 'Energy recovery ventilator')]
      }, /Mixed heat and energy recovery/]
    }.each do |label, (results, message)|
      it "falls back for #{label}" do
        plan = plan_for(instance_exec(&results), hvac_systems)

        expect(plan.status).to eq(:fallback)
        expect(plan.messages.join("\n")).to match(message)
      end
    end

    it 'names each member on a Building that is not in the file, and keeps the recovery scope sentence' do
      b2 = [{ type: 'Building', id: 'B-2' }]
      plan = plan_for([rtu.call.tap { |r| r.premises = b2 }, recovery.call(premises: b2)], hvac_systems)
      missing = 'links Building B-2, but the file has no Building with that ID; BOSS models only Building B-1 ' \
                '(the first Building in the first Site of the first Facility).'

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq(["RTU HP (HVACSystem HVAC-1) #{missing}", "Recovery (HVACSystem HVAC-1) #{missing}",
                                   'Recovery ventilation and conditioning must both serve the whole building.'])
    end

    it 'plans the edited ASHRAE L2 fixture with recovery' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(reader.get_standard_template).to eq('90.1-2016')
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.first[:arguments]).to include(topology_measure: 'hvac_packaged_rooftop_heat_pump',
                                                      topology_arguments_json: '{"supplemental_heating_fuel":"NaturalGas"}')
      expect(plan.steps.last[:measure_dir_name]).to eq('modify_existing_heat_recovery')
      expect(plan.steps.last[:arguments]).to eq(target_heat_exchanger_names: '*', effectiveness_metric: 'comstock_erv')
    end

    ['FullServiceRestaurant', 'RSD'].each do |building_type|
      it "keeps topology with a WARN note and no recovery steps for a #{building_type} ERV" do
        path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
        doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
        reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
        plan = described_class.new(building_type:).plan(reader.get_hvac_systems_xml, reader.get_standard_template)

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.steps.map { |s| s[:measure_dir_name] }).not_to include('upgrade_hvac_exhaust_air_energy_or_heat_recovery',
                                                                           'modify_existing_heat_recovery')
        expect(plan.note_entries.map { |n| n.slice(:level, :basis, :applied) }).to eq([{ level: :warn, basis: :policy, applied: true }])
        expect(plan.note_entries.first[:text]).to include("excludes building type '#{building_type}'")
      end
    end

    it 'keeps a restaurant ERV that covers only some deliveries on topology, since nothing is built' do
      results = [rtu.call, rtu.call('D-2'), recovery.call(type: 'Energy recovery ventilator')]
      results.last.tap do |r|
        r.status = :not_mappable
        r.measure = nil
        r.blocking = false
        r.basis = :policy
        r.messages = ["Not modeled: ComStock's recovery measure excludes building type 'FullServiceRestaurant'."]
      end
      plan = plan_for(results, hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |s| s[:measure_dir_name] }).not_to include('upgrade_hvac_exhaust_air_energy_or_heat_recovery')
    end

    it 'keeps the ERV fixture with DemandControlVentilation true on topology, naming DCV in the WARN note' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      text = File.read(path)
      expect(text).to include('<auc:DemandControlVentilation>false</auc:DemandControlVentilation>')
      doc = REXML::Document.new(text.sub('<auc:DemandControlVentilation>false<', '<auc:DemandControlVentilation>true<'),
                                ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.note_entries.map { |n| n.slice(:level, :basis, :applied) }).to eq([{ level: :warn, basis: :policy, applied: true }])
      expect(plan.note_entries.first[:text]).to include('Not transferred: MV/DemandControlVentilation')
    end

    # create_bar names zones after the space types get_space_types_from_building_type returns with
    # whole_building: true (create_bar.rb), and ComStock skips loops whose zone names contain Kitchen or
    # Dining. With whole_building: false, MediumOffice and LargeOffice would also have a Dining type.
    it 'lists every building type with kitchen or dining zones, apart from the restaurants ComStock excludes' do
      types = JSON.parse(File.read(BUILDING_TYPES_BY_OCCUPANCY_CLASSIFICATION_PATH)).values.flatten
                  .map { |entry| entry.dig('standards_building_type', ASHRAE90_1) }.compact.uniq
      excluded = BOSS::HvacConfigurationMatcher::COMSTOCK_RECOVERY_EXCLUDED_BUILDING_TYPES
      BOSS::HvacStepBuilder::STANDARDS_TEMPLATES.each do |template|
        found = types.select do |type|
          space_types = OpenstudioStandards::CreateTypical.get_space_types_from_building_type(type, template:, whole_building: true)
          (space_types || {}).keys.any? { |name| name =~ /kitchen|dining/i }
        end
        expect((found - excluded).sort).to eq(described_class::KITCHEN_DINING_BUILDING_TYPES.sort), template
      end
    end

    it 'falls back for a restaurant ERV when approximations are off' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new(building_type: 'FullServiceRestaurant', allow_approximations: false)
                            .plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join).to match(/no buildingsync-measures-gem measure/)
    end

    ['Example_ASHRAE_L2_Report.xml', 'BuildingEQ-1.0.0.xml'].each do |file_name|
      it "keeps #{file_name} on the fallback baseline" do
        path = File.expand_path("../../files/v2.7.0/#{file_name}", __dir__)
        doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
        reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

        expect(described_class.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template).status).to eq(:fallback)
      end
    end

    it 'folds the ASHRAE L2 economizer delivery with a policy note and infers recovery integration' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      results = BOSS::HvacConfigurationMatcher.new.match(BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_hvac_systems_xml)

      fold = results.select { |r| r.record_ids.first == 'Delivery-45022140' }
      expect(fold.length).to eq(1)
      expect(fold.first).to have_attributes(status: :missing_input, blocking: false, basis: :policy,
                                            record_ids: ['Delivery-45022140', 'Delivery-45022120'])
      recovery = results.find { |r| r.measure == 'upgrade_hvac_exhaust_air_energy_or_heat_recovery' }
      expect(recovery.status).to eq(:match), recovery.messages.join(' ')
      expect(recovery.record_ids.drop(1)).to eq(['Delivery-45022120'])
      expect(recovery.messages.join).to match(/Integration inferred/)
      expect(recovery.measure_arguments).to eq('ventilation_type' => 'Energy recovery ventilator')
    end
  end

  describe 'notes' do
    ptac_path = File.expand_path('../../files/v2.7.0/l200_hvac/l200_ptac.xml', __dir__)
    # l200_ptac.xml plus one OtherHVACSystem linked to its only delivery.
    ptac_with = lambda do |other_xml|
      text = File.read(ptac_path)
      prefix = text[/<(\w+:)?HVACSystem ID="HVACSystem-1"/, 1].to_s
      xml = "<OtherHVACSystems>#{other_xml}</OtherHVACSystems>".gsub(%r{<(/?)([A-Za-z])}, "<\\1#{prefix}\\2")
      doc = REXML::Document.new(text.sub("</#{prefix}HVACSystem>", "#{xml}</#{prefix}HVACSystem>"), ignore_whitespace_nodes: :all)
      REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
    end
    record = lambda do |ventilation, integration: 'Stand-alone'|
      "<OtherHVACSystem ID=\"O-1\"><OtherHVACType><MechanicalVentilation>#{ventilation}</MechanicalVentilation></OtherHVACType>" \
        "<Integration>#{integration}</Integration>" \
        '<LinkedDeliveryIDs><LinkedDeliveryID IDref="Delivery-1"/></LinkedDeliveryIDs></OtherHVACSystem>'
    end

    {
      'integrated outdoor air' => [record.call('<VentilationType>Supply only</VentilationType>',
                                               integration: 'Integrated with central air distribution'), 'integrated'],
      'VentilationType None' => [record.call('<VentilationType>None</VentilationType>'), 'no_hvac'],
      'untyped MechanicalVentilation' => [record.call('<DemandControlVentilation>false</DemandControlVentilation>'), 'missing_input']
    }.each do |label, (other_xml, status)|
      it "plans topology for l200_ptac.xml plus #{label}, with one note" do
        plan = described_class.new.plan(ptac_with.call(other_xml), '90.1-2013')

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.messages).to eq([])
        expect(plan.steps.first[:arguments][:topology_measure]).to eq('hvac_ptac')
        expect(plan.note_entries.length).to eq(1)
        expect(plan.note_entries.first).to include(level: :info, basis: :doc, applied: true)
        expect(plan.note_entries.first[:text]).to include("(#{status}, doc; O-1, Delivery-1)")
      end
    end

    it 'keeps recovery on topology when the ERV file also has an integrated outdoor-air note' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      integrated = '<auc:OtherHVACSystem ID="O-INT"><auc:OtherHVACType><auc:MechanicalVentilation>' \
                   '<auc:VentilationType>Supply only</auc:VentilationType></auc:MechanicalVentilation></auc:OtherHVACType>' \
                   '<auc:Integration>Integrated with central air distribution</auc:Integration><auc:LinkedDeliveryIDs>' \
                   '<auc:LinkedDeliveryID IDref="Delivery-45022120"/></auc:LinkedDeliveryIDs></auc:OtherHVACSystem>'
      doc = REXML::Document.new(File.read(path).sub('</auc:OtherHVACSystems>', "#{integrated}</auc:OtherHVACSystems>"),
                                ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new.plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }.last(2))
        .to eq(['upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery'])
      expect(plan.note_entries.map { |n| n.slice(:level, :basis, :applied) })
        .to eq([{ level: :warn, basis: :policy, applied: true }, { level: :info, basis: :doc, applied: true }])
      expect(plan.note_entries.last[:text]).to include('(integrated, doc; O-INT, Delivery-45022120)')
    end

    it 'falls back on a blocking record and keeps the notes' do
      note = result.call(status: :no_hvac, configuration: 'None', messages: ['names nothing'], record_ids: ['O-1'])
      note.blocking = false
      note.basis = :doc
      plan = plan_for([result.call, note,
                       result.call(status: :not_mappable, configuration: 'Humidifier', messages: ['no measure'])], hvac_systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq(['Humidifier (not_mappable): no measure'])
      expect(plan.note_entries.map { |n| n[:text] }).to eq(['None (no_hvac, doc; O-1): names nothing'])
    end

    it 'falls back with found 0 when every record is a note' do
      note = result.call(status: :integrated, configuration: 'Integrated', messages: ['integrated'], record_ids: ['O-1'])
      note.blocking = false
      note.basis = :doc
      plan = plan_for([note], hvac_systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join).to match(/found 0; the HVAC records carry only notes/)
      expect(plan.notes).to eq([note])
    end

    it 'deduplicates notes by configuration and text, and marks policy matches not applied on fallback' do
      notes = ['O-1', 'O-2'].map do |id|
        note = result.call(status: :integrated, configuration: 'Integrated', messages: ['integrated'], record_ids: [id])
        note.blocking = false
        note.basis = :doc
        note
      end
      recovery = result.call(measure: 'upgrade_hvac_exhaust_air_energy_or_heat_recovery', configuration: 'Recovery',
                             messages: ['ComStock'], record_ids: ['O-3'], group_key: [:recovery, 'O-3'])
      recovery.basis = :policy
      recovery.measure_arguments = { 'ventilation_type' => 'Heat recovery ventilator' }
      plan = plan_for(notes + [recovery, result.call(premises: [{ type: 'ThermalZone', id: 'TZ-1' }])], hvac_systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.note_entries).to eq(
        [{ level: :info, basis: :doc, applied: true, text: 'Integrated (integrated, doc; O-1, O-2): integrated' },
         { level: :warn, basis: :policy, applied: false, text: 'Recovery (match, policy; O-3): ComStock (not applied)' }]
      )
    end

    # Adds a gas furnace HeatingSource that no Delivery references to HVACSystem-1.
    unused_source = lambda do |systems|
      sources = REXML::XPath.first(systems, ".//*[local-name()='HeatingSources']")
      prefix = sources.prefix.empty? ? '' : "#{sources.prefix}:"
      sources.add_element("#{prefix}HeatingSource", 'ID' => 'HS-Furnace').add_element("#{prefix}HeatingSourceType")
             .add_element("#{prefix}Furnace")
      systems
    end
    unused_text = 'Unreferenced records (missing_input, unused; HS-Furnace): Not modeled: HS-Furnace is not referenced by any ' \
                  'Delivery in HVACSystem-1.'

    it 'plans topology for l200_ptac.xml plus an unreferenced HeatingSource, with a WARN note in both approximation modes' do
      [true, false].each do |allow|
        plan = described_class.new(allow_approximations: allow).plan(unused_source.call(ptac_with.call('')), '90.1-2013')

        expect(plan.status).to eq(:topology), plan.messages.join("\n")
        expect(plan.note_entries).to eq([{ level: :warn, basis: :unused, applied: true, text: unused_text }])
      end
    end

    it 'keeps the unreferenced-records note on a fallback plan' do
      plan = described_class.new.plan(unused_source.call(ptac_with.call(record.call('<VentilationType>Other</VentilationType>'))), '90.1-2013')

      expect(plan.status).to eq(:fallback)
      expect(plan.note_entries).to eq([{ level: :warn, basis: :unused, applied: true, text: unused_text }])
    end

    it 'defaults notes to empty for plans built without them' do
      expect(described_class::Plan.new(status: :fallback, steps: [], messages: []).note_entries).to eq([])
    end

    it 'falls back for ComStock recovery when approximations are off' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new(allow_approximations: false).plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join).to match(/Exhaust air heat .* no buildingsync-measures-gem measure/)
    end
  end

  describe 'ventilation and recovery premises from linked deliveries' do
    include ModeledBuildingPlanBuilder

    # Moves HVACSystem-1's LinkedPremises onto the given deliveries, as Section-office links.
    def premises_on(doc, *delivery_ids)
      sys = find(doc, '//HVACSystem')
      sys.elements.delete(find(sys, 'LinkedPremises'))
      delivery_ids.each { |id| set_premises(REXML::XPath.first(sys, ".//*[@ID='#{id}']"), section_links('Section-office')) }
      doc
    end

    it 'plans a DOAS that links no premises on the Section its delivery serves' do
      plan = plan_as_boss(premises_on(load_fixture('l200_pthp_doas.xml'), 'Delivery-1', 'Delivery-V'))

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp', 'hvac_doas'])
    end

    it 'still falls back when the DOAS delivery serves no premises either' do
      plan = plan_as_boss(premises_on(load_fixture('l200_pthp_doas.xml'), 'Delivery-1'))

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq(['Dedicated Outdoor Air System (missing_input): Dedicated Outdoor Air System links no premises; ' \
                                   'only whole-building premises can be bound to generated baseline zones.'])
    end

    it 'falls back when a DOAS without LinkedPremises takes a Section the building does not bind from its delivery' do
      doc = load_fixture('l200_pthp_doas.xml')
      set_premises(REXML::XPath.first(doc, "//*[@ID='Delivery-V']"), section_links('Section-excluded'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join("\n")).to include('Dedicated Outdoor Air System (missing_input): Dedicated Outdoor Air System links ' \
                                                  'Section Section-excluded; only whole-building premises can be bound')
    end

    it 'plans integrated recovery that links no premises on the Section its delivery serves' do
      doc = premises_on(load_fixture('l200_rtu_ac.xml'), 'Delivery-1')
      sys = find(doc, '//HVACSystem')
      hrv = "<OtherHVACSystems><OtherHVACSystem ID='Other-HRV'><OtherHVACType><MechanicalVentilation><VentilationType>Heat recovery " \
            'ventilator</VentilationType></MechanicalVentilation></OtherHVACType><Integration>Integrated with central air distribution' \
            "</Integration><LinkedDeliveryIDs><LinkedDeliveryID IDref='Delivery-1'/></LinkedDeliveryIDs></OtherHVACSystem></OtherHVACSystems>"
      sys.insert_after(find(sys, 'HeatingAndCoolingSystems'), element(hrv))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }.last(2))
        .to eq(['upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery'])
    end
  end

  describe '.proposed_system_ids' do
    def systems_with_measures(measure_xml)
      xml = <<~XML
        <auc:BuildingSync xmlns:auc="http://buildingsync.net/schemas/bedes-auc/2019">
          <auc:Facilities><auc:Facility>
            <auc:Systems><auc:HVACSystems>
              <auc:HVACSystem ID="Existing"/><auc:HVACSystem ID="Alt"/><auc:HVACSystem ID="Mod"/>
            </auc:HVACSystems></auc:Systems>
            <auc:Measures>#{measure_xml}</auc:Measures>
          </auc:Facility></auc:Facilities>
        </auc:BuildingSync>
      XML
      REXML::XPath.first(REXML::Document.new(xml), "//*[local-name()='HVACSystems']")
    end

    it 'returns no IDs without HVACSystems or measure references' do
      expect(described_class.proposed_system_ids(nil)).to eq([])
      expect(described_class.proposed_system_ids(systems_with_measures(''))).to eq([])
    end

    it 'returns unique HVACSystem IDs named as alternatives or modified systems, without changing the XML' do
      systems = systems_with_measures(<<~XML)
        <auc:Measure ID="M1"><auc:TypeOfMeasure><auc:Replacements><auc:Replacement>
          <auc:ExistingSystemReplaced IDref="Existing"/>
          <auc:AlternativeSystemReplacement IDref="Alt"/>
          <auc:AlternativeSystemReplacement IDref="Alt"/>
          <auc:AlternativeSystemReplacement IDref="Lighting-1"/>
        </auc:Replacement></auc:Replacements></auc:TypeOfMeasure></auc:Measure>
        <auc:Measure ID="M2"><auc:TypeOfMeasure><auc:ModificationRetrocommissions><auc:ModificationRetrocommissioning>
          <auc:ModifiedSystem IDref="Mod"/>
        </auc:ModificationRetrocommissioning></auc:ModificationRetrocommissions></auc:TypeOfMeasure></auc:Measure>
      XML
      before = systems.document.to_s

      expect(described_class.proposed_system_ids(systems)).to eq(['Alt', 'Mod'])
      expect(systems.document.to_s).to eq(before)
    end

    it 'returns HVACSystem IDs named as added systems' do
      systems = systems_with_measures(<<~XML)
        <auc:Measure ID="M1"><auc:TypeOfMeasure><auc:Additions><auc:Addition>
          <auc:AlternativeSystemAdded IDref="Alt"/>
        </auc:Addition></auc:Additions></auc:TypeOfMeasure></auc:Measure>
      XML

      expect(described_class.proposed_system_ids(systems)).to eq(['Alt'])
    end
  end

  # A measure can name a Delivery or OtherHVACSystem as proposed, but the planner leaves out only whole
  # HVACSystems, so a proposed record inside a planned HVACSystem falls back instead of being built.
  describe 'proposed records' do
    include ModeledBuildingPlanBuilder

    erv_path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
    erv_id = 'OtherHVACSystemType-45022180'
    erv_system = 'HVACSystemType-45022100'
    first_measure = 'MeasureType-45022280'
    # Each proposed-system element with the TypeOfMeasure wrappers the schema puts around it.
    wrappers = { 'AlternativeSystemReplacement' => ['Replacements', 'Replacement'],
                 'ModifiedSystem' => ['ModificationRetrocommissions', 'ModificationRetrocommissioning'],
                 'AlternativeSystemAdded' => ['Additions', 'Addition'] }

    # Names id as proposed with element_name in the document's first Measure, or in a new Measure measure_id.
    def propose(doc, element_name, id, wrappers, measure_id: nil)
      measure = if measure_id
                  find(doc, '//Measures').add_element(element("<Measure ID='#{measure_id}'/>"))
                else
                  find(doc, '//Measure')
                end
      parent = wrappers[element_name].reduce(measure.add_element(element('<TypeOfMeasure/>'))) do |el, name|
        el.add_element(element("<#{name}/>"))
      end
      parent.add_element(element("<#{element_name} IDref='#{id}'/>"))
      doc
    end

    # Plans as Boss.plan_baseline_hvac does, with the proposed systems excluded.
    def plan_with_proposed(doc)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      systems = reader.get_hvac_systems_xml
      BOSS::BaselineHvacPlanner.new.plan(systems, reader.get_standard_template, building: reader.building_xml,
                                                                                exclude_system_ids: described_class.proposed_system_ids(systems))
    end

    def read_doc(path) = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)

    wrappers.each_key do |name|
      it "falls back instead of building recovery when a measure names the ERV OtherHVACSystem as proposed (#{name})" do
        expect(plan_with_proposed(read_doc(erv_path)).steps.map { |step| step[:measure_dir_name] })
          .to include('upgrade_hvac_exhaust_air_energy_or_heat_recovery')

        plan = plan_with_proposed(propose(read_doc(erv_path), name, erv_id, wrappers))

        expect(plan.status).to eq(:fallback)
        expect(plan.steps).to eq([])
        expect(plan.messages).to eq(["Proposed OtherHVACSystem #{erv_id} (#{name} in #{first_measure}) is part of HVACSystem " \
                                     "#{erv_system}, which is planned; BOSS leaves out only whole HVACSystems, so put proposed " \
                                     'records in their own HVACSystem.'])
      end
    end

    it 'falls back when a measure names a Delivery inside a planned HVACSystem, listing every measure' do
      doc = propose(read_doc(erv_path), 'ModifiedSystem', 'Delivery-45022120', wrappers)
      propose(doc, 'AlternativeSystemReplacement', 'Delivery-45022120', wrappers, measure_id: 'Measure-2')
      plan = plan_with_proposed(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq(["Proposed Delivery Delivery-45022120 (ModifiedSystem in #{first_measure}; " \
                                   "AlternativeSystemReplacement in Measure-2) is part of HVACSystem #{erv_system}, which is " \
                                   'planned; BOSS leaves out only whole HVACSystems, so put proposed records in their own HVACSystem.'])
    end

    it 'falls back with a hint when a measure modifies the ERV OtherHVACSystem in place' do
      doc = propose(read_doc(erv_path), 'ModifiedSystem', erv_id, wrappers)
      modified = find(doc, '//ModifiedSystem')
      modified.parent.insert_before(modified, element("<ExistingSystemAffected IDref='#{erv_id}'/>"))
      plan = plan_with_proposed(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to eq(["Proposed OtherHVACSystem #{erv_id} (ModifiedSystem in #{first_measure}) is part of HVACSystem " \
                                   "#{erv_system}, which is planned; BOSS leaves out only whole HVACSystems, so put proposed " \
                                   'records in their own HVACSystem; for a record modified in place (ExistingSystemAffected and ' \
                                   'ModifiedSystem with the same ID), give the modified record its own ID as well.'])
    end

    it 'ignores proposed records in an HVACSystem that include_system_ids or exclude_system_ids leaves out' do
      doc = propose(split_doas(load_fixture('l200_pthp_doas.xml')), 'AlternativeSystemAdded', 'OtherHVACSystem-1', wrappers,
                    measure_id: 'Measure-DOAS')
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      systems = reader.get_hvac_systems_xml
      [{ include_system_ids: ['HVACSystem-1'] }, { exclude_system_ids: ['HVACSystem-2'] }].each do |ids|
        plan = described_class.new.plan(systems, reader.get_standard_template, building: reader.building_xml, **ids)

        expect(plan.status).to eq(:topology), "#{ids}: #{plan.messages.join("\n")}"
        expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp'])
      end
    end

    # l200_pthp_doas.xml with the DOAS (Delivery-V, its placeholder sources and OtherHVACSystem-1) moved
    # into its own HVACSystem-2, which links the same premises.
    def split_doas(doc)
      system = find(doc, '//HVACSystem')
      doas = system.parent.add_element(element("<HVACSystem ID='HVACSystem-2'><HeatingAndCoolingSystems><HeatingSources/>" \
                                               '<CoolingSources/><Deliveries/></HeatingAndCoolingSystems></HVACSystem>'))
      { 'HeatingSources' => 'HeatingSource-V', 'CoolingSources' => 'CoolingSource-V', 'Deliveries' => 'Delivery-V' }.each do |list, id|
        record = find_all(system, "HeatingAndCoolingSystems/#{list}/*").find { |el| el.attributes['ID'] == id }
        find(doas, "HeatingAndCoolingSystems/#{list}").add_element(record)
      end
      doas.add_element(find(system, 'OtherHVACSystems'))
      doas.add_element(find(system, 'LinkedPremises').deep_clone)
      doc
    end

    it 'leaves out a DOAS HVACSystem named in AlternativeSystemAdded' do
      plan = plan_with_proposed(split_doas(load_fixture('l200_pthp_doas.xml')))
      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp', 'hvac_doas'])

      plan = plan_with_proposed(propose(split_doas(load_fixture('l200_pthp_doas.xml')), 'AlternativeSystemAdded', 'HVACSystem-2',
                                        wrappers, measure_id: 'Measure-DOAS'))

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp'])
    end

    it 'leaves out a proposed HVACSystem whose own OtherHVACSystem is also named as proposed' do
      doc = propose(split_doas(load_fixture('l200_pthp_doas.xml')), 'AlternativeSystemAdded', 'HVACSystem-2', wrappers,
                    measure_id: 'Measure-DOAS')
      propose(doc, 'AlternativeSystemAdded', 'OtherHVACSystem-1', wrappers, measure_id: 'Measure-DOAS-2')
      plan = plan_with_proposed(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp'])
    end
  end

  it 'plans the existing system when an unmappable proposed HVACSystem is excluded' do
    path = File.expand_path('../../files/v2.7.0/example-smalloffice-level2.xml', __dir__)
    doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
    systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
    prefix = systems.prefix.empty? ? '' : "#{systems.prefix}:"
    systems.add_element("#{prefix}HVACSystem", 'ID' => 'Proposed-HVAC')
    measure = systems.parent.parent.add_element("#{prefix}Measures").add_element("#{prefix}Measure", 'ID' => 'M-1')
    ["#{prefix}TypeOfMeasure", "#{prefix}Replacements", "#{prefix}Replacement"]
      .reduce(measure) { |parent, name| parent.add_element(name) }
      .add_element("#{prefix}AlternativeSystemReplacement", 'IDref' => 'Proposed-HVAC')

    expect(described_class.new.plan(systems, 'DOE Ref 1980-2004').status).to eq(:fallback)
    plan = described_class.new.plan(systems, 'DOE Ref 1980-2004',
                                    exclude_system_ids: described_class.proposed_system_ids(systems))
    expect(plan.status).to eq(:topology), plan.messages.join("\n")
    expect(plan.steps.first[:arguments]).to include(topology_measure: 'hvac_packaged_rooftop_heat_pump', operation: 'create')
  end

  describe 'planning log' do
    let(:log) { StringIO.new }

    before do
      logger = Logger.new(log)
      logger.formatter = proc { |severity, _time, _progname, message| "#{severity[0]} #{message}\n" }
      allow(BOSS).to receive(:BOSS_logger).and_return(logger)
    end

    def lines = log.string.lines.map(&:chomp)

    it 'names the measure that proposes each excluded system, and include_system_ids' do
      path = File.expand_path('../../files/v2.7.0/example-smalloffice-level2.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
      prefix = systems.prefix.empty? ? '' : "#{systems.prefix}:"
      existing = described_class._system_ids(systems)
      systems.add_element("#{prefix}HVACSystem", 'ID' => 'Proposed-HVAC')
      measure = systems.parent.parent.add_element("#{prefix}Measures").add_element("#{prefix}Measure", 'ID' => 'M-1')
      ["#{prefix}TypeOfMeasure", "#{prefix}ModificationRetrocommissions", "#{prefix}ModificationRetrocommissioning"]
        .reduce(measure) { |parent, name| parent.add_element(name) }
        .add_element("#{prefix}ModifiedSystem", 'IDref' => 'Proposed-HVAC')

      described_class.new.plan(systems, 'DOE Ref 1980-2004', include_system_ids: existing,
                                                             exclude_system_ids: described_class.proposed_system_ids(systems))

      expect(lines).to include("I |\t- excluding proposed systems...",
                               "I |\t  excluded Proposed-HVAC (ModifiedSystem in M-1; not in include_system_ids)")
    end

    it 'names each excluded HVACSystem and why when none is left to plan, at INFO' do
      plan = plan_for([result.call], hvac_systems, exclude_system_ids: ['HVAC-1'])
      expect(plan.messages).to eq(['No HVACSystem left to plan: HVAC-1 (in exclude_system_ids).'])
      expect(lines).to include("I |\t  No HVACSystem left to plan: HVAC-1 (in exclude_system_ids).")

      second = result.call.tap { |r| r.hvac_system_id = 'HVAC-2' }
      plan = plan_for([result.call, second], hvac_systems, include_system_ids: [])
      expect(plan.messages).to eq(['No HVACSystem left to plan: HVAC-1 (not in include_system_ids), HVAC-2 (not in include_system_ids).'])
    end

    it 'names the measure that proposes the only HVACSystem when none is left to plan' do
      path = File.expand_path('../../files/v2.7.0/l200_hvac/l200_ptac.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
      prefix = systems.prefix.empty? ? '' : "#{systems.prefix}:"
      measure = systems.parent.parent.add_element("#{prefix}Measures").add_element("#{prefix}Measure", 'ID' => 'M-1')
      ["#{prefix}TypeOfMeasure", "#{prefix}Replacements", "#{prefix}Replacement"]
        .reduce(measure) { |parent, name| parent.add_element(name) }
        .add_element("#{prefix}AlternativeSystemReplacement", 'IDref' => 'HVACSystem-1')
      plan = described_class.new.plan(systems, '90.1-2013', exclude_system_ids: described_class.proposed_system_ids(systems))

      expect(plan.messages).to eq(['No HVACSystem left to plan: HVACSystem-1 (AlternativeSystemReplacement in M-1).'])
    end

    it 'logs a proposed OtherHVACSystem in a planned HVACSystem at WARN in the excluding stage, and stops there' do
      path = File.expand_path('../../files/v2.7.0/l200_hvac/l200_pthp_doas.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      systems = REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
      measure = REXML::XPath.first(doc, "//*[local-name()='Measures']").add_element('Measure', 'ID' => 'M-DOAS')
      addition = ['TypeOfMeasure', 'Additions', 'Addition'].reduce(measure) { |parent, name| parent.add_element(name) }
      addition.add_element('AlternativeSystemAdded', 'IDref' => 'OtherHVACSystem-1')
      plan = described_class.new.plan(systems, '90.1-2013', exclude_system_ids: described_class.proposed_system_ids(systems))

      expect(plan.messages).to eq(['Proposed OtherHVACSystem OtherHVACSystem-1 (AlternativeSystemAdded in M-DOAS) is part of ' \
                                   'HVACSystem HVACSystem-1, which is planned; BOSS leaves out only whole HVACSystems, so put ' \
                                   'proposed records in their own HVACSystem.'])
      stage = lines.index("I |\t- excluding proposed systems...")
      expect(lines[stage + 1, 2]).to eq(["I |\t  none", "W |\t  #{plan.messages.first}"])
      expect(lines).not_to include("I |\t- matching HVAC records...")
    end

    it 'labels an excluded HVACSystem without an ID' do
      systems = REXML::XPath.first(REXML::Document.new('<BuildingSync><HVACSystems><HVACSystem/></HVACSystems></BuildingSync>'),
                                   "//*[local-name()='HVACSystems']")
      plan = described_class.new.plan(systems, '90.1-2019', include_system_ids: [])

      expect(plan.messages).to eq(['No HVACSystem left to plan: an HVACSystem without an ID (not in include_system_ids).'])
      expect(lines).to include("I |\t  excluded an HVACSystem without an ID (not in include_system_ids)")
    end

    it 'keeps "No HVACSystem records." when the HVACSystems element has none' do
      plan = described_class.new.plan(hvac_systems, '90.1-2019')

      expect(plan.messages).to eq(['No HVACSystem records.'])
      expect(lines).to include("I |\t  No HVACSystem records.")
    end

    describe 'fallback level for an HVACSystem with only sources and plants' do
      sources_only = '<HVACSystem ID="H-1"><HeatingAndCoolingSystems><HeatingSources><HeatingSource ID="HS-1"/></HeatingSources>' \
                     '</HeatingAndCoolingSystems><Plants><HeatingPlants><HeatingPlant ID="HP-1"/></HeatingPlants></Plants></HVACSystem>'
      family = '<HVACSystem ID="H-1"><PrincipalHVACSystemType>Packaged Rooftop Air Conditioner</PrincipalHVACSystemType></HVACSystem>'
      # NoHeating and NoCooling placeholder sources record no equipment, so this is family-level data too.
      placeholders = '<HVACSystem ID="H-1"><HeatingAndCoolingSystems><HeatingSources><HeatingSource ID="HS-NH"><HeatingSourceType>' \
                     '<NoHeating/></HeatingSourceType></HeatingSource></HeatingSources><CoolingSources><CoolingSource ID="CS-NC">' \
                     '<CoolingSourceType><NoCooling/></CoolingSourceType></CoolingSource></CoolingSources></HeatingAndCoolingSystems>' \
                     '<PrincipalHVACSystemType>Packaged Terminal Air Conditioner</PrincipalHVACSystemType></HVACSystem>'
      furnace = '<HVACSystem ID="H-1"><HeatingAndCoolingSystems><HeatingSources><HeatingSource ID="HS-F"><HeatingSourceType>' \
                '<Furnace/></HeatingSourceType></HeatingSource></HeatingSources></HeatingAndCoolingSystems>' \
                '<PrincipalHVACSystemType>Packaged Rooftop Air Conditioner</PrincipalHVACSystemType></HVACSystem>'
      systems_for = lambda do |system_xml|
        REXML::XPath.first(REXML::Document.new("<BuildingSync><HVACSystems>#{system_xml}</HVACSystems></BuildingSync>"),
                           "//*[local-name()='HVACSystems']")
      end

      it 'logs the matching-stage fallback at WARN, naming the records' do
        plan = described_class.new.plan(systems_for.call(sources_only), '90.1-2019')

        expect(plan.messages).to eq(['H-1 (missing_input): HVACSystem has HeatingSource, CoolingSource or plant records (HS-1, HP-1) ' \
                                     'but no Delivery or OtherHVACSystem records in this HVACSystem; add one that references them to ' \
                                     'select a topology.'])
        expect(lines).to include("I |\t|\t- HS-1, HP-1 (H-1): no configuration (missing_input)",
                                 "W |\t  #{plan.messages.first}")
      end

      it 'logs the unsupported-template fallback at WARN, and at INFO for family-level data' do
        described_class.new.plan(systems_for.call(sources_only), 'ComStock 90.1-2019')
        described_class.new.plan(systems_for.call(family), 'ComStock 90.1-2019')
        described_class.new.plan(systems_for.call(placeholders), 'ComStock 90.1-2019')

        template = lines.grep(/Template 'ComStock 90.1-2019' is not supported/)
        expect(template.map { |line| line[0] }).to eq(['W', 'I', 'I'])
      end

      it 'logs a principal type with only placeholder sources at INFO, as family-level data' do
        plan = described_class.new.plan(systems_for.call(placeholders), '90.1-2019')

        expect(plan.messages).to eq(['H-1 (missing_input): Only family-level data (Packaged Terminal Air Conditioner); detailed records ' \
                                     'are required to select a topology.'])
        expect(lines).to include("I |\t  #{plan.messages.first}")
      end

      it 'logs a principal type with a furnace source at WARN, naming the principal type' do
        plan = described_class.new.plan(systems_for.call(furnace), '90.1-2019')

        expect(plan.messages).to eq(['H-1 (missing_input): HVACSystem has HeatingSource, CoolingSource or plant records (HS-F; ' \
                                     'family-level: Packaged Rooftop Air Conditioner) but no Delivery or OtherHVACSystem records in ' \
                                     'this HVACSystem; add one that references them to select a topology.'])
        expect(lines).to include("W |\t  #{plan.messages.first}")
      end
    end

    it 'ends the block with the error when a stage raises' do
      step_builder = instance_double(BOSS::HvacStepBuilder)
      allow(step_builder).to receive(:build).and_raise(ArgumentError, 'unsupported operation')
      planner = described_class.new(matcher: instance_double(BOSS::HvacConfigurationMatcher, match: [result.call]), step_builder:)

      expect { planner.plan(hvac_systems, '90.1-2019') }.to raise_error(ArgumentError, 'unsupported operation')
      expect(lines).to include("I |\t- building steps...", "E |\t  planning failed: ArgumentError: unsupported operation")
      expect(lines.last(2)).to match [a_string_including(' planning failed. '), 'I ']
    end
  end
end
