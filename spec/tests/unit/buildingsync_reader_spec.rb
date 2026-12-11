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

  describe 'get_total_weighted_average_load should' do
    it "sum weighted average load" do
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
      expect(buidingsync_reader.get_total_weighted_average_load).to eq 5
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
      expect(buidingsync_reader.get_total_weighted_average_load).to eq nil
    end

    it "return nil if no plug loads" do
      # Set Up
      doc = REXML::Document.new wrap_in_systems('')

      # Action
      buidingsync_reader = BOSS::BuildingSyncReader.new(doc, nil, ASHRAE90_1)

      # Assert
      expect(buidingsync_reader.get_total_weighted_average_load).to eq nil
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
      expect(buidingsync_reader.get_total_weighted_average_load).to eq nil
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
      expect(reader.get_total_weighted_average_load).to eq 4
    end

    it 'leave out modified and added systems' do
      expect(reader_with_measure(lighting, kind: 'ModifiedSystem', proposed: ['LightingSystem-new']).get_total_installed_power).to eq 2
      expect(reader_with_measure(lighting, kind: 'AlternativeSystemAdded', proposed: ['PlugLoad-new']).get_total_weighted_average_load).to eq 4
    end

    it 'keep a system that the same measure also names as existing, such as one modified in place' do
      reader = reader_with_measure(lighting, kind: 'ModifiedSystem', proposed: ['LightingSystem-1'], existing: ['LightingSystem-1'],
                                             existing_kind: 'ExistingSystemAffected')
      expect(reader.get_proposed_system_ids).to eq []
      expect(reader.get_total_installed_power).to eq 5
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
      expect(reader.get_total_weighted_average_load).to be_nil
    end

    it 'count every system when no measure names one' do
      reader = reader_with_measure(lighting)
      expect(reader.get_proposed_system_ids).to eq []
      expect(reader.get_total_installed_power).to eq 5
      expect(reader.get_total_weighted_average_load).to eq 5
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
          <SolarHeatGainCoefficient>0.391000</SolarHeatGainCoefficient>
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
end
