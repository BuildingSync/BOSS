# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'tempfile'
require 'BOSS/buildingsync_reader/buildingsync_reader'

def wrap_in_site(xml)
  <<~XML
    <BuildingSync>
      <Facilities>
        <Facility>
          <Sites>
            <Site>
              #{xml}
            </Site>
          </Sites>
        </Facility>
      </Facilities>
    </BuildingSync>
  XML
end

def wrap_in_systems(xml)
  <<~XML
    <BuildingSync>
      <Facilities>
        <Facility>
          <Sites>
            <Site>
            </Site>
          </Sites>
          <Systems>
            #{xml}
          </Systems>
        </Facility>
      </Facilities>
    </BuildingSync>
  XML
end

RSpec.describe 'BuildingSyncReader' do
  describe 'get_climate_zone should' do
    it "get from site" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <ClimateZoneType>
          <ASHRAE>
            <ClimateZone>3C</ClimateZone>
          </ASHRAE>
          <CaliforniaTitle24>
            <ClimateZone>Climate Zone 3</ClimateZone>
          </CaliforniaTitle24>
        </ClimateZoneType>
        <Buildings>
          <Building>
          </Building>
        </Buildings>
      XML

      # Action
      ashrae_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      ca_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, CA_TITLE24)
      ashrae_climate_zone = ashrae_buidingsync_reader.get_climate_zone
      ca_climate_zone = ca_buidingsync_reader.get_climate_zone

      # Assert
      expect(ashrae_climate_zone).to eq "ASHRAE 169-2013-3C"
      expect(ca_climate_zone).to eq "CEC T24-CEC3"
    end

    it "get from building" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
            <ClimateZoneType>
              <ASHRAE>
                <ClimateZone>3C</ClimateZone>
              </ASHRAE>
              <CaliforniaTitle24>
                <ClimateZone>Climate Zone 3</ClimateZone>
              </CaliforniaTitle24>
            </ClimateZoneType>
          </Building>
        </Buildings>
      XML

      # Action
      ashrae_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      ca_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, CA_TITLE24)
      ashrae_climate_zone = ashrae_buidingsync_reader.get_climate_zone
      ca_climate_zone = ca_buidingsync_reader.get_climate_zone

      # Assert
      expect(ashrae_climate_zone).to eq "ASHRAE 169-2013-3C"
      expect(ca_climate_zone).to eq "CEC T24-CEC3"
    end

    it "return nil" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
          </Building>
        </Buildings>
      XML

      # Action
      ashrae_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      ca_buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, CA_TITLE24)
      ashrae_climate_zone = ashrae_buidingsync_reader.get_climate_zone
      ca_climate_zone = ca_buidingsync_reader.get_climate_zone

      # Assert
      expect(ashrae_climate_zone).to eq nil
      expect(ca_climate_zone).to eq nil
    end
  end

  describe 'get_epw_file_path should' do
    it "expands an explicitly provided relative path" do
      Dir.mktmpdir do |directory|
        Dir.chdir(directory) do
          relative_epw_path = 'weather.epw'
          File.write(relative_epw_path, '')
          epw_path = File.expand_path(relative_epw_path)

          reader = BOSS::BuildingSyncReader.new(REXML::Document.new(wrap_in_site('')), relative_epw_path, ASHRAE90_1)

          expect(reader.get_epw_file_path).to eq epw_path
        end
      end
    end

    it "preserves an explicitly provided absolute path" do
      epw_path = File.expand_path('weather/example.epw')
      reader = BOSS::BuildingSyncReader.new(REXML::Document.new(wrap_in_site('')), epw_path, ASHRAE90_1)

      expect(reader.get_epw_file_path).to eq epw_path
    end

    it "get from city sate" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
            <Address>
              <City>San Francisco</City>
              <State>CA</State>
            </Address>
          </Building>
        </Buildings>
      XML

      # Action
      allow(BOSS::BCLWeatherFileDownloader).to receive(:download_weather_file_from_city_name).with("San Francisco", "CA").and_return(openstudio_weather_file_path)
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      epw_file_path = buidingsync_reader.get_epw_file_path

      # Assert
      expect(File.basename(epw_file_path)).to eq "USA_CA_San.Francisco.Intl.AP.724940_TMY3.epw"
    end

    it "get from climate zone" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
            <ClimateZoneType>
              <ASHRAE>
                <ClimateZone>3C</ClimateZone>
              </ASHRAE>
            </ClimateZoneType>
          </Building>
        </Buildings>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      epw_file_path = buidingsync_reader.get_epw_file_path

      # Assert
      expect(File.basename(epw_file_path)).to eq "USA_CA_San.Deigo-Brown.Field.Muni.AP.722904_TMY3.epw"
    end

    it "get from climate zones 7 and 8, which BuildingSync gives without a letter" do
      weather_files = {
        "7" => "USA_MN_International.Falls.Intl.AP.727470_TMY3.epw",
        "8" => "USA_AK_Fairbanks.Intl.AP.702610_TMY3.epw"
      }
      weather_files.each do |zone, weather_file|
        doc = REXML::Document.new wrap_in_site(<<~XML)
          <Buildings>
            <Building>
              <ClimateZoneType><ASHRAE><ClimateZone>#{zone}</ClimateZone></ASHRAE></ClimateZoneType>
            </Building>
          </Buildings>
        XML

        buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

        expect(buidingsync_reader.get_climate_zone).to eq "ASHRAE 169-2013-#{zone}A"
        expect(File.basename(buidingsync_reader.get_epw_file_path)).to eq weather_file
      end
    end

    it "return nil" do
    end
  end

  describe 'get_city_state should' do
    it "get from building" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
            <Address>
              <City>San Francisco</City>
              <State>CA</State>
            </Address>
          </Building>
        </Buildings>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      city, state = buidingsync_reader.get_city_state

      # Assert
      expect([city, state]).to eq ["San Francisco", "CA"]
    end

    it "get from site" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Address>
          <City>San Francisco</City>
          <State>CA</State>
        </Address>
        <Buildings>
          <Building>
          </Building>
        </Buildings>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      city, state = buidingsync_reader.get_city_state

      # Assert
      expect([city, state]).to eq ["San Francisco", "CA"]
    end

    it "return nil" do
      # Set Up
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
          </Building>
        </Buildings>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      city, state = buidingsync_reader.get_city_state

      # Assert
      expect([city, state]).to eq [nil, nil]
    end
  end

  describe 'get_building_type_and_bar_division_method should' do
    def reader_with_occupancy(occupancy_classification)
      doc = REXML::Document.new wrap_in_site(<<~XML)
        <Buildings>
          <Building>
            <OccupancyClassification>#{occupancy_classification}</OccupancyClassification>
            <FloorAreas>
              <FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaValue>10000</FloorAreaValue></FloorArea>
            </FloorAreas>
          </Building>
        </Buildings>
      XML
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    it "find the building type of a strip mall" do
      building_type, _bar_division_method = reader_with_occupancy("Retail-Strip mall").get_building_type_and_bar_division_method

      expect(building_type).to eq "RetailStripmall"
    end

    it "raise an error that names an OccupancyClassification BOSS doesn't support" do
      reader = reader_with_occupancy("Agricultural estate")

      expect { reader.get_building_type_and_bar_division_method }
        .to raise_error(BOSS::BaselineError, /no building type for OccupancyClassification 'Agricultural estate'. It supports: Retail,/)
    end

    it "only use names that BuildingSync and OpenStudio know" do
      schema = File.read(File.expand_path('../../schemas/BuildingSync-2.7.0.xsd', __dir__))
      openstudio_names = OpenstudioStandards::CreateTypical.get_building_types.map(&:to_s)
      building_types = JSON.parse(File.read(BUILDING_TYPES_BY_OCCUPANCY_CLASSIFICATION_PATH))

      building_types.each do |occupancy_classification, sizes|
        expect(schema).to include("<xs:enumeration value=\"#{occupancy_classification}\"/>")
        sizes.each do |size|
          expect(openstudio_names).to include(*size["standards_building_type"].values)
        end
      end
    end
  end

  describe 'get_total_floor_area should' do
    def floor_areas(gross)
      <<~XML
        <FloorAreas>
          <FloorArea>
            <FloorAreaType>Gross</FloorAreaType>
            <FloorAreaValue>#{gross}</FloorAreaValue>
          </FloorArea>
        </FloorAreas>
      XML
    end

    def site_with_building(site_xml, building_xml)
      wrap_in_site(<<~XML)
        #{site_xml}
        <Buildings>
          <Building>
            #{building_xml}
          </Building>
        </Buildings>
      XML
    end

    it "prefer building over site when both have floor area" do
      doc = REXML::Document.new site_with_building(floor_areas(20000), floor_areas(15000))
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(buidingsync_reader.get_total_floor_area).to eq 15000
    end

    it "get from building" do
      doc = REXML::Document.new site_with_building('', floor_areas(15000))
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(buidingsync_reader.get_total_floor_area).to eq 15000
    end

    it "fall back to site when building has no floor area" do
      doc = REXML::Document.new site_with_building(floor_areas(20000), '')
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(buidingsync_reader.get_total_floor_area).to eq 20000
    end

    it "get from site when building is missing" do
      doc = REXML::Document.new wrap_in_site(floor_areas(20000))
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(buidingsync_reader.get_total_floor_area).to eq 20000
    end
  end

  describe 'get_floor_above_grade should' do
  end

  describe 'get_floor_below_grade should' do
  end

  describe 'get_floor_below_grade should' do
  end

  describe 'get_built_year should' do
  end

  describe 'get_standard_template should' do
    def template_for(years)
      doc = REXML::Document.new wrap_in_site("<Buildings><Building>#{years}</Building></Buildings>")
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_standard_template
    end

    # the first and last year of each range
    {
      1979 => 'DOE Ref Pre-1980',
      1980 => 'DOE Ref 1980-2004', 2004 => 'DOE Ref 1980-2004',
      2005 => '90.1-2004', 2007 => '90.1-2004',
      2008 => '90.1-2007', 2010 => '90.1-2007',
      2011 => '90.1-2010', 2013 => '90.1-2010',
      2014 => '90.1-2013', 2016 => '90.1-2013',
      2017 => '90.1-2016', 2019 => '90.1-2016',
      2020 => '90.1-2019'
    }.each do |year, template|
      it "use #{template} for a building built in #{year}" do
        expect(template_for("<YearOfConstruction>#{year}</YearOfConstruction>")).to eq template
      end
    end

    it 'use the last major remodel year when there is one' do
      years = '<YearOfConstruction>1954</YearOfConstruction><YearOfLastMajorRemodel>2012</YearOfLastMajorRemodel>'

      expect(template_for(years)).to eq '90.1-2010'
    end
  end

  describe 'get_floor_to_floor_height should' do
  end

  describe 'get_aspect_ratio should' do
  end

  describe 'get_principal_HVAC_system_type should' do
    def principal_type(*types)
      systems = types.each_with_index.map do |type, i|
        principal = type ? "<PrincipalHVACSystemType>#{type}</PrincipalHVACSystemType>" : ''
        "<HVACSystem ID=\"HVACSystem-#{i + 1}\">#{principal}</HVACSystem>"
      end
      doc = REXML::Document.new wrap_in_systems("<HVACSystems>#{systems.join}</HVACSystems>")
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_principal_HVAC_system_type
    end

    it 'map the first principal type' do
      expect(principal_type(nil, 'Packaged Terminal Heat Pump', 'Packaged Rooftop Air Conditioner')).to eq 'PTHP'
    end

    it 'skip types that have no system_type choice, such as a DOAS listed first' do
      expect(principal_type('Dedicated Outdoor Air System', 'Packaged Terminal Heat Pump')).to eq 'PTHP'
      expect(principal_type('Ventilation Only', 'Chilled Beam', 'Other', 'Warm Air Furnace')).to eq 'Forced air furnace'
      expect(principal_type('Not a BuildingSync type', 'VRF Terminal Unit')).to eq 'VRF'
    end

    it 'return nil when no type has a system_type choice' do
      expect(principal_type('Dedicated Outdoor Air System')).to be_nil
      expect(principal_type(nil)).to be_nil
      expect(principal_type).to be_nil
    end
  end

  describe 'get_hvac_systems_xml should' do
    def reader_for(file_name)
      path = File.expand_path("../../files/v2.7.0/#{file_name}", __dir__)
      doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    it 'return the facility HVACSystems element' do
      hvac_systems = reader_for('example-smalloffice-level2.xml').get_hvac_systems_xml
      expect(hvac_systems.name).to eq 'HVACSystems'
      expect(hvac_systems.elements.to_a.map(&:name).uniq).to eq ['HVACSystem']
    end

    it 'return nil when the facility has no HVACSystems' do
      reader = BOSS::BuildingSyncReader.new(REXML::Document.new(wrap_in_site('')), nil, ASHRAE90_1)
      expect(reader.get_hvac_systems_xml).to be_nil
    end
  end

  describe 'building_xml should' do
    def parse(path) = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)

    it 'return the first Building element' do
      doc = parse(File.expand_path('../../files/v2.7.0/example-smalloffice-level2.xml', __dir__))
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      expect(reader.building_xml).to equal REXML::XPath.first(doc, "//*[local-name()='Building']")
    end

    it 'agree with PremisesScope.modeled_building on every v2.7.0 example' do
      require 'BOSS/premises_scope'
      paths = Dir.glob(File.expand_path('../../files/v2.7.0/**/*.xml', __dir__)).sort
                 .reject { |path| File.basename(path) == 'Example - Invalid Schema.xml' }
      expect(paths).not_to be_empty
      disagreeing = paths.reject do |path|
        doc = parse(path)
        BOSS::PremisesScope.modeled_building(doc)&.element.equal?(BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).building_xml)
      end
      expect(disagreeing).to eq []
    end
  end

  describe 'get_total_installed_power should' do
    def wrap_in_systems(xml)
      <<~XML
        <BuildingSync>
          <Facilities>
            <Facility>
              <Sites>
                <Site>
                </Site>
              </Sites>
              <Systems>
                #{xml}
              </Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML
    end

    it "sum InstalledPower" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <LightingSystems>
          <LightingSystem>
            <InstalledPower>2</InstalledPower>
          </LightingSystem>
          <LightingSystem>
            <InstalledPower>3</InstalledPower>
          </LightingSystem>
        </LightingSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_total_installed_power).to eq 5
    end

    it 'leave out outside lighting, even without InstalledPower' do
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <LightingSystems>
          <LightingSystem ID="Office">
            <InstalledPower>2</InstalledPower>
            <OutsideLighting>false</OutsideLighting>
          </LightingSystem>
          <LightingSystem ID="Parking">
            <InstalledPower>3</InstalledPower>
            <OutsideLighting>true</OutsideLighting>
          </LightingSystem>
          <LightingSystem ID="Facade">
            <OutsideLighting>true</OutsideLighting>
          </LightingSystem>
        </LightingSystems>
      XML

      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(reader.get_total_installed_power).to eq 2
    end

    it 'return nil when all lighting is outside' do
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <LightingSystems>
          <LightingSystem ID="Parking">
            <InstalledPower>3</InstalledPower>
            <OutsideLighting>true</OutsideLighting>
          </LightingSystem>
        </LightingSystems>
      XML

      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(reader.get_total_installed_power).to be_nil
    end

    it 'leave out lighting that serves only another building' do
      doc = REXML::Document.new(<<~XML)
        <BuildingSync>
          <Facilities>
            <Facility>
              <Sites>
                <Site>
                  <Buildings>
                    <Building ID="Building-1"/>
                    <Building ID="Building-2"/>
                  </Buildings>
                </Site>
              </Sites>
              <Systems>
                <LightingSystems>
                  <LightingSystem ID="Lighting-1">
                    <InstalledPower>2</InstalledPower>
                    <LinkedPremises><Building><LinkedBuildingID IDref="Building-1"/></Building></LinkedPremises>
                  </LightingSystem>
                  <LightingSystem ID="Lighting-2">
                    <InstalledPower>3</InstalledPower>
                    <LinkedPremises><Building><LinkedBuildingID IDref="Building-2"/></Building></LinkedPremises>
                  </LightingSystem>
                </LightingSystems>
              </Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML

      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(reader.get_total_installed_power).to eq 2
    end

    it "return nil if any LightingSystem has nil InstalledPower" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <LightingSystems>
          <LightingSystem>
            <InstalledPower>2</InstalledPower>
          </LightingSystem>
          <LightingSystem>
            <InstalledPower>3</InstalledPower>
          </LightingSystem>
          <LightingSystem>
          </LightingSystem>
        </LightingSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_total_installed_power).to eq nil
    end

    it "return nil if no LightingSystems" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems('')

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_total_installed_power).to eq nil
    end

    it "return nil if no InstalledPower" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <LightingSystems>
          <LightingSystem>
          </LightingSystem>
          <LightingSystem>
          </LightingSystem>
        </LightingSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_total_installed_power).to eq nil
    end
  end

  describe 'get_plug_load_density should' do
    it "add up plug loads with no LinkedPremises, which all cover the whole building" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <PlugLoads>
          <PlugLoad>
            <WeightedAverageLoad>2</WeightedAverageLoad>
          </PlugLoad>
          <PlugLoad>
            <WeightedAverageLoad>3</WeightedAverageLoad>
          </PlugLoad>
        </PlugLoads>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_plug_load_density).to eq 5
    end

    it "return nil if any plugload has nil WeightedAverageLoad" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <PlugLoads>
          <PlugLoad>
            <WeightedAverageLoad>2</WeightedAverageLoad>
          </PlugLoad>
          <PlugLoad>
            <WeightedAverageLoad>3</WeightedAverageLoad>
          </PlugLoad>
          <PlugLoad>
          </PlugLoad>
        </PlugLoads>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_plug_load_density).to eq nil
    end

    it "return nil if no plug loads" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems('')

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_plug_load_density).to eq nil
    end

    it "return nil if no WeightedAverageLoad" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <PlugLoads>
          <PlugLoad>
          </PlugLoad>
          <PlugLoad>
          </PlugLoad>
        </PlugLoads>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_plug_load_density).to eq nil
    end
  end

  describe 'get_plug_load_density with LinkedPremises should' do
    # A Building with two Sections and the given PlugLoads. Pass nil for an area to leave its FloorAreas out.
    def reader_with_sections(plug_loads, building_area: 4000, section_areas: { 'Section-A' => 1000, 'Section-B' => 3000 })
      floor_areas = lambda do |area|
        area.nil? ? '' : "<FloorAreas><FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaValue>#{area}</FloorAreaValue></FloorArea></FloorAreas>"
      end
      sections = section_areas.map { |id, area| "<Section ID=\"#{id}\">#{floor_areas.call(area)}</Section>" }.join
      doc = REXML::Document.new <<~XML
        <BuildingSync>
          <Facilities>
            <Facility ID="Facility-1">
              <Sites>
                <Site ID="Site-1">
                  <Buildings>
                    <Building ID="Building-1">
                      #{floor_areas.call(building_area)}
                      <Sections>#{sections}</Sections>
                    </Building>
                  </Buildings>
                </Site>
              </Sites>
              <Systems><PlugLoads>#{plug_loads}</PlugLoads></Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    def plug_load(id, load, premises = nil)
      linked = premises.nil? ? '' : "<LinkedPremises>#{premises}</LinkedPremises>"
      "<PlugLoad ID=\"#{id}\"><WeightedAverageLoad>#{load}</WeightedAverageLoad>#{linked}</PlugLoad>"
    end

    def section_link(*ids)
      "<Section>#{ids.map { |id| "<LinkedSectionID IDref=\"#{id}\"/>" }.join}</Section>"
    end

    building_link = '<Building><LinkedBuildingID IDref="Building-1"/></Building>'

    it 'use one PlugLoad linked to the building as the density, without dividing by floor area' do
      expect(reader_with_sections(plug_load('PlugLoad-1', 0.63, building_link)).get_plug_load_density).to eq 0.63
    end

    it 'use one PlugLoad linked to a Section as the density' do
      expect(reader_with_sections(plug_load('PlugLoad-1', 0.63, section_link('Section-B'))).get_plug_load_density).to eq 0.63
    end

    it 'add up PlugLoads on the same Section' do
      plug_loads = plug_load('PlugLoad-1', 0.5, section_link('Section-B')) + plug_load('PlugLoad-2', 0.25, section_link('Section-B'))
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 0.75
    end

    it 'weight PlugLoads on different Sections by their floor area' do
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      # (2 x 1000 + 1 x 3000) / 4000
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.25
    end

    it 'average over the Sections the PlugLoads cover, not the whole building' do
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      # the Sections are 4000 ft2, exactly half of the building
      reader = reader_with_sections(plug_loads, building_area: 8000)
      expect(reader.get_plug_load_density).to eq 1.25
    end

    it 'use the largest area when PlugLoads give different areas for the same Section' do
      small_link = "<Section><LinkedSectionID IDref=\"Section-B\">#{gross(300)}</LinkedSectionID></Section>"
      plug_loads = plug_load('PlugLoad-1', 1, section_link('Section-B')) + plug_load('PlugLoad-2', 2, small_link)
      # Section-B is 3000 of the building's 4000 ft2, so PlugLoad-1 covers enough of it
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 3
    end

    it 'return nil, with a warning, when the PlugLoads cover less than half of the building' do
      # Section-A is 1000 of the building's 4000 ft2
      server_room = plug_load('PlugLoad-A', 20, section_link('Section-A'))
      expect(BOSS.BOSS_logger).to receive(:warn).with(/plug loads cover only 1000 of the building's 4000 ft2/)
      expect(reader_with_sections(server_room).get_plug_load_density).to be_nil

      # Section-A and Section-B are 4000 of the building's 10000 ft2
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      expect(BOSS.BOSS_logger).to receive(:warn).with(/plug loads cover only 4000 of the building's 10000 ft2/)
      expect(reader_with_sections(plug_loads, building_area: 10000).get_plug_load_density).to be_nil
    end

    it 'count a PlugLoad linked to several Sections over all of them' do
      plug_loads = plug_load('PlugLoad-AB', 1, section_link('Section-A', 'Section-B')) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
      # (1 x 4000 + 2 x 1000) / 4000
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.5
    end

    it 'spread a Section PlugLoad over the building when another PlugLoad covers the whole building' do
      plug_loads = plug_load('PlugLoad-1', 0.5, building_link) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
      # (0.5 x 4000 + 2 x 1000) / 4000
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.0
    end

    it 'treat a PlugLoad with no LinkedPremises as covering the whole building' do
      plug_loads = plug_load('PlugLoad-1', 0.5) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.0
    end

    it 'return nil when a Section it needs has no floor area' do
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      reader = reader_with_sections(plug_loads, section_areas: { 'Section-A' => 1000, 'Section-B' => nil })
      expect(reader.get_plug_load_density).to be_nil
    end

    it 'not need a floor area when every PlugLoad covers the same premises' do
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-A2', 1, section_link('Section-A'))
      reader = reader_with_sections(plug_loads, section_areas: { 'Section-A' => nil, 'Section-B' => nil })
      expect(reader.get_plug_load_density).to eq 3
    end

    # A Site holding the given Buildings XML, with the given PlugLoads
    def reader_for(buildings, plug_loads)
      doc = REXML::Document.new <<~XML
        <BuildingSync>
          <Facilities>
            <Facility ID="Facility-1">
              <Sites><Site ID="Site-1"><Buildings>#{buildings}</Buildings></Site></Sites>
              <Systems><PlugLoads>#{plug_loads}</PlugLoads></Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    def gross(area)
      "<FloorAreas><FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaValue>#{area}</FloorAreaValue></FloorArea></FloorAreas>"
    end

    it 'treat a Site or Facility link as the whole building' do
      ['<Site><LinkedSiteID IDref="Site-1"/></Site>', '<Facility><LinkedFacilityID IDref="Facility-1"/></Facility>'].each do |link|
        plug_loads = plug_load('PlugLoad-1', 0.5, link) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
        expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.0
      end
    end

    it 'treat a PlugLoad linked to the Building and a Section as covering the whole building' do
      plug_loads = plug_load('PlugLoad-1', 0.5, building_link + section_link('Section-A')) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 1.0
    end

    it 'return nil when the building area it needs is missing' do
      plug_loads = plug_load('PlugLoad-1', 0.5, building_link) + plug_load('PlugLoad-A', 2, section_link('Section-A'))
      expect(reader_with_sections(plug_loads, building_area: nil).get_plug_load_density).to be_nil
    end

    it 'add up PlugLoads whose links list the same Sections in another order' do
      plug_loads = plug_load('PlugLoad-1', 1, section_link('Section-B', 'Section-A')) + plug_load('PlugLoad-2', 2, section_link('Section-A', 'Section-B'))
      reader = reader_with_sections(plug_loads, section_areas: { 'Section-A' => nil, 'Section-B' => nil })
      expect(reader.get_plug_load_density).to eq 3
    end

    it 'treat a Section whose SectionType is Whole building as the whole building' do
      buildings = <<~XML
        <Building ID="Building-1">#{gross(10000)}<Sections>
          <Section ID="Section-WB"><SectionType>Whole building</SectionType>#{gross(10000)}</Section>
          <Section ID="Section-Office"><SectionType>Space function</SectionType>#{gross(6000)}</Section>
        </Sections></Building>
      XML
      plug_loads = plug_load('PlugLoad-1', 1.0, section_link('Section-WB')) + plug_load('PlugLoad-2', 0.5, section_link('Section-Office'))
      # (1.0 x 10000 + 0.5 x 6000) / 10000
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to be_within(1e-9).of(1.3)
    end

    it 'count a Space inside a covered Section once in the covered area' do
      buildings = <<~XML
        <Building ID="Building-1">#{gross(1500)}<Sections>
          <Section ID="Section-A">#{gross(1000)}<ThermalZones><ThermalZone ID="TZ-1"><Spaces>
            <Space ID="Space-1">#{gross(200)}</Space>
          </Spaces></ThermalZone></ThermalZones></Section>
        </Sections></Building>
      XML
      plug_loads = plug_load('PlugLoad-A', 1, section_link('Section-A')) +
                   plug_load('PlugLoad-S', 5, '<Space><LinkedSpaceID IDref="Space-1"/></Space>')
      # (1 x 1000 + 5 x 200) / 1000
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to eq 2.0
    end

    it 'weight ThermalZones by the floor area of their Spaces' do
      zone = ->(id, space, area) { "<ThermalZone ID=\"#{id}\"><Spaces><Space ID=\"#{space}\">#{gross(area)}</Space></Spaces></ThermalZone>" }
      buildings = <<~XML
        <Building ID="Building-1">#{gross(4000)}<Sections><Section ID="Section-A"><ThermalZones>
          #{zone.call('TZ-1', 'Space-1', 1000)}#{zone.call('TZ-2', 'Space-2', 3000)}
        </ThermalZones></Section></Sections></Building>
      XML
      tz_link = ->(id) { "<ThermalZone><LinkedThermalZoneID IDref=\"#{id}\"/></ThermalZone>" }
      plug_loads = plug_load('PlugLoad-1', 2, tz_link.call('TZ-1')) + plug_load('PlugLoad-2', 1, tz_link.call('TZ-2'))
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to eq 1.25
    end

    it 'use the FloorAreas on a link as that premises floor area' do
      link = ->(id, area) { "<Section><LinkedSectionID IDref=\"#{id}\">#{gross(area)}</LinkedSectionID></Section>" }
      plug_loads = plug_load('PlugLoad-A', 2, link.call('Section-A', 1000)) + plug_load('PlugLoad-B', 1, link.call('Section-B', 3000))
      reader = reader_with_sections(plug_loads, section_areas: { 'Section-A' => nil, 'Section-B' => nil })
      expect(reader.get_plug_load_density).to eq 1.25
    end

    it 'skip a FloorArea given only as a percentage instead of failing' do
      buildings = <<~XML
        <Building ID="Building-1">#{gross(4000)}<Sections>
          <Section ID="Section-A"><FloorAreas>
            <FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaValue>1000</FloorAreaValue></FloorArea>
            <FloorArea><FloorAreaType>Common</FloorAreaType><FloorAreaPercentage>100</FloorAreaPercentage></FloorArea>
          </FloorAreas></Section>
          <Section ID="Section-B"><FloorAreas>
            <FloorArea><FloorAreaType>Gross</FloorAreaType><FloorAreaPercentage>75</FloorAreaPercentage></FloorArea>
          </FloorAreas></Section>
        </Sections></Building>
      XML
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-1', 0.5, building_link)
      # (2 x 1000 + 0.5 x 4000) / 4000
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to eq 1.0
      plug_loads = plug_load('PlugLoad-A', 2, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to be_nil
    end

    it 'leave out PlugLoads that serve only another Building' do
      buildings = <<~XML
        <Building ID="Building-1">#{gross(4000)}<Sections><Section ID="Section-A">#{gross(1000)}</Section></Sections></Building>
        <Building ID="Building-2">#{gross(6000)}<Sections><Section ID="Section-X">#{gross(6000)}</Section></Sections></Building>
      XML
      other_building = '<Building><LinkedBuildingID IDref="Building-2"/></Building>'
      plug_loads = plug_load('PlugLoad-1', 1, building_link) + plug_load('PlugLoad-2', 5, other_building) +
                   plug_load('PlugLoad-X', 7, section_link('Section-X'))
      expect(reader_for(buildings, plug_loads).get_plug_load_density).to eq 1
      expect(reader_for(buildings, plug_load('PlugLoad-2', 5, other_building)).get_plug_load_density).to be_nil
    end

    it 'read a WeightedAverageLoad with a comment before the value' do
      plug_loads = "<PlugLoad ID=\"PlugLoad-1\"><WeightedAverageLoad>\n  <!-- W/ft2 -->\n  0.63\n</WeightedAverageLoad></PlugLoad>"
      expect(reader_with_sections(plug_loads).get_plug_load_density).to eq 0.63
    end

    it 'return nil when a WeightedAverageLoad is not a number' do
      plug_loads = plug_load('PlugLoad-1', 'n/a') + plug_load('PlugLoad-2', 1)
      expect(reader_with_sections(plug_loads).get_plug_load_density).to be_nil
    end

    it 'warn about each PlugLoad above 10 W/ft2 when there are several' do
      plug_loads = plug_load('PlugLoad-A', 1500, section_link('Section-A')) + plug_load('PlugLoad-B', 1, section_link('Section-B'))
      expect(BOSS.BOSS_logger).to receive(:warn).with(/PlugLoad-A has WeightedAverageLoad 1500.0 W\/ft2/)
      reader_with_sections(plug_loads, section_areas: { 'Section-A' => 2, 'Section-B' => 99998 }).get_plug_load_density
    end

    {
      'example-smalloffice-level1.xml' => 0.63,
      'L100_Pre-Simulation-1.0.0.xml' => 0.625,
      'all_measures_applied_example.xml' => 1.0
    }.each do |file, density|
      it "give #{density} W/ft2 for #{file}" do
        doc = File.open(File.expand_path(File.join('../../files/v2.7.0', file), __dir__)) { |f| REXML::Document.new(f) }
        expect(BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_plug_load_density).to be_within(1e-9).of(density)
      end
    end
  end

  describe 'proposed systems in baseline lookups should' do
    # Facility with LightingSystems and PlugLoads, and one measure that names `proposed` as its
    # replacement (or `kind`) and `existing` as the system it replaces (or affects).
    def reader_with_measure(systems, kind: 'AlternativeSystemReplacement', proposed: [], existing: [], existing_kind: 'ExistingSystemReplaced',
                            status: nil)
      refs = existing.map { |id| "<#{existing_kind} IDref=\"#{id}\"/>" } + proposed.map { |id| "<#{kind} IDref=\"#{id}\"/>" }
      status_xml = status ? "<ImplementationStatus>#{status}</ImplementationStatus>" : ''
      doc = REXML::Document.new <<~XML
        <BuildingSync>
          <Facilities>
            <Facility>
              <Sites><Site/></Sites>
              <Systems>#{systems}</Systems>
              <Measures>
                <Measure ID="Measure-1">
                  <TypeOfMeasure><Replacements><Replacement>#{refs.join}</Replacement></Replacements></TypeOfMeasure>
                  #{status_xml}
                </Measure>
              </Measures>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    lighting = <<~XML
      <LightingSystems>
        <LightingSystem ID="LightingSystem-1"><InstalledPower>2</InstalledPower></LightingSystem>
        <LightingSystem ID="LightingSystem-new"><InstalledPower>3</InstalledPower></LightingSystem>
      </LightingSystems>
      <PlugLoads>
        <PlugLoad ID="PlugLoad-1"><WeightedAverageLoad>4</WeightedAverageLoad></PlugLoad>
        <PlugLoad ID="PlugLoad-new"><WeightedAverageLoad>1</WeightedAverageLoad></PlugLoad>
      </PlugLoads>
    XML

    it 'leave out a LightingSystem or PlugLoad that a measure names as its replacement' do
      reader = reader_with_measure(lighting, proposed: ['LightingSystem-new', 'PlugLoad-new'], existing: ['LightingSystem-1', 'PlugLoad-1'])
      expect(reader.get_proposed_system_ids).to eq ['LightingSystem-new', 'PlugLoad-new']
      expect(reader.get_total_installed_power).to eq 2
      expect(reader.get_plug_load_density).to eq 4
    end

    it 'leave out modified and added systems' do
      expect(reader_with_measure(lighting, kind: 'ModifiedSystem', proposed: ['LightingSystem-new']).get_total_installed_power).to eq 2
      expect(reader_with_measure(lighting, kind: 'AlternativeSystemAdded', proposed: ['PlugLoad-new']).get_plug_load_density).to eq 4
    end

    it 'keep a system that the same measure also names as existing, such as one modified in place' do
      reader = reader_with_measure(lighting, kind: 'ModifiedSystem', proposed: ['LightingSystem-1'], existing: ['LightingSystem-1'],
                                             existing_kind: 'ExistingSystemAffected')
      expect(reader.get_proposed_system_ids).to eq []
      expect(reader.get_total_installed_power).to eq 5
    end

    it 'leave out proposed windows' do
      windows = <<~XML
        <FenestrationSystems>
          <FenestrationSystem ID="Window-new">
            <FenestrationType><Window/></FenestrationType>
            <FenestrationUFactor>0.3</FenestrationUFactor>
            <SolarHeatGainCoefficient>0.4</SolarHeatGainCoefficient>
            <VisibleTransmittance>0.6</VisibleTransmittance>
          </FenestrationSystem>
          <FenestrationSystem ID="Window-1">
            <FenestrationType><Window/></FenestrationType>
            <FenestrationUFactor>1.2</FenestrationUFactor>
            <SolarHeatGainCoefficient>0.4</SolarHeatGainCoefficient>
            <VisibleTransmittance>0.6</VisibleTransmittance>
          </FenestrationSystem>
        </FenestrationSystems>
      XML

      _name, u_factor = reader_with_measure(windows, proposed: ['Window-new'], existing: ['Window-1']).get_window_data

      expect(u_factor).to eq '1.2'
    end

    it 'not skip the step because a proposed system has no InstalledPower' do
      systems = <<~XML
        <LightingSystems>
          <LightingSystem ID="LightingSystem-1"><InstalledPower>2</InstalledPower></LightingSystem>
          <LightingSystem ID="LightingSystem-new"/>
        </LightingSystems>
      XML
      expect(reader_with_measure(systems, proposed: ['LightingSystem-new']).get_total_installed_power).to eq 2
      expect(reader_with_measure(systems).get_total_installed_power).to be_nil
    end

    it 'count the systems of a measure that is already installed' do
      ['Completed', 'MV', 'Verified'].each do |status|
        reader = reader_with_measure(lighting, proposed: ['LightingSystem-new'], existing: ['LightingSystem-1'], status:)
        expect(reader.get_proposed_system_ids).to eq []
      end
      reader = reader_with_measure(lighting, proposed: ['LightingSystem-new'], existing: ['LightingSystem-1'], status: 'Proposed')
      expect(reader.get_total_installed_power).to eq 2
    end

    it 'return nil when every system is proposed' do
      reader = reader_with_measure(lighting, proposed: ['LightingSystem-1', 'LightingSystem-new', 'PlugLoad-1', 'PlugLoad-new'])
      expect(reader.get_total_installed_power).to be_nil
      expect(reader.get_plug_load_density).to be_nil
    end

    it 'count every system when no measure names one' do
      reader = reader_with_measure(lighting)
      expect(reader.get_proposed_system_ids).to eq []
      expect(reader.get_total_installed_power).to eq 5
      expect(reader.get_plug_load_density).to eq 5
    end
  end

  describe 'get_air_infiltration_value should' do
    # a reader for a building with two Sections and the given AirInfiltrationSystems
    def reader_with(infiltration_systems)
      doc = REXML::Document.new <<~XML
        <BuildingSync>
          <Facilities>
            <Facility>
              <Sites>
                <Site>
                  <Buildings>
                    <Building ID="Building-1">
                      <Sections>
                        <Section ID="Section-Whole"><SectionType>Whole building</SectionType></Section>
                        <Section ID="Section-Office"><SectionType>Space function</SectionType></Section>
                      </Sections>
                    </Building>
                  </Buildings>
                </Site>
              </Sites>
              <Systems>
                <AirInfiltrationSystems>
                  #{infiltration_systems}
                </AirInfiltrationSystems>
              </Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML
      BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
    end

    # one AirInfiltrationSystem, linked to the given Section
    def infiltration(id, value, units, section = 'Section-Whole')
      <<~XML
        <AirInfiltrationSystem ID="#{id}">
          <AirInfiltrationValue>#{value}</AirInfiltrationValue>
          <AirInfiltrationValueUnits>#{units}</AirInfiltrationValueUnits>
          <LinkedPremises><Section><LinkedSectionID IDref="#{section}"/></Section></LinkedPremises>
        </AirInfiltrationSystem>
      XML
    end

    it 'read an ACHnatural value' do
      reader = reader_with(infiltration('Inf-1', '0.151', 'ACHnatural'))

      expect(reader.get_air_infiltration_value).to eq ['ACH_natural', 0.151]
    end

    it 'read an ACH50 value' do
      reader = reader_with(infiltration('Inf-1', '4.0', 'ACH50'))

      expect(reader.get_air_infiltration_value).to eq ['ACH50', 4.0]
    end

    it 'return nil when the value is empty, 0 or not a number' do
      empty = reader_with(infiltration('Inf-1', '', 'ACH50'))
      zero = reader_with(infiltration('Inf-1', '0', 'ACH50'))
      text = reader_with(infiltration('Inf-1', 'abc', 'ACH50'))

      expect(empty.get_air_infiltration_value).to eq [nil, nil]
      expect(zero.get_air_infiltration_value).to eq [nil, nil]
      expect(text.get_air_infiltration_value).to eq [nil, nil]
    end

    it 'warn and return nil when the units are not ACH50 or ACHnatural' do
      reader = reader_with(infiltration('Inf-1', '900', 'CFM50'))

      expect(BOSS.BOSS_logger).to receive(:warn).with(/infiltration from the file is not used/)
      expect(reader.get_air_infiltration_value).to eq [nil, nil]
    end

    it 'use the whole-building record, not one for a single Section' do
      office = infiltration('Inf-Office', '0.3', 'ACHnatural', 'Section-Office')
      whole = infiltration('Inf-Whole', '0.2', 'ACHnatural', 'Section-Whole')
      reader = reader_with(office + whole)

      expect(BOSS.BOSS_logger).to receive(:warn).with(/Inf-Office does not cover the whole modeled building/)
      expect(reader.get_air_infiltration_value).to eq ['ACH_natural', 0.2]
    end

    it 'warn and use the first record when two cover the whole building' do
      first = infiltration('Inf-1', '4.0', 'ACH50')
      second = infiltration('Inf-2', '0.2', 'ACHnatural')
      reader = reader_with(first + second)

      expect(BOSS.BOSS_logger).to receive(:warn).with(/using the first, Inf-1/)
      expect(reader.get_air_infiltration_value).to eq ['ACH50', 4.0]
    end
  end

  describe 'get_window_data should' do
      good_window = <<~XML
        <FenestrationSystem ID='1' xmlns:auc=\"http://buildingsync.net/schemas/bedes-auc/2019\">
          <FenestrationType>
            <Window/>
          </FenestrationType>
          <FenestrationFrameMaterial>Aluminum no thermal break</FenestrationFrameMaterial>
          <FenestrationOperation>false</FenestrationOperation>
          <TightnessFitCondition>Average</TightnessFitCondition>
          <GlassType>Clear uncoated</GlassType>
          <FenestrationGlassLayers>Single pane</FenestrationGlassLayers>
          <SolarHeatGainCoefficient>0.391000</SolarHeatGainCoefficient>
          <VisibleTransmittance>0.391000</VisibleTransmittance>
          <FenestrationUFactor>3.241000</FenestrationUFactor>
        </FenestrationSystem>
      XML
      invalid_window = <<~XML
        <FenestrationSystem ID='2' xmlns:auc=\"http://buildingsync.net/schemas/bedes-auc/2019\">
          <FenestrationType>
            <Window/>
          </FenestrationType>
          <FenestrationFrameMaterial>Fiberglass</FenestrationFrameMaterial>
          <FenestrationOperation>false</FenestrationOperation>
          <TightnessFitCondition>Average</TightnessFitCondition>
          <GlassType>Clear uncoated</GlassType>
          <FenestrationGlassLayers>Single pane</FenestrationGlassLayers>
          <VisibleTransmittance>0.391000</VisibleTransmittance>
          <FenestrationUFactor>3.241000</FenestrationUFactor>
        </FenestrationSystem>
      XML
      door = <<~XML
        <FenestrationSystem ID=\"FenestrationSystemType-45021100\">
          <FenestrationType>
            <Door>
              <ExteriorDoorType>Uninsulated metal</ExteriorDoorType>
            </Door>
          </FenestrationType>
        </FenestrationSystem>
      XML

    it "work in happy case" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <FenestrationSystems>
          #{good_window}
        </FenestrationSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance = buidingsync_reader.get_window_data

      # Assertion
      expect(window_pane_type).to eq "Single - No LowE - Clear - Aluminum"
      expect(fenestration_u_factor).to eq "3.241000"
      expect(solar_heat_gain_coefficient).to eq "0.391000"
      expect(visible_transmittance).to eq "0.391000"
    end

    it "ignore doors and skylights" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <FenestrationSystems>
          #{door}
          #{good_window}
        </FenestrationSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance = buidingsync_reader.get_window_data

      # Assertion
      expect(window_pane_type).to eq "Single - No LowE - Clear - Aluminum"
      expect(fenestration_u_factor).to eq "3.241000"
      expect(solar_heat_gain_coefficient).to eq "0.391000"
      expect(visible_transmittance).to eq "0.391000"
    end

    it "work if first window is invalid but second isnt" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <FenestrationSystems>
          #{invalid_window}
          #{good_window}
        </FenestrationSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance = buidingsync_reader.get_window_data

      # Assertion
      expect(window_pane_type).to eq "Single - No LowE - Clear - Aluminum"
      expect(fenestration_u_factor).to eq "3.241000"
      expect(solar_heat_gain_coefficient).to eq "0.391000"
      expect(visible_transmittance).to eq "0.391000"
    end

    it 'use a window with any frame, or with no frame, glass or layers given' do
      vinyl_window = good_window.sub('Aluminum no thermal break', 'Vinyl')
      doc = REXML::Document.new wrap_in_systems("<FenestrationSystems>#{vinyl_window}</FenestrationSystems>")
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      expect(reader.get_window_data).to eq ['Single - No LowE - Clear - Wood', '3.241000', '0.391000', '0.391000']

      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <FenestrationSystems>
          <FenestrationSystem ID="Window-1">
            <FenestrationType><Window/></FenestrationType>
            <FenestrationUFactor>0.5</FenestrationUFactor>
            <SolarHeatGainCoefficient>0.4</SolarHeatGainCoefficient>
            <VisibleTransmittance>0.6</VisibleTransmittance>
          </FenestrationSystem>
        </FenestrationSystems>
      XML
      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      expect(reader.get_window_data).to eq ['Double - No LowE - Clear - Aluminum', '0.5', '0.4', '0.6']
    end

    it 'use 1 / R-value when there is no U-factor' do
      r_value_window = good_window.sub('<FenestrationUFactor>3.241000</FenestrationUFactor>', '<FenestrationRValue>2</FenestrationRValue>')
      doc = REXML::Document.new wrap_in_systems("<FenestrationSystems>#{r_value_window}</FenestrationSystems>")

      _name, u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_window_data

      expect(u_factor).to eq '0.5'
    end

    it 'skip a window without a U-factor, SHGC or VT' do
      ['FenestrationUFactor', 'SolarHeatGainCoefficient', 'VisibleTransmittance'].each do |name|
        incomplete_window = good_window.sub(/<#{name}>.*<\/#{name}>/, '')
        doc = REXML::Document.new wrap_in_systems("<FenestrationSystems>#{incomplete_window}</FenestrationSystems>")

        expect(BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_window_data).to be_nil
      end
    end

    it 'leave out a window that serves only another building' do
      linked = '<LinkedPremises><Building><LinkedBuildingID IDref="Building-2"/></Building></LinkedPremises></FenestrationSystem>'
      other_window = good_window.sub('</FenestrationSystem>', linked)
      doc = REXML::Document.new(<<~XML)
        <BuildingSync>
          <Facilities>
            <Facility>
              <Sites>
                <Site>
                  <Buildings>
                    <Building ID="Building-1"/>
                    <Building ID="Building-2"/>
                  </Buildings>
                </Site>
              </Sites>
              <Systems>
                <FenestrationSystems>#{other_window}</FenestrationSystems>
              </Systems>
            </Facility>
          </Facilities>
        </BuildingSync>
      XML

      expect(BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_window_data).to be_nil
    end

    it 'skip a window whose SHGC is a percentage' do
      percent_window = good_window.sub('<SolarHeatGainCoefficient>0.391000', '<SolarHeatGainCoefficient>39.1')
      doc = REXML::Document.new wrap_in_systems("<FenestrationSystems>#{percent_window}</FenestrationSystems>")

      reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      expect(reader.get_window_data).to be_nil
    end

    it 'give every kind of window a name that replace_baseline_windows accepts' do
      accepted_names = [
        'Single - No LowE - Clear - Aluminum',
        'Single - No LowE - Clear - Wood',
        'Single - No LowE - Tinted/Reflective - Aluminum',
        'Single - No LowE - Tinted/Reflective - Wood',
        'Double - LowE - Clear - Aluminum',
        'Double - LowE - Clear - Thermally Broken Aluminum',
        'Double - LowE - Tinted/Reflective - Aluminum',
        'Double - LowE - Tinted/Reflective - Thermally Broken Aluminum',
        'Double - No LowE - Clear - Aluminum',
        'Double - No LowE - Tinted/Reflective - Aluminum',
        'Triple - LowE - Clear - Thermally Broken Aluminum',
        'Triple - LowE - Tinted/Reflective - Thermally Broken Aluminum'
      ]
      maps = BuildingSyncToOSSystemMaps
      all_layers = maps.get_glass_layers_map.values + [nil]
      all_glass = maps.get_glass_type_map.values + [nil]
      all_frames = maps.get_frame_material_map.values + [nil]

      all_layers.each do |layers|
        all_glass.each do |glass|
          all_frames.each do |frame|
            expect(accepted_names).to include(maps.get_window_pane_type(layers, glass, frame))
          end
        end
      end
    end

    it "return nil if there are no windows" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems("")

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance = buidingsync_reader.get_window_data

      # Assertion
      expect(window_pane_type).to eq nil
    end

    # warn not error
    it "return nil if all windows are invalid" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems(<<~XML)
        <FenestrationSystems>
          #{invalid_window}
        </FenestrationSystems>
      XML

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance = buidingsync_reader.get_window_data

      # Assertion
      expect(window_pane_type).to eq nil
    end
  end

  describe 'get_roof_target_r_value_and_u_factor should' do
    def _wrap_doc(sections, roof_systems)
      <<~XML
      <BuildingSync>
        <Facilities>
          <Facility>
            <Sites>
              <Site>
                <Buildings>
                  <Building>
                    <Sections>
                      #{sections.join("")}
                    </Sections>
                  </Building>
                </Buildings>
              </Site>
            </Sites>
            <Systems>
              <RoofSystems>
                #{roof_systems.join("")}
              </RoofSystems>
            </Systems>
          </Facility>
        </Facilities>
      </BuildingSync>
      XML
    end


    def _build_section(type, roofs)
      return <<~XML
        <Section>
          <SectionType>#{type}</SectionType>
          <Roofs>
            #{roofs.join()}
          </Roofs>
        </Section>
      XML
    end

    roof_1 = <<~XML
      <Roof>
        <RoofID IDref="Roof1">
          <RoofArea>100</RoofArea>
        </RoofID>
      </Roof>
    XML

    roof_2 = <<~XML
      <Roof>
        <RoofID IDref="Roof2">
          <RoofArea>300</RoofArea>
        </RoofID>
      </Roof>
    XML

    roof_with_area = <<~XML
      <Roof>
        <RoofID IDref="Roof2">
        </RoofID>
      </Roof>
    XML

    roof_system_1 = <<~XML
      <RoofSystem ID="Roof1">
          <RoofRValue>10</RoofRValue>
      </RoofSystem>
    XML

    roof_system_2 = <<~XML
      <RoofSystem ID="Roof2">
          <RoofRValue>5</RoofRValue>
      </RoofSystem>
    XML



    it "works with single roof" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1])],
        [roof_system_1]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq 10 * 0.176110
      expect(u_factor).to eq nil
    end

    it "works with two roofs" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2])],
        [roof_system_1, roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      # 400 ft2 / (100 / R-10 + 300 / R-5) = R-5.71
      expect(r_value).to eq 400 / 70.0 * 0.176110
      expect(u_factor).to eq nil
    end

    it "works with two sections" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1]), _build_section("tower", [roof_2])],
        [roof_system_1, roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      # 400 ft2 / (100 / R-10 + 300 / R-5) = R-5.71
      expect(r_value).to eq 400 / 70.0 * 0.176110
      expect(u_factor).to eq nil
    end

    it "averages U-factors by area" do
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2])],
        ['<RoofSystem ID="Roof1"><RoofUFactor>0.1</RoofUFactor></RoofSystem>',
         '<RoofSystem ID="Roof2"><RoofUFactor>0.2</RoofUFactor></RoofSystem>']
      )

      _r_value, u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      # (100 * 0.1 + 300 * 0.2) / 400 = 0.175
      expect(u_factor).to be_within(0.0001).of(0.175 * 5.678263)
    end

    it "ignores a roof system that no section uses, even with an R-value of 0" do
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1])],
        [roof_system_1, '<RoofSystem ID="Unused"><RoofRValue>0</RoofRValue></RoofSystem>']
      )

      r_value, _u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to eq 10 * 0.176110
    end

    it "ignores a roof system that no section uses and that has no value" do
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1])],
        [roof_system_1, '<RoofSystem ID="Unused"></RoofSystem>']
      )

      r_value, _u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to eq 10 * 0.176110
    end

    it "uses the other roofs, with a warning, when half of the roof area has no value" do
      # Roof1 and Roof2 are 100 ft2 each
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2.sub("300", "100")])],
        ['<RoofSystem ID="Roof1"></RoofSystem>', roof_system_2]
      )
      expect(BOSS.BOSS_logger).to receive(:warn).with(/do not have an r_value above 0, so the average of the others is used.*Roof1/)

      r_value, _u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to eq 5 * 0.176110
    end

    it "treats an R-value of 0 as no value" do
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2])],
        ['<RoofSystem ID="Roof1"><RoofRValue>0</RoofRValue></RoofSystem>', roof_system_2]
      )

      r_value, _u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to eq 5 * 0.176110
    end

    it "finds no value, with a warning, when more than half of the roof area has no value" do
      # Roof1 is 100 ft2 and Roof2 is 101 ft2
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2.sub("300", "101")])],
        [roof_system_1, '<RoofSystem ID="Roof2"></RoofSystem>']
      )
      expect(BOSS.BOSS_logger).to receive(:warn).with(/more than half of the Roof area has no r_value above 0.*Roof2/)

      r_value, _u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to be_nil
    end

    it "uses the U-factors when more of the roof has a U-factor than an R-value" do
      # only Roof2 has an R-value, and both roofs have a U-factor
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2])],
        ['<RoofSystem ID="Roof1"><RoofUFactor>0.1</RoofUFactor></RoofSystem>',
         '<RoofSystem ID="Roof2"><RoofRValue>5</RoofRValue><RoofUFactor>0.2</RoofUFactor></RoofSystem>']
      )

      r_value, u_factor = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1).get_roof_target_r_value_and_u_factor

      expect(r_value).to be_nil
      # (100 * 0.1 + 300 * 0.2) / 400 = 0.175
      expect(u_factor).to be_within(0.0001).of(0.175 * 5.678263)
    end

    it "works with a section that has no SectionType" do
      # Set Up
      section = _build_section("attic", [roof_1]).sub("<SectionType>attic</SectionType>", "")
      doc = REXML::Document.new _wrap_doc([section], [roof_system_1])

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq 10 * 0.176110
      expect(u_factor).to eq nil
    end

    it "finds no value when the roof has no area" do
      # Set Up
      roof = roof_1.sub("<RoofArea>100</RoofArea>", "")
      doc = REXML::Document.new _wrap_doc([_build_section("attic", [roof])], [roof_system_1])

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq nil
      expect(u_factor).to eq nil
    end

    it "finds no value when the roof area is 0" do
      # Set Up
      roof = roof_1.sub("<RoofArea>100</RoofArea>", "<RoofArea>0</RoofArea>")
      doc = REXML::Document.new _wrap_doc([_build_section("attic", [roof])], [roof_system_1])

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq nil
      expect(u_factor).to eq nil
    end

    it "leaves out a roof that has no area" do
      # Set Up
      roof_without_area = roof_1.sub("<RoofArea>100</RoofArea>", "")
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_without_area, roof_2])],
        [roof_system_1, roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq 5 * 0.176110
      expect(u_factor).to eq nil
    end

    it "will ignore other sections if one is whole building" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("Whole building", [roof_1]), _build_section("tower", [roof_2])],
        [roof_system_1, roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq 10 * 0.176110
      expect(u_factor).to eq nil
    end

    it "will ignore whole building if data is insuffienct" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("Whole building", [roof_1]), _build_section("tower", [roof_2])],
        [roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      expect(r_value).to eq 5 * 0.176110
      expect(u_factor).to eq nil
    end

    it "will ignore roof without area" do
      # Set Up
      doc = REXML::Document.new _wrap_doc(
        [_build_section("attic", [roof_1, roof_2, roof_with_area])],
        [roof_system_1, roof_system_2]
      )

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)
      r_value, u_factor = buidingsync_reader.get_roof_target_r_value_and_u_factor

      # Assertion
      # 400 ft2 / (100 / R-10 + 300 / R-5) = R-5.71
      expect(r_value).to eq 400 / 70.0 * 0.176110
      expect(u_factor).to eq nil
    end

  end
end
