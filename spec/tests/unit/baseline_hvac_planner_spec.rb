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

  def load_fixture(name = 'l200_ptac.xml')
    path = File.expand_path("../../files/v2.7.0/l200_hvac/#{name}", __dir__)
    REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
  end

  # XPath by local name: each capitalized path step becomes *[local-name()='Step'].
  def find(node, path) = REXML::XPath.first(node, path.gsub(/\b([A-Z][A-Za-z]+)\b(?![('])/) { "*[local-name()='#{Regexp.last_match(1)}']" })

  def element(xml) = REXML::Document.new("<r xmlns='#{NAMESPACE}'>#{xml}</r>", ignore_whitespace_nodes: :all).root.elements.to_a.first

  # Adds a Building to the first Site, after its Buildings.
  def add_building(doc, xml) = find(doc, '//Site/Buildings').add_element(element(xml))

  def set_premises(node, inner)
    node.elements.delete(find(node, 'LinkedPremises')) while find(node, 'LinkedPremises')
    node.add_element(element("<LinkedPremises>#{inner}</LinkedPremises>"))
  end

  def building_link(id) = "<Building><LinkedBuildingID IDref='#{id}'/></Building>"

  def section_links(*ids) = "<Section>#{ids.map { |id| "<LinkedSectionID IDref='#{id}'/>" }.join}</Section>"

  def site_link(id) = "<Site><LinkedSiteID IDref='#{id}'/></Site>"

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

  def plan_for(results, systems, template = '90.1-2019', operation: 'create', building_type: nil, **options)
    matcher = instance_double(BOSS::HvacConfigurationMatcher, match: results)
    described_class.new(matcher:, building_type:).plan(systems, template, operation:, **options)
  end

  # HVACSystems HVAC-1 (with Delivery D-1 and OtherHVACSystem O-1) and HVAC-2, plus the given Measures.
  def two_systems(measures)
    doc = REXML::Document.new(<<~XML)
      <BuildingSync><Facilities><Facility ID="F-1">
        <Sites><Site ID="Site-1"><Buildings><Building ID="B-1"/></Buildings></Site></Sites>
        <Systems><HVACSystems>
          <HVACSystem ID="HVAC-1">
            <HeatingAndCoolingSystems><Deliveries><Delivery ID="D-1"/></Deliveries></HeatingAndCoolingSystems>
            <OtherHVACSystems><OtherHVACSystem ID="O-1"/></OtherHVACSystems>
          </HVACSystem>
          <HVACSystem ID="HVAC-2"/>
        </HVACSystems></Systems>
        <Measures>#{measures}</Measures>
      </Facility></Facilities></BuildingSync>
    XML
    REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
  end

  def measure(id, references) = "<Measure ID='#{id}'><TypeOfMeasure>#{references}</TypeOfMeasure></Measure>"

  # One matched PTAC in each of those HVACSystems.
  let(:two_ptacs) { [result.call, result.call(hvac_system_id: 'HVAC-2', group_key: [:delivery, 'D-2'])] }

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

    it 'converts a Building element, as boss.rb passes BuildingSyncReader#building_xml' do
      matcher = stub_matcher([result.call])
      building_element = REXML::XPath.first(hvac_systems.document, "//*[local-name()='Building']")
      described_class.new(matcher:).plan(hvac_systems, '90.1-2019', building: building_element)

      expect(matcher).to have_received(:match)
        .with(hvac_systems, building: an_instance_of(BOSS::PremisesScope::ModeledBuilding).and(have_attributes(id: 'B-1')), system_ids: nil)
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
    baseboard = result.call(measure: 'hvac_heating_with_terminal_cooling', configuration: 'Baseboard with PTAC',
                            measure_arguments: { 'heating_source' => 'electric_baseboard' })
    furnace = result.call(measure: 'hvac_heating_with_terminal_cooling', configuration: 'Furnace with PTAC',
                          measure_arguments: { 'heating_source' => 'central_gas_furnace' },
                          air_loop: { layout: :shared, delivery_ids: ['D-1'] })
    ventilation = result.call(measure: 'hvac_ventilation_only', configuration: 'Ventilation Only', group_key: [:other, 'O-1'])

    it 'plans the heating and cooling pair, then ventilation, then sizing' do
      plan = plan_for([ventilation, baseboard], hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:arguments][:topology_measure] || step[:measure_dir_name] }).to eq(
        ['hvac_heating_with_terminal_cooling', 'hvac_ventilation_only', 'apply_standard_hvac_sizing_and_efficiency']
      )
    end

    it 'falls back when the pair uses a central furnace, whose air loop already serves every zone' do
      plan = plan_for([ventilation, furnace], hvac_systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join).to include('Ventilation Only cannot be added to Furnace with PTAC: the furnace air loop already serves')
    end

    it 'falls back for the replace operation, which the pair does not support' do
      plan = plan_for([baseboard], hvac_systems, operation: 'replace')

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.join).to match(/Baseboard with PTAC \(not_mappable\).*operation 'replace' is not supported/)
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

  # Links that cover the modeled building count as the whole building.
  describe 'modeled building: topology' do
    include ModeledBuildingPlanBuilder

    modeled = ModeledBuildingPlanBuilder::MODELED

    it 'plans a PTAC on a Section that covers the building, beside an empty second Building' do
      doc = load_fixture
      add_building(doc, "<Building ID='B-2'/>")
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.first[:arguments][:zone_scope]).to eq('all_model_zones')
    end

    it 'merges two PTAC systems, one on the Building and one on the Section that covers it' do
      doc = load_fixture
      set_premises(find(doc, '//HVACSystem'), building_link(modeled))
      add_twin(doc, section_links('Section-office'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.size).to eq(2)
    end

    it 'plans a PTAC on a Site that holds only the modeled building' do
      doc = load_fixture
      set_premises(find(doc, '//HVACSystem'), site_link('Site-1'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
    end

    it 'reads a building link with a floor area as the whole building' do
      floor_area = '<FloorAreas><FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaValue>1000</FloorAreaValue></FloorArea></FloorAreas>'
      doc = load_fixture
      set_premises(find(doc, '//HVACSystem'),
                   "<Building><LinkedBuildingID IDref='#{modeled}'>#{floor_area}</LinkedBuildingID></Building>")
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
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

    it 'falls back when a system links the modeled building and another building' do
      doc = load_fixture
      add_building(doc, b2_full)
      set_premises(find(doc, '//HVACSystem'), building_link(modeled) + building_link('Building-2'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to match([a_string_including('links Building Building-2')])
    end

    it 'falls back when a system links a Site that holds two buildings' do
      doc = load_fixture
      add_building(doc, b2_full)
      set_premises(find(doc, '//HVACSystem'), site_link('Site-1'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to match([a_string_including('links Site Site-1, which holds 2 buildings')])
    end

    it 'names only the system that links another building when two systems merge' do
      doc = load_fixture
      add_building(doc, b2_full)
      set_premises(find(doc, '//HVACSystem'), building_link(modeled))
      add_twin(doc, section_links('Section-B2'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages).to match([a_string_including('(HVACSystem HVACSystem-2) links Section Section-B2')])
    end
  end

  describe 'exhaust air recovery' do
    rtu = lambda do |id = 'D-1'|
      result.call(measure: 'hvac_packaged_rooftop_heat_pump', configuration: 'RTU HP', group_key: [:delivery, id],
                  record_ids: [id, 'HS-1', 'CS-1'], air_loop: { layout: :per_zone, delivery_ids: [id] })
    end
    # A furnace and PTAC pair with two furnace deliveries. Only those are on the air loop.
    furnace_pair = result.call(measure: 'hvac_heating_with_terminal_cooling', configuration: 'Central furnace with cooling-only PTAC',
                               record_ids: ['D-H1', 'D-H2', 'D-C'], air_loop: { layout: :shared, delivery_ids: ['D-H1', 'D-H2'] },
                               measure_arguments: { 'heating_source' => 'central_gas_furnace' })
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

    it 'plans recovery for a furnace and PTAC pair when it links every furnace delivery, but not the PTAC delivery' do
      plan = plan_for([furnace_pair, recovery.call(['D-H1', 'D-H2'])], hvac_systems)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |step| step[:measure_dir_name] }.last(3)).to eq(
        ['apply_standard_hvac_sizing_and_efficiency', 'upgrade_hvac_exhaust_air_energy_or_heat_recovery', 'modify_existing_heat_recovery']
      )
    end

    # The matcher adds a policy note to every recovery match.
    def with_note(record)
      record.basis = :policy
      record.messages = ['ComStock recovery.']
      record
    end

    it 'notes that kitchen and dining zones get no recovery when each zone has its own packaged unit' do
      noted = with_note(recovery.call)
      plan = plan_for([rtu.call, noted], hvac_systems, building_type: 'PrimarySchool')

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.note_entries.first[:text]).to include('the PrimarySchool kitchen and dining zones have no audited recovery')
      expect(noted.messages).to eq(['ComStock recovery.'])
    end

    it 'adds no kitchen and dining note when one air loop serves every zone' do
      vav = result.call(measure: 'hvac_vav_hw_reheat', record_ids: ['D-1'], air_loop: { layout: :shared, delivery_ids: ['D-1'] })
      plan = plan_for([vav, with_note(recovery.call)], hvac_systems, building_type: 'PrimarySchool')

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.note_entries.first[:text]).not_to include('kitchen and dining')
    end

    it 'adds no kitchen and dining note for a building type without those zones' do
      plan = plan_for([rtu.call, with_note(recovery.call)], hvac_systems, building_type: 'MediumOffice')

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.note_entries.first[:text]).not_to include('kitchen and dining')
    end

    {
      'partial delivery coverage' => [-> { [rtu.call, rtu.call('D-2'), recovery.call] }, /does not serve deliveries D-2/],
      'zone equipment hosts' => [-> { [result.call(record_ids: ['D-1']), recovery.call] },
                                 /not supported with PTAC: it builds no air loop with outdoor air/],
      'a furnace pair whose second furnace delivery is unlinked' => [-> { [furnace_pair, recovery.call(['D-H1'])] },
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

    it 'keeps topology with a WARN note and no recovery steps for a restaurant ERV' do
      path = File.expand_path('../../files/v2.7.0/Example_ASHRAE_L2_Report_l200_erv.xml', __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      plan = described_class.new(building_type: 'RSD').plan(reader.get_hvac_systems_xml, reader.get_standard_template)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.map { |s| s[:measure_dir_name] }).not_to include('upgrade_hvac_exhaust_air_energy_or_heat_recovery',
                                                                         'modify_existing_heat_recovery')
      expect(plan.note_entries.map { |n| n.slice(:level, :basis, :applied) }).to eq([{ level: :warn, basis: :policy, applied: true }])
      expect(plan.note_entries.first[:text]).to include("excludes building type 'RSD'")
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
    include ModeledBuildingPlanBuilder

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

    it 'plans topology with a WARN note for a heating source that no delivery uses' do
      doc = load_fixture
      find(doc, '//HeatingSources').add_element(
        element("<HeatingSource ID='HS-Furnace'><HeatingSourceType><Furnace/></HeatingSourceType></HeatingSource>")
      )
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.note_entries.size).to eq(1)
      expect(plan.note_entries.first).to include(level: :warn, basis: :unused, applied: true)
      expect(plan.note_entries.first[:text]).to include('HS-Furnace is not referenced by any Delivery')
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

  describe 'ventilation premises from linked deliveries' do
    include ModeledBuildingPlanBuilder

    it 'plans a DOAS that links no premises on the Section its delivery serves' do
      doc = load_fixture('l200_pthp_doas.xml')
      find(doc, '//HVACSystem').delete_element(find(doc, '//HVACSystem/LinkedPremises'))
      set_premises(REXML::XPath.first(doc, "//*[@ID='Delivery-1']"), section_links('Section-office'))
      set_premises(REXML::XPath.first(doc, "//*[@ID='Delivery-V']"), section_links('Section-office'))
      plan = plan_as_boss(doc)

      expect(plan.status).to eq(:topology), plan.messages.join("\n")
      expect(plan.steps.filter_map { |step| step[:arguments][:topology_measure] }).to eq(['hvac_pthp', 'hvac_doas'])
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

  # The planner leaves out only whole HVACSystems, so a proposed record inside a planned one falls back.
  describe 'proposed records' do
    it 'falls back when a measure names an OtherHVACSystem of a planned HVACSystem, saying how to fix the file' do
      systems = two_systems(measure('M-1', '<AlternativeSystemReplacement IDref="O-1"/>'))
      plan = plan_for(two_ptacs, systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.steps).to eq([])
      expect(plan.messages.size).to eq(1)
      expect(plan.messages.first).to include('Proposed OtherHVACSystem O-1 (AlternativeSystemReplacement in M-1) is part of HVACSystem HVAC-1')
      expect(plan.messages.first).to end_with('put proposed records in their own HVACSystem.')
    end

    it 'lists every measure that names a Delivery of a planned HVACSystem' do
      systems = two_systems(measure('M-1', '<ExistingSystemAffected IDref="Other"/><ModifiedSystem IDref="D-1"/>') +
                            measure('M-2', '<AlternativeSystemAdded IDref="D-1"/>'))
      plan = plan_for(two_ptacs, systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.size).to eq(1)
      expect(plan.messages.first).to include('Proposed Delivery D-1 (ModifiedSystem in M-1; AlternativeSystemAdded in M-2)')
      expect(plan.messages.first).not_to include('modified in place')
    end

    it 'adds a hint when a measure modifies the existing record in place' do
      systems = two_systems(measure('M-1', '<ExistingSystemAffected IDref="O-1"/><ModifiedSystem IDref="O-1"/>'))
      plan = plan_for(two_ptacs, systems)

      expect(plan.status).to eq(:fallback)
      expect(plan.messages.first).to end_with('give the modified record its own ID as well.')
    end

    it 'ignores proposed records in an HVACSystem that is not planned' do
      systems = two_systems(measure('M-1', '<AlternativeSystemAdded IDref="O-1"/>'))

      expect(plan_for(two_ptacs, systems, include_system_ids: ['HVAC-2']).status).to eq(:topology)
      expect(plan_for(two_ptacs, systems, exclude_system_ids: ['HVAC-1']).status).to eq(:topology)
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

    it 'says why each system is excluded: the measure that proposes it, or include_system_ids' do
      systems = two_systems(measure('M-1', '<ModifiedSystem IDref="HVAC-2"/>'))
      plan_for(two_ptacs, systems, include_system_ids: ['HVAC-1'], exclude_system_ids: ['HVAC-2'])

      expect(lines).to include("I |\t- excluding proposed systems...",
                               "I |\t  excluded HVAC-2 (ModifiedSystem in M-1; not in include_system_ids)")
    end

    it 'names each excluded HVACSystem and why when none is left to plan, at INFO' do
      plan = plan_for([result.call], hvac_systems, exclude_system_ids: ['HVAC-1'])
      expect(plan.messages).to eq(['No HVACSystem left to plan: HVAC-1 (in exclude_system_ids).'])
      expect(lines).to include("I |\t  No HVACSystem left to plan: HVAC-1 (in exclude_system_ids).")

      second = result.call.tap { |r| r.hvac_system_id = 'HVAC-2' }
      plan = plan_for([result.call, second], hvac_systems, include_system_ids: [])
      expect(plan.messages).to eq(['No HVACSystem left to plan: HVAC-1 (not in include_system_ids), HVAC-2 (not in include_system_ids).'])
    end

    it 'names an excluded HVACSystem once when it has several records' do
      plan = plan_for([result.call, result.call(group_key: [:delivery, 'D-2'])], hvac_systems, exclude_system_ids: ['HVAC-1'])

      expect(plan.messages).to eq(['No HVACSystem left to plan: HVAC-1 (in exclude_system_ids).'])
    end

    it 'logs a proposed record in a planned HVACSystem at WARN, and stops before matching' do
      plan = plan_for(two_ptacs, two_systems(measure('M-1', '<AlternativeSystemAdded IDref="O-1"/>')))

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

    describe 'fallback level for an HVACSystem without deliveries' do
      def systems_with(system_xml)
        REXML::Document.new("<HVACSystems><HVACSystem ID='H-1'>#{system_xml}</HVACSystem></HVACSystems>").root
      end

      # Sources and plants are detailed records, so someone expected detailed HVAC.
      let(:detailed) do
        systems_with('<HeatingAndCoolingSystems><HeatingSources><HeatingSource ID="HS-1"/></HeatingSources></HeatingAndCoolingSystems>' \
                     '<Plants><HeatingPlants><HeatingPlant ID="HP-1"/></HeatingPlants></Plants>')
      end
      # A NoHeating placeholder records no equipment, so only the system type is known.
      let(:family_level) do
        systems_with('<HeatingAndCoolingSystems><HeatingSources><HeatingSource ID="HS-NH"><HeatingSourceType><NoHeating/>' \
                     '</HeatingSourceType></HeatingSource></HeatingSources></HeatingAndCoolingSystems>' \
                     '<PrincipalHVACSystemType>Packaged Terminal Air Conditioner</PrincipalHVACSystemType>')
      end

      it 'is WARN for sources and plants, naming the records' do
        plan = described_class.new.plan(detailed, '90.1-2019')

        expect(plan.messages.first).to start_with('H-1 (missing_input)').and end_with('add one that references them to select a topology.')
        expect(lines).to include("I |\t|\t- HS-1, HP-1 (H-1): no configuration (missing_input)", "W |\t  #{plan.messages.first}")
      end

      it 'is INFO for family-level data' do
        plan = described_class.new.plan(family_level, '90.1-2019')

        expect(plan.messages.first).to include('Only family-level data (Packaged Terminal Air Conditioner); detailed records are ' \
                                               'required to select a topology.')
        expect(lines).to include("I |\t  #{plan.messages.first}")
      end

      it 'is WARN for sources and plants with an unsupported template' do
        described_class.new.plan(detailed, 'ComStock 90.1-2019')

        expect(lines).to include(a_string_starting_with("W |\t  Template 'ComStock 90.1-2019' is not supported"))
      end

      it 'is INFO for family-level data with an unsupported template' do
        described_class.new.plan(family_level, 'ComStock 90.1-2019')

        expect(lines).to include(a_string_starting_with("I |\t  Template 'ComStock 90.1-2019' is not supported"))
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
