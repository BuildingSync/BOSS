# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'openstudio-standards'
require 'BOSS/boss_logger'
require 'BOSS/constants'
require 'BOSS/baseline_error'
require_relative 'systems_map'
require_relative 'bcl_weather_file_downloader'
require_relative 'r_value_and_u_factor_calculator'
include Math
include RValueAndUFactorCalculator


module BOSS
  class BuildingSyncReader
    attr_reader :building_xml

    def initialize(bsync_doc, epw_file_path, standard_to_be_used)
      @bsync_doc = bsync_doc
      @epw_file_path = epw_file_path
      @standard_to_be_used = standard_to_be_used

      #  get namespace
      ns = @bsync_doc.elements[1].prefix
      @ns = ns.nil? || ns == ""? nil : ns + ":"

      # just some convenience attr
      @facility_xml = @bsync_doc.elements["/#{@ns}BuildingSync/#{@ns}Facilities/#{@ns}Facility"]
      @site_xml = @facility_xml.elements["#{@ns}Sites/#{@ns}Site"]
      @building_xml = @site_xml.elements["#{@ns}Buildings/#{@ns}Building"]

    end

    # tries to get weather file from:
    #  1. given weather file
    #  2. city state from either building or site
    #  3. climate zone from either building ot site
    def get_epw_file_path
      if !@epw_file_path.nil?
        return File.expand_path(@epw_file_path)
      end

      BOSS.BOSS_logger.info("|\t|\t- checking for city state...")
      city, state = get_city_state
      if !city.nil? && !state.nil?
        BOSS.BOSS_logger.info("|\t|\t  city state: #{city}, #{state}")
        BOSS.BOSS_logger.info("|\t|\t- downloading weather file for #{city}, #{state}...")
        weather_file = BOSS::BCLWeatherFileDownloader.download_weather_file_from_city_name(city, state)
        BOSS.BOSS_logger.info("|\t|\t  downloaded")
        return weather_file
      else
        BOSS.BOSS_logger.info("|\t|\t  city state not found")
      end

      BOSS.BOSS_logger.info("|\t|\t- checking for climate zone...")
      climate_zone = get_climate_zone
      if !climate_zone.nil?
        BOSS.BOSS_logger.info("|\t|\t  climate zone: #{climate_zone}")
        BOSS.BOSS_logger.info("|\t|\t- downloading weather file for #{climate_zone}...")
        weather_file = OpenstudioStandards::Weather.climate_zone_representative_weather_file_path(climate_zone)
        BOSS.BOSS_logger.info("|\t|\t  downloaded")
        return weather_file
      else
        BOSS.BOSS_logger.info("|\t|\t  climate_zone not found")
      end

      message = "Could not set a weather file as neither climate zone not city/state could be found"
      raise StandardError, 'BOSS.BuildingSyncReader.get_epw_file_path ' + message
    end

    # tries to get climate zone from:
    #  1. building climate of the type of the standard_to_be_used
    #  2. sites climate of the type of the standard_to_be_used
    def get_climate_zone
      def _get_climate_zone(xml, type)
        return xml.elements["#{@ns}ClimateZoneType/#{@ns}#{type}/#{@ns}ClimateZone"]&.text
      end

      def _format_climate_zone(climate_zone, type)
        # BuildingSync has zones 7 and 8 without a letter; OpenStudio only accepts them with one
        climate_zone += "A" if type == "ASHRAE" && ["7", "8"].include?(climate_zone)
        return "ASHRAE 169-2013-#{climate_zone}" if type == "ASHRAE"
        return "CEC T24-CEC#{climate_zone.gsub('Climate Zone', '').strip}" if type == "CaliforniaTitle24"
      end

      preferred_type = @standard_to_be_used == ASHRAE90_1 ? "ASHRAE" : "CaliforniaTitle24"

      BOSS.BOSS_logger.info("|\t|\t|\t- checking building climate zone...")
      climate_zone = _get_climate_zone(@building_xml, preferred_type)
      BOSS.BOSS_logger.info("|\t|\t|\t  climate zone: #{climate_zone}")
      return _format_climate_zone(climate_zone, preferred_type) if !climate_zone.nil?

      BOSS.BOSS_logger.info("|\t|\t|\t- checking site climate zone...")
      climate_zone = _get_climate_zone(@site_xml, preferred_type)
      BOSS.BOSS_logger.info("|\t|\t|\t  climate zone: #{climate_zone}")
      return _format_climate_zone(climate_zone, preferred_type) if !climate_zone.nil?
    end

    # tries to get city state from:
    #  1. address of building
    #  2. address of site
    def get_city_state
      def _get_city_state(xml)
        return [
          xml.elements["#{@ns}Address/#{@ns}City"]&.text,
          xml.elements["#{@ns}Address/#{@ns}State"]&.text
        ]
      end

      BOSS.BOSS_logger.info("|\t|\t|\t- checking building city state...")
      city, state = _get_city_state(@building_xml)
      BOSS.BOSS_logger.info("|\t|\t|\t  city state: #{city}, #{state}")
      return city, state if !city.nil? && !state.nil?

      BOSS.BOSS_logger.info("|\t|\t|\t- checking site city state...")
      city, state = _get_city_state(@site_xml)
      BOSS.BOSS_logger.info("|\t|\t|\t  city state: #{city}, #{state}")
      return city, state if !city.nil? && !state.nil?
    end

    # tries to get occupancy classification from:
    #  1. OccupancyClassification directly on the building
    #  2. OccupancyClassification of the building's sections: if only one section has it, use that one;
    #     if multiple sections have it, use the one attached to the largest floor area
    def get_occupancy_classification
      occupancy_classification = @building_xml.elements["#{@ns}OccupancyClassification"]&.text
      return occupancy_classification if !occupancy_classification.nil?

      section_elements = @building_xml.elements.each("#{@ns}Sections/#{@ns}Section"){|s| s}
      return nil if section_elements.nil?

      candidates = section_elements.filter_map do |section_element|
        section_occupancy_classification = section_element.elements["#{@ns}OccupancyClassification"]&.text
        next if section_occupancy_classification.nil?

        section_floor_areas_xml = section_element.elements["#{@ns}FloorAreas"]
        section_floor_area = !section_floor_areas_xml.nil? ? _get_total_floor_area_from_floor_areas_xml(section_floor_areas_xml) : 0
        {occupancy_classification: section_occupancy_classification, floor_area: section_floor_area}
      end
      return nil if candidates.empty?
      return candidates.first[:occupancy_classification] if candidates.length == 1

      return candidates.max_by { |candidate| candidate[:floor_area] }[:occupancy_classification]
    end

    # Use buildings OccupancyClassification, total_floor_area, and total_number_floors to find a openstudio mapping in building_types_by_occupancy_classification.json
    def get_building_type_and_bar_division_method
      BOSS.BOSS_logger.info("|\t|\t- gathering requirements of building type from file...")
      BOSS.BOSS_logger.info("|\t|\t|\t- getting occupancy classification...")
      occupancy_classification = get_occupancy_classification
      BOSS.BOSS_logger.info("|\t|\t|\t  occupancy classification: #{occupancy_classification}")
      if occupancy_classification.nil?
        raise BOSS::BaselineError.new('The file has no OccupancyClassification for the modeled Building, ' \
                                      "so BOSS can't choose a building type", stage: 'input')
      end
      BOSS.BOSS_logger.info("|\t|\t|\t- getting total floor area...")
      total_floor_area = get_total_floor_area(num_indent=4)
      BOSS.BOSS_logger.info("|\t|\t|\t  total_floor_area: #{total_floor_area}")
      BOSS.BOSS_logger.info("|\t|\t|\t- getting number of floors...")
      total_number_floors = _get_total_number_floors
      BOSS.BOSS_logger.info("|\t|\t|\t  total_number_floors: #{total_number_floors}")

      # get possible building_types based on occupancy_classification
      building_types_by_occupancy_classification = JSON.parse(
        File.read(BUILDING_TYPES_BY_OCCUPANCY_CLASSIFICATION_PATH),
        symbolize_names: true
      )
      building_types = building_types_by_occupancy_classification[occupancy_classification.to_sym] || []
      # find the one thats the right size
      BOSS.BOSS_logger.info("|\t|\t- finding building type and bar division method for occupancy_classification '#{occupancy_classification}', area of #{total_floor_area} sqft, #{total_number_floors} floors, standard '#{@standard_to_be_used}'...")
      building_types.each do |building_type|
        next if total_floor_area < (building_type[:min_floor_area]&.to_f || 0) # too small!
        next if total_floor_area > (building_type[:max_floor_area]&.to_f || Float::INFINITY) # too big!
        next if total_number_floors < (building_type[:min_number_floors]&.to_f || 0) # too small!
        next if total_number_floors > (building_type[:max_number_floors]&.to_f || Float::INFINITY) # too big!

        # just right!
        standards_building_type = building_type[:standards_building_type][:"#{@standard_to_be_used}"]
        bar_division_method = building_type[:bar_division_method]
        BOSS.BOSS_logger.info("|\t|\t  found building type '#{standards_building_type}', bar division method '#{bar_division_method}'")
        return standards_building_type, bar_division_method
      end

      raise BOSS::BaselineError.new("BOSS has no building type for OccupancyClassification '#{occupancy_classification}'. " \
                                    "It supports: #{building_types_by_occupancy_classification.keys.join(', ')}", stage: 'input')
    end

    # tries to get total floor area from:
    #  1. /FloorAreas of building
    #  2. /FloorAreas of site
    # The building is more specific than the site, so its value wins when both are present.
    def get_total_floor_area(num_indent=2)
      # check building floor area
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking building for total floor area...")
      building_floor_areas_xml = @building_xml.nil? ? nil : @building_xml.elements["#{@ns}FloorAreas"]
      building_area = !building_floor_areas_xml.nil? ? _get_total_floor_area_from_floor_areas_xml(building_floor_areas_xml, num_indent+1) : 0
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  building floor area is #{building_area}")
      return building_area if building_area > 0

      # check site floor area
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking site for total floor area...")
      site_floor_areas_xml = @site_xml.elements["#{@ns}FloorAreas"]
      site_area = !site_floor_areas_xml.nil? ? _get_total_floor_area_from_floor_areas_xml(site_floor_areas_xml, num_indent+1) : 0
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  site floor area is #{site_area}")
      return site_area if site_area > 0

      # TODO: read sections
    end

    # tries to get total floor area from:
    # measure expects floor area in ft2. XML floor area expected to be in ft2 as well (no conversion needed at this time)
    #  1. Gross floor area
    #  2. Sum of "Conditioned" + "Common" + "Heated and Cooled" + "Heated Only" + "Cooled Only" floor area
    #  3. Sum of "Conditioned above grade" + "Conditioned below grade" floor area
    def _get_total_floor_area_from_floor_areas_xml(floor_areas_xml, num_indent=5)
      # build a hash of the floor area in meters, by type
      floor_area_by_type = {}
      floor_area_by_type.default = 0

      floor_areas_xml.elements.each("#{@ns}FloorArea") do |floor_area_xml|
        # FloorAreaType and FloorAreaValue are optional; a FloorArea given only as a percentage has no value
        floor_area_type = floor_area_xml.elements["#{@ns}FloorAreaType"]&.text
        floor_area = floor_area_xml.elements["#{@ns}FloorAreaValue"]&.text
        next if floor_area_type.nil? || floor_area.nil?
        floor_area = floor_area.to_f
        # puts "  #{floor_area_type} #{floor_area} #{OpenStudio.convert(floor_area, 'ft^2', 'm^2').get}"
        floor_area_by_type[floor_area_type] += floor_area
      end

      # first, try to get it from simply "Gross"
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - checking gross floor area")
      gross_floor_area = floor_area_by_type["Gross"]
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - gross floor area: #{gross_floor_area}")
      return gross_floor_area if gross_floor_area > 0

      # next, try to get it from "Conditioned" + "Common" + "Heated and Cooled" + "Heated Only" + "Cooled Only"
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - checking conditioned floor area")
      conditioned_area = floor_area_by_type["Conditioned"] + floor_area_by_type["Common"] + floor_area_by_type["Heated and Cooled"] + floor_area_by_type["Heated Only"] + floor_area_by_type["Cooled Only"]
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - conditioned floor area: #{conditioned_area}")
      return conditioned_area if conditioned_area > 0

      # next, try to get it from "Conditioned above grade" + "Conditioned below grade"
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - checking conditioned floor area (above + below)")
      conditioned_area = floor_area_by_type["Conditioned above grade"] + floor_area_by_type["Conditioned below grade"]
      BOSS.BOSS_logger.info("#{"|\t"*num_indent} - conditioned floor area (above + below): #{conditioned_area}")
      return conditioned_area if conditioned_area > 0

      # thats all we got!
      return 0
    end

    # tries to get total number floor from:
    #  1. building's FloorsAboveGrade
    #  2. building's ConditionedFloorsAboveGrade + UnconditionedFloorsAboveGrade
    def get_floor_above_grade(num_indent=2)
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking building floors above grade...")
      floors_above_grade = @building_xml.elements["#{@ns}FloorsAboveGrade"]&.text
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  floors above grade: #{floors_above_grade}")
      return floors_above_grade.to_f  if !floors_above_grade.nil?

      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking building conditioned floors above grade and unconditioned floors above grade...")
      conditioned_floors_above_grade = @building_xml.elements["#{@ns}ConditionedFloorsAboveGrade"]&.text
      unconditioned_floors_above_grade = @building_xml.elements["#{@ns}UnconditionedFloorsAboveGrade"]&.text
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  conditioned floors above grade: #{conditioned_floors_above_grade}")
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  unconditioned floors above grade: #{unconditioned_floors_above_grade}")
      if !conditioned_floors_above_grade.nil? || !unconditioned_floors_above_grade.nil?
        return (conditioned_floors_above_grade.to_f || 0) + (unconditioned_floors_above_grade.to_f || 0)
      end

      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- cannot find floors above grade")
      return nil
    end

    # tries to get total number floor from:
    #  1. building's FloorsBelowGrade
    #  2. building's ConditionedFloorsBelowGrade + UnconditionedFloorsBelowGrade
    def get_floor_below_grade(num_indent=2)
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking building floors below grade...")
      floors_below_grade = @building_xml.elements["#{@ns}FloorsBelowGrade"]&.text
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  floors below grade: #{floors_below_grade}")
      return floors_below_grade.to_f  if !floors_below_grade.nil?

      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- checking building conditioned floors below grade and unconditioned floors below grade...")
      conditioned_floors_below_grade = @building_xml.elements["#{@ns}ConditionedFloorsBelowGrade"]&.text
      unconditioned_floors_below_grade = @building_xml.elements["#{@ns}UnconditionedFloorsBelowGrade"]&.text
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  conditioned floors below grade: #{conditioned_floors_below_grade}")
      BOSS.BOSS_logger.info("#{"|\t"*num_indent}  unconditioned floors below grade: #{unconditioned_floors_below_grade}")
      if !conditioned_floors_below_grade.nil? || !unconditioned_floors_below_grade.nil?
        return (conditioned_floors_below_grade.to_f || 0) + (unconditioned_floors_below_grade.to_f || 0)
      end

      BOSS.BOSS_logger.info("#{"|\t"*num_indent}- cannot find floors below grade")
      return nil
    end

    def _get_total_number_floors
      BOSS.BOSS_logger.info("|\t|\t|\t|\t- getting floors above grade...")
      floors_above_grade = get_floor_above_grade(num_indent=5)
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  floors above grade: #{floors_above_grade}")
      BOSS.BOSS_logger.info("|\t|\t|\t|\t- getting floors below grade...")
      floors_below_grade = get_floor_below_grade(num_indent=5)
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  floors below grade: #{floors_below_grade}")

      return (floors_above_grade || 1) +  (floors_below_grade || 0)
    end


      # tries to get year built from:
    #  1. /YearOfLastMajorRemodel of building
    #  2. /YearOfConstruction of building
    def get_built_year
      BOSS.BOSS_logger.info("|\t|\t|\t|\t- checking year of major remodel...")
      year_of_major_remodel = @building_xml.elements["#{@ns}YearOfLastMajorRemodel"]&.text
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  year of major remodel: #{year_of_major_remodel}...")
      return year_of_major_remodel.to_f if !year_of_major_remodel.nil?

      BOSS.BOSS_logger.info("|\t|\t|\t|\t- checking year of construction...")
      year_of_construction = @building_xml.elements["#{@ns}YearOfConstruction"]&.text
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  year of construction: #{year_of_construction}...")
      return year_of_construction.to_f if !year_of_construction.nil?
    end

    #  map year built and standard_to_be_used to a standard_template
    def get_standard_template
      def _get_standard_template(built_year)
        if @standard_to_be_used == CA_TITLE24
          return "DEER Pre-1975" if built_year < 1975
          return "DEER 1985" if built_year >= 1975 && built_year < 1985
          return "DEER 1996" if built_year >= 1985 && built_year < 1996
          return "DEER 2003" if built_year >= 1996 && built_year < 2003
          return "DEER 2007" if built_year >= 2003 && built_year < 2007
          return "DEER 2011" if built_year >= 2007 && built_year < 2011
          return "DEER 2014" if built_year >= 2011 && built_year < 2014
          return "DEER 2015" if built_year >= 2014 && built_year < 2015
          return "DEER 2017" if built_year >= 2015 && built_year < 2017
          return "DEER 2020"

        elsif (@standard_to_be_used == ASHRAE90_1)
          # Same year ranges as URBANopt: the newest 90.1 edition published before the building's year
          return "DOE Ref Pre-1980" if built_year < 1980
          return "DOE Ref 1980-2004" if built_year <= 2004
          return "90.1-2004" if built_year <= 2007
          return "90.1-2007" if built_year <= 2010
          return "90.1-2010" if built_year <= 2013
          return "90.1-2013" if built_year <= 2016
          return "90.1-2016" if built_year <= 2019
          return "90.1-2019"
        end
      end

      BOSS.BOSS_logger.info("|\t|\t- gathering requirements of template from file...")
      BOSS.BOSS_logger.info("|\t|\t|\t- getting year built...")
      built_year = get_built_year
      BOSS.BOSS_logger.info("|\t|\t|\t  year built: #{built_year}")
      BOSS.BOSS_logger.info("|\t|\t- finding template for building built in #{built_year}, standard #{@standard_to_be_used}...")
      template = _get_standard_template(built_year)
      BOSS.BOSS_logger.info("|\t|\t  template: #{template}")

      return template
    end

    def get_floor_to_floor_height
      BOSS.BOSS_logger.info("|\t|\t- checking the floor height of every section in building from file...")
      section_elements = @building_xml.elements.each("#{@ns}Sections/#{@ns}Section"){|s| s}
      return nil if section_elements.nil?
      floor_to_floor_heights = section_elements.map {|section_element| section_element.elements["#{@ns}FloorToFloorHeight"]&.text.to_f}
      BOSS.BOSS_logger.info("|\t|\t  section floor heights: #{floor_to_floor_heights}")

      return floor_to_floor_heights.first
    end

    def get_aspect_ratio
      aspect_ratio = @building_xml.elements["#{@ns}AspectRatio"]&.text
      return nil if aspect_ratio.nil?
      return aspect_ratio.to_f
    end

    # @return [REXML::Element, nil] the facility HVACSystems element
    def get_hvac_systems_xml
      @facility_xml.elements["#{@ns}Systems/#{@ns}HVACSystems"]
    end

    # get principal hvac system type
    # The first PrincipalHVACSystemType, in document order, that maps to a create_typical_building_from_model
    # system_type choice. Types that map to no choice ("" in BuildingSyncToOSSystemMaps, such as Dedicated
    # Outdoor Air System) or are missing from the map are logged and skipped.
    # @return [String, nil] nil when no HVACSystem has a type that maps to a choice
    def get_principal_HVAC_system_type
      hvac_systems = _get_systems("HVAC", "#{@ns}HVACSystems/#{@ns}HVACSystem")
      return nil if hvac_systems.nil? || hvac_systems.empty?

      # find first none nil principal_HVAC_system_type
      BOSS.BOSS_logger.info("|\t|\t- finding first hvac system with principal hvac system type...")
      # principal_types in document order
      hvac_systems = hvac_systems.reject {|s| s.class == REXML::Comment}
      principal_types = hvac_systems.map {|s| s.elements["#{@ns}PrincipalHVACSystemType/"]&.text&.strip}.compact

      # if none, return nil
      if principal_types.empty?
        BOSS.BOSS_logger.info("|\t|\t  no hvac systems principal hvac system type ")
        return nil
      end

      # map: the first type with a measure arg option wins
      hvac_map = BuildingSyncToOSSystemMaps.get_hvac_map
      principal_types.each do |principal_type|
        BOSS.BOSS_logger.info("|\t|\t  principal hvac system type: #{principal_type}")
        BOSS.BOSS_logger.info("|\t|\t- mapping #{principal_type} to measure arg options...")
        os_type = hvac_map[principal_type]
        if os_type.nil? || os_type.empty?
          BOSS.BOSS_logger.info("|\t|\t  no measure arg option for #{principal_type}; skipped")
          next
        end

        BOSS.BOSS_logger.info("|\t|\t  os principal hvac system type: #{os_type}")
        return os_type
      end

      BOSS.BOSS_logger.info("|\t|\t  no principal hvac system type maps to a measure arg option")
      return nil
    end

    # IDs that a measure names as a proposed system: AlternativeSystemReplacement, ModifiedSystem or
    # AlternativeSystemAdded anywhere under its TypeOfMeasure, minus the IDs the same measure also names as
    # ExistingSystemReplaced, ExistingSystemAffected or ExistingSystemRemoved (a system modified in place
    # describes the existing system). Measures whose ImplementationStatus is Completed, MV or Verified are
    # already installed, so their systems are not proposed. Baseline lookups leave these IDs out.
    # @return [Array<String>]
    INSTALLED_MEASURE_STATUSES = ['Completed', 'MV', 'Verified'].freeze

    def get_proposed_system_ids
      proposed_ids = []
      @facility_xml.elements.each("#{@ns}Measures/#{@ns}Measure") do |measure|
        type_of_measure = measure.elements["#{@ns}TypeOfMeasure"]
        next if type_of_measure.nil?
        next if INSTALLED_MEASURE_STATUSES.include?(measure.elements["#{@ns}ImplementationStatus"]&.text&.strip)

        id_refs = lambda do |names|
          names.flat_map { |name| type_of_measure.get_elements(".//#{@ns}#{name}") }.filter_map { |e| e.attributes['IDref'] }
        end
        proposed = id_refs.call(['AlternativeSystemReplacement', 'ModifiedSystem', 'AlternativeSystemAdded'])
        existing = id_refs.call(['ExistingSystemReplaced', 'ExistingSystemAffected', 'ExistingSystemRemoved'])
        proposed_ids.concat(proposed - existing)
      end
      proposed_ids.uniq
    end

    # @param path [String] system path relative to Facility, such as "Systems/LightingSystems/LightingSystem"
    # @param label [String] name used in the log line, such as "lighting systems"
    # @param num_indent [Integer] log indent depth
    # @return [Array<REXML::Element>] the systems a measure does not name as proposed (empty when the file has
    #   none); logs the IDs left out
    def _get_baseline_systems(path, label, num_indent = 3)
      indent = "|\t" * num_indent
      systems = @facility_xml.get_elements(path.split('/').map { |name| "#{@ns}#{name}" }.join('/'))
      return [] if systems.empty?

      proposed_ids = get_proposed_system_ids
      proposed, systems = systems.partition { |system| proposed_ids.include?(system.attributes['ID']) }
      if !proposed.empty?
        BOSS.BOSS_logger.info("#{indent}  left out #{label} named as proposed by a measure: " \
                              "#{proposed.map { |system| system.attributes['ID'] }.join(', ')}")
      end
      systems
    end

    # get sum of /Systems/LightingSystems/LightingSystem/InstalledPower, leaving out proposed systems, outside
    # lighting and lighting that serves only other buildings
    # @return [Float, nil] nil when there is no existing indoor LightingSystem or one has no InstalledPower
    def get_total_installed_power
      # if no lighting systems, return nil
      BOSS.BOSS_logger.info("|\t|\t|\t- finding all lighting system installed power...")
      lighting_systems = _get_baseline_systems('Systems/LightingSystems/LightingSystem', 'lighting systems')
      lighting_systems = lighting_systems.select { |system| _lights_modeled_building?(system) }
      if lighting_systems.empty?
        BOSS.BOSS_logger.info("|\t|\t|\t  no existing indoor lighting systems found")
        return nil
      end

      # get all all_installed_powers
      all_installed_powers = lighting_systems.map {|s| s.elements["#{@ns}InstalledPower/"]&.first&.to_s&.to_f}
      BOSS.BOSS_logger.info("|\t|\t|\t  all lighting system installed power: #{all_installed_powers}")

      # if any nil, return nil, else return sum
      missing = lighting_systems.zip(all_installed_powers).select { |_, power| power.nil? }.map { |s, _| s.attributes['ID'] }
      if !missing.empty?
        BOSS.BOSS_logger.info("|\t|\t|\t  no InstalledPower on lighting systems: #{missing.join(', ')}")
        return nil
      end
      return all_installed_powers.sum
    end

    # @return [Boolean] false for outside lighting and for lighting that serves only other buildings; logs why
    def _lights_modeled_building?(lighting_system)
      id = lighting_system.attributes['ID']
      outside_lighting = lighting_system.elements["#{@ns}OutsideLighting"]&.text&.strip
      if ['true', '1'].include?(outside_lighting)
        BOSS.BOSS_logger.info("|\t|\t|\t  left out outside lighting: #{id}")
        return false
      end

      if _get_plug_load_premises(lighting_system).nil?
        BOSS.BOSS_logger.info("|\t|\t|\t  left out lighting that serves only premises outside the modeled building: #{id}")
        return false
      end

      true
    end

    # Plug load density (W/ft2) above which a single PlugLoad is logged as a possible unit mistake
    PLUG_LOAD_RECORD_WARNING = 10

    # Smallest share of the building's floor area that PlugLoads must cover to be used for the whole building
    PLUG_LOAD_MINIMUM_COVERAGE = 0.5

    # Plug load density for the whole building, in W/ft2, from /Systems/PlugLoads/PlugLoad/WeightedAverageLoad,
    # leaving out proposed systems.
    #
    # WeightedAverageLoad is already a density (W/ft2 in the schema), so it is not divided by floor area again.
    # Each PlugLoad covers its LinkedPremises:
    # - no LinkedPremises, the modeled Building, a Site or Facility that holds it, or a Section whose
    #   SectionType is "Whole building": the whole building
    # - Sections, ThermalZones and Spaces of the modeled Building: those premises
    # - only premises outside the modeled Building (another Building or its Sections): left out, with a log line
    # PlugLoads on the same premises are separate loads and add up. PlugLoads on different premises are
    # area-weighted: the sum of density x premises floor area, over the floor area they cover (the whole
    # building when any PlugLoad covers it; premises nested in another covered premises are counted once).
    # So one PlugLoad per Section gives the area-weighted average of the Sections. A premises' floor area is
    # the FloorAreas on its link when given, else its own FloorAreas (a ThermalZone's is the sum of its Spaces).
    # @return [Float, nil] nil when there is no existing PlugLoad for the modeled Building, one has no numeric
    #   WeightedAverageLoad, a floor area needed to weight them is missing, or they cover too little of the building
    def get_plug_load_density
      BOSS.BOSS_logger.info("|\t|\t|\t- finding all plug load systems weighted average load...")
      plug_loads = _get_baseline_systems('Systems/PlugLoads/PlugLoad', 'plug loads')
      premises = plug_loads.map { |plug_load| _get_plug_load_premises(plug_load) }
      outside = plug_loads.zip(premises).select { |_, p| p.nil? }.map { |s, _| s.attributes['ID'] }
      if !outside.empty?
        BOSS.BOSS_logger.info("|\t|\t|\t  left out plug loads that serve only premises outside the modeled building: #{outside.join(', ')}")
      end
      plug_loads, premises = plug_loads.zip(premises).reject { |_, p| p.nil? }.transpose
      if plug_loads.nil?
        BOSS.BOSS_logger.info("|\t|\t|\t  no existing plug load systems found")
        return nil
      end

      values = plug_loads.map { |s| s.elements["#{@ns}WeightedAverageLoad"]&.texts&.map(&:value)&.join&.strip }
      BOSS.BOSS_logger.info("|\t|\t|\t  all plug load system weighted average load (W/ft2): #{values}")
      densities = values.map { |value| value.nil? ? nil : Float(value, exception: false) }
      # if any is missing or not a number, return nil
      missing = plug_loads.zip(densities).select { |_, density| density.nil? }.map { |s, _| s.attributes['ID'] }
      if !missing.empty?
        BOSS.BOSS_logger.info("|\t|\t|\t  no numeric WeightedAverageLoad on plug loads: #{missing.join(', ')}")
        return nil
      end
      if plug_loads.length > 1
        plug_loads.zip(densities).each do |plug_load, density|
          next unless density > PLUG_LOAD_RECORD_WARNING
          BOSS.BOSS_logger.warn("|\t|\t|\t  #{plug_load.attributes['ID']} has WeightedAverageLoad #{density} W/ft2, " \
                                "above #{PLUG_LOAD_RECORD_WARNING} W/ft2; check its unit")
        end
      end

      return nil if _plug_loads_cover_too_little?(premises)

      # on the same premises, densities add up and no floor area is needed
      return densities.sum if premises.map { |p| p[:ids] }.uniq.length == 1

      BOSS.BOSS_logger.info("|\t|\t|\t  plug loads cover different premises; weighting by floor area")
      areas = premises.map do |p|
        p[:ids].map do |id|
          area = id == :building ? get_total_floor_area(4) : (p[:link_areas][id] || _get_premises_floor_area(id))
          if area.nil? || area <= 0
            BOSS.BOSS_logger.info("|\t|\t|\t  no floor area for #{id == :building ? 'the building' : id}; cannot weight plug loads")
            return nil
          end
          [id, area]
        end.to_h
      end
      watts = densities.zip(areas).sum { |density, area_by_id| density * area_by_id.values.sum }
      covered = areas.reduce({}) { |all, area_by_id| area_by_id.merge(all) }
      covered_area = covered.key?(:building) ? covered[:building] : _get_outermost_premises(covered.keys).sum { |id| covered[id] }
      BOSS.BOSS_logger.info("|\t|\t|\t  #{watts.round(1)} W over #{covered_area.round(1)} ft2")
      return watts / covered_area
    end

    # The measure sets one density on the whole building, so a PlugLoad for one room, such as a server room, must
    # not stand for all of it.
    # @param premises [Array<Hash>] the _get_plug_load_premises of each PlugLoad
    # @return [Boolean] true when they cover less than PLUG_LOAD_MINIMUM_COVERAGE of the building, false when they
    #   cover enough or a floor area is missing, so it can't be checked
    def _plug_loads_cover_too_little?(premises)
      ids = premises.flat_map { |p| p[:ids] }.uniq
      return false if ids.include?(:building)

      areas = _get_outermost_premises(ids).map do |id|
        # when PlugLoads give different areas for the same premises, use the largest
        linked = premises.select { |p| p[:ids].include?(id) }
        linked.map { |p| p[:link_areas][id] || _get_premises_floor_area(id) || 0 }.max
      end
      building_area = get_total_floor_area(4)
      return false if building_area.nil? || areas.any? { |area| area <= 0 }
      return false if areas.sum >= building_area * PLUG_LOAD_MINIMUM_COVERAGE

      BOSS.BOSS_logger.warn("|\t|\t|\t  plug loads cover only #{areas.sum.round} of the building's #{building_area.round} ft2, " \
                            "too little to use for the whole building; the template EPD is kept")
      true
    end

    # Also used for LightingSystems, FenestrationSystems and AirInfiltrationSystems, whose LinkedPremises have the same form.
    # @return [Hash, nil] { ids: [:building] or the sorted premises IDs, link_areas: { id => floor area on the
    #   link } }, or nil when every premises the PlugLoad links is outside the modeled Building
    def _get_plug_load_premises(plug_load)
      building = { ids: [:building], link_areas: {} }
      linked = plug_load.elements["#{@ns}LinkedPremises"]
      return building if linked.nil?

      links = linked.elements.to_a.flat_map do |premises_type|
        premises_type.elements.to_a.select { |link| link.attributes['IDref'] }.map { |link| [premises_type.name, link] }
      end
      return building if links.empty?

      ids = []
      link_areas = {}
      links.each do |type, link|
        id = link.attributes['IDref']
        element = _get_element_by_id(id)
        next if element.nil?

        case type
        when 'Building'
          return building if element == @building_xml
        when 'Site', 'Facility'
          return building if _ancestor_of?(element, @building_xml)
        else
          next unless _ancestor_of?(@building_xml, element)
          return building if type == 'Section' && element.elements["#{@ns}SectionType"]&.text&.strip == 'Whole building'

          ids << id
          link_floor_areas = link.elements["#{@ns}FloorAreas"]
          link_area = link_floor_areas.nil? ? 0 : _get_total_floor_area_from_floor_areas_xml(link_floor_areas, 4)
          link_areas[id] = link_area if link_area > 0
        end
      end
      return nil if ids.empty?
      { ids: ids.uniq.sort, link_areas: link_areas }
    end

    # @return [Float, nil] floor area (ft2) of the premises element with this ID, from its own FloorAreas; for a
    #   ThermalZone, which has none in the schema, the sum of its Spaces' floor areas
    def _get_premises_floor_area(id)
      element = _get_element_by_id(id)
      return nil if element.nil?

      floor_areas_xml = element.elements["#{@ns}FloorAreas"]
      return _get_total_floor_area_from_floor_areas_xml(floor_areas_xml, 4) if !floor_areas_xml.nil?
      return nil unless element.name == 'ThermalZone'

      spaces = element.get_elements("#{@ns}Spaces/#{@ns}Space")
      space_areas = spaces.map { |space| _get_premises_floor_area(space.attributes['ID']) }
      return nil if space_areas.empty? || space_areas.any? { |area| area.nil? || area <= 0 }
      space_areas.sum
    end

    # @return [Array<String>] the IDs whose element is not inside another listed ID's element
    def _get_outermost_premises(ids)
      elements = ids.to_h { |id| [id, _get_element_by_id(id)] }
      ids.reject { |id| ids.any? { |other| other != id && _ancestor_of?(elements[other], elements[id]) } }
    end

    def _get_element_by_id(id)
      REXML::XPath.first(@bsync_doc, "//*[@ID=$id]", nil, { 'id' => id })
    end

    # @return [Boolean] true when ancestor is element or one of its ancestors
    def _ancestor_of?(ancestor, element)
      node = element
      while node.is_a?(REXML::Element)
        return true if node == ancestor
        node = node.parent
      end
      false
    end


  def _get_systems(system_name, system_path)
    BOSS.BOSS_logger.info("|\t|\t|\t- finding all #{system_name} systems...")
    systems = @facility_xml.elements.each("#{@ns}Systems/#{system_path}") {|s| s}
    if systems.nil? || systems.length == 0
      BOSS.BOSS_logger.info("|\t|\t|\t  no #{system_name} systems found")
    end
      BOSS.BOSS_logger.info("|\t|\t|\t  #{systems.length} #{system_name} systems found")

    return systems
  end

  def _get_target_r_value_and_u_factor(system_name, system_path, section_id_path, section_id_name, area_path, r_value_path, u_factor_path)
    # get systems
    BOSS.BOSS_logger.info("|\t|\t|\t  finding #{system_name} systems...")
    systems = _get_baseline_systems(system_path, system_name)
    if systems.nil? || systems.empty?
      BOSS.BOSS_logger.info("|\t|\t|\t  no systems found")
      return nil, nil
    end
    BOSS.BOSS_logger.info("|\t|\t|\t  #{systems.length} systems found.")

    # get sections
    BOSS.BOSS_logger.info("|\t|\t|\t  finding sections...")
    sections = @building_xml.elements.each("#{@ns}Sections/#{@ns}Section") {|s| s}
    if sections.nil? || sections.empty?
      BOSS.BOSS_logger.info("|\t|\t|\t  no sections found")
      return nil, nil
    end
    BOSS.BOSS_logger.info("|\t|\t|\t  #{sections.length} sections found: #{sections.map {|s| s.attributes["ID"]}}")

    # if whole building section, use that section
    whole_building_section = sections.filter {|s| s.elements["#{@ns}SectionType"]&.text == "Whole building"}.first
    # require 'pry'; binding.pry
    if !whole_building_section.nil?
      BOSS.BOSS_logger.info("|\t|\t|\t  Whole building section found. Attempting to get r value of this section...")
      r_value, u_factor = _get_target_r_value_and_u_factor_for_sections([whole_building_section], systems, system_name, section_id_path, section_id_name, area_path, r_value_path, u_factor_path)
      if r_value.nil? && u_factor.nil?
        BOSS.BOSS_logger.info("|\t|\t|\t  Whole building section did not have required fields for finding r value nor u factor.")
      else
        return r_value, u_factor
      end
    end

    #  if that didn't work, try all the non whole building sections
    sections = sections.filter {|s| s.elements["#{@ns}SectionType"]&.text != "Whole building"}
    BOSS.BOSS_logger.info("|\t|\t|\t  Attempting to get r value of non 'Whole Building' sections...")
      # require 'pry'; binding.pry
    r_value, u_factor = _get_target_r_value_and_u_factor_for_sections(sections, systems, system_name, section_id_path, section_id_name, area_path, r_value_path, u_factor_path)
    if r_value.nil? && u_factor.nil?
      BOSS.BOSS_logger.info("|\t|\t|\t  non 'Whole Building' sections did not have required fields for finding r value nor u factor.")
      return nil, nil
    else
      return r_value, u_factor
    end
  end

  def get_wall_target_r_value_and_u_factor
    r_value, u_factor = _get_target_r_value_and_u_factor(
      system_name="Wall",
      system_path="Systems/WallSystems/WallSystem",
      section_id_path="#{@ns}Sides/#{@ns}Side/#{@ns}WallIDs/#{@ns}WallID",
      section_id_name="Wall",
      area_path="#{@ns}WallArea",
      r_value_path="#{@ns}WallRValue",
      u_factor_path="#{@ns}WallUFactor",
    )
    return r_value, u_factor if !r_value.nil? || !u_factor.nil?

    return _get_target_r_value_and_u_factor(
      system_name="Wall",
      system_path="Systems/WallSystems/WallSystem",
      section_id_path="#{@ns}Sides/#{@ns}Side/#{@ns}WallID",
      section_id_name="Wall",
      area_path="#{@ns}WallArea",
      r_value_path="#{@ns}WallRValue",
      u_factor_path="#{@ns}WallUFactor",
    )
  end

  def get_roof_target_r_value_and_u_factor
    return _get_target_r_value_and_u_factor(
      system_name="Roof",
      system_path="Systems/RoofSystems/RoofSystem",
      section_id_path="#{@ns}Roofs/#{@ns}Roof/#{@ns}RoofID",
      section_id_name="Roof",
      area_path="#{@ns}RoofArea",
      r_value_path="#{@ns}RoofRValue",
      u_factor_path="#{@ns}RoofUFactor",
    )
  end

    # first valid window that has a U-factor (or R-value), SHGC and VT
    def get_window_data
      fenestration_systems = _get_baseline_systems('Systems/FenestrationSystems/FenestrationSystem', 'fenestration systems')
      return nil if fenestration_systems.nil? || fenestration_systems.empty?

      # get all windows
      BOSS.BOSS_logger.info("|\t|\t|\t- finding windows in fenestration systems...")
      windows = fenestration_systems.select {|fs| fs.elements["#{@ns}FenestrationType/#{@ns}Window"] }
      # leave out windows that serve only other buildings
      windows = windows.reject {|window| _get_plug_load_premises(window).nil? }
      if windows.empty?
        BOSS.BOSS_logger.info("|\t|\t|\t  #{windows.length} windows found")
        return nil
      end
      # iter through windows until we get one with all the required fields
      BOSS.BOSS_logger.info("|\t|\t|\t- iterating through windows until a valid one...")
      windows.each do |window|
        # get data
        fenestration_frame_material = window.elements["#{@ns}FenestrationFrameMaterial"]&.text
        glass_type = window.elements["#{@ns}GlassType"]&.text
        fenestration_glass_layers = window.elements["#{@ns}FenestrationGlassLayers"]&.text
        solar_heat_gain_coefficient = window.elements["#{@ns}SolarHeatGainCoefficient"]&.text
        visible_transmittance = window.elements["#{@ns}VisibleTransmittance"]&.text

        # We only need one of fenestration_u_factor/fenestration_r_value
        fenestration_u_factor = window.elements["#{@ns}FenestrationUFactor"]&.text
        if fenestration_u_factor.nil?
          fenestration_r_value = window.elements["#{@ns}FenestrationRValue"]&.text
          if !fenestration_r_value.nil? then fenestration_u_factor = (1.0 / fenestration_r_value.to_f).to_s end
        end

        # map data
        os_fenestration_frame_material = BuildingSyncToOSSystemMaps.get_frame_material_map[fenestration_frame_material.to_s]
        os_glass_type = BuildingSyncToOSSystemMaps.get_glass_type_map[glass_type.to_s]
        os_fenestration_glass_layers = BuildingSyncToOSSystemMaps.get_glass_layers_map[fenestration_glass_layers.to_s]

        BOSS.BOSS_logger.info("|\t|\t|\t|\t-  #{[
          "os_fenestration_frame_material: #{os_fenestration_frame_material}",
          "os_glass_type: #{os_glass_type}",
          "os_fenestration_glass_layers: #{os_fenestration_glass_layers}",
          "fenestration_u_factor: #{fenestration_u_factor}",
          "solar_heat_gain_coefficient: #{solar_heat_gain_coefficient}",
          "visible_transmittance: #{visible_transmittance}",
        ].join(', ')}")

        # return if we can use this one (EnergyPlus needs SHGC and VT between 0 and 1)
        if (
          fenestration_u_factor.to_f > 0 &&
          solar_heat_gain_coefficient.to_f > 0 && solar_heat_gain_coefficient.to_f < 1 &&
          visible_transmittance.to_f > 0 && visible_transmittance.to_f < 1
        )
          window_pane_type = BuildingSyncToOSSystemMaps.get_window_pane_type(os_fenestration_glass_layers, os_glass_type, os_fenestration_frame_material)
          return window_pane_type, fenestration_u_factor, solar_heat_gain_coefficient, visible_transmittance
        end
        BOSS.BOSS_logger.warn("|\t|\t|\t  #{window.attributes['ID']} not used: it needs a U-factor above 0, and SHGC and VT between 0 and 1")
      end
      # no valid windows
      BOSS.BOSS_logger.info("|\t|\t|\t  No valid windows found")
      return nil
    end

    # AirInfiltrationValueUnits that set_infiltration_by_ach can use, and the measure's input_type for each
    INFILTRATION_INPUT_TYPES = { 'ACH50' => 'ACH50', 'ACHnatural' => 'ACH_natural' }.freeze

    # The first AirInfiltrationSystem that covers the whole modeled building and has a value above 0 in ACH50 or
    # ACHnatural, leaving out proposed systems. The measure sets one value on the whole model, and fails the run
    # on a value of 0 or less. A record with no LinkedPremises counts as the whole building.
    # @return [Array] the measure's input_type (String) and ach_value (Float), or nil, nil when no record is usable
    def get_air_infiltration_value
      systems = _get_baseline_systems('Systems/AirInfiltrationSystems/AirInfiltrationSystem', 'air infiltration systems')
      return nil, nil if systems.empty?

      usable = []
      systems.each do |system|
        id = system.attributes['ID']
        units = system.elements["#{@ns}AirInfiltrationValueUnits"]&.text&.strip
        input_type = INFILTRATION_INPUT_TYPES[units]
        value = Float(system.elements["#{@ns}AirInfiltrationValue"]&.text.to_s, exception: false)
        next if input_type.nil? || value.nil? || value <= 0

        premises = _get_plug_load_premises(system)
        if premises.nil? || premises[:ids] != [:building]
          BOSS.BOSS_logger.warn("|\t|\t|\t  #{id} does not cover the whole modeled building; not used")
          next
        end

        usable << { id: id, input_type: input_type, value: value }
      end

      if usable.empty?
        BOSS.BOSS_logger.warn("|\t|\t|\t  no whole-building AirInfiltrationSystem has a value above 0 in ACH50 or ACHnatural; infiltration from the file is not used")
        return nil, nil
      end

      first = usable.first
      if usable.length > 1
        BOSS.BOSS_logger.warn("|\t|\t|\t  #{usable.length} air infiltration systems cover the whole building; using the first, #{first[:id]}")
      end
      return first[:input_type], first[:value]
    end
  end
end
