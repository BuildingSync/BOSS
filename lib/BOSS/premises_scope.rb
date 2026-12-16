# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'

module BOSS
  # Normalizes LinkedPremises references, so the matcher's pairing and the planner's merge read
  # the same scope. Premises are [{ type: 'Section', id: 'Section-1' }, ...].
  #
  # This is the single seam for premises scope: the modeled-building helper (ModeledBuilding,
  # modeled_building) lives here, and callers pass its result along rather than looking up Buildings.
  #
  # Role: a helper for BaselineHvacPlanner#plan and its step 1 (HvacConfigurationMatcher#match);
  # not a step itself.
  # In: LinkedPremises references, the BuildingSync document, and the modeled building.
  # Out: normalized premises (premises that cover the modeled building become that Building),
  #   comparison keys and overlap checks, and reasons when premises name a building BOSS does not model.
  # Called by: HvacConfigurationMatcher#match (pairing and scope keys) and BaselineHvacPlanner#plan
  #   (the default modeled building, merging premises per configuration, identity_problems).
  #   It does not log.
  module PremisesScope
    # Premise types that cover a whole building (as HvacStepBuilder::WHOLE_BUILDING_PREMISES binds them).
    WHOLE_BUILDING_TYPES = ['Building', 'Site', 'Facility'].freeze

    # The Building BOSS models. This mirrors BuildingSyncReader#initialize (buildingsync_reader.rb:27-29),
    # which takes the first match at each level; local names, so prefixed documents match too.
    MODELED_BUILDING_PATH = "/*[local-name()='BuildingSync']/*[local-name()='Facilities']/*[local-name()='Facility'][1]" \
                            "/*[local-name()='Sites']/*[local-name()='Site'][1]/*[local-name()='Buildings']/*[local-name()='Building'][1]"
    MODELED_BUILDING_TEXT = 'the first Building in the first Site of the first Facility'

    # The building BOSS models, with the IDs premises checks need. Arrays are frozen.
    # Every Building element counts toward a Site's or Facility's building count, including empty ones
    # and ones without an ID.
    ModeledBuilding = Struct.new(:element, :id, :site_id, :facility_id, :section_ids,
                                 :site_building_ids, :facility_building_ids, keyword_init: true) do
      # @param element [REXML::Element, nil] a Building element
      # @return [ModeledBuilding, nil] nil for nil, or for a Building without an ID
      def self.from(element)
        return nil if element.nil?

        id = element.attributes['ID']
        return nil if id.nil? || id.empty?

        site = REXML::XPath.first(element, "ancestor::*[local-name()='Site'][1]")
        facility = REXML::XPath.first(element, "ancestor::*[local-name()='Facility'][1]")
        building_ids = lambda do |parent, path|
          parent ? REXML::XPath.match(parent, path).map { |building| building.attributes['ID'] }.freeze : [].freeze
        end
        new(element:, id:,
            site_id: site&.attributes&.[]('ID'),
            facility_id: facility&.attributes&.[]('ID'),
            section_ids: REXML::XPath.match(element, "*[local-name()='Sections']/*[local-name()='Section'][@ID]")
                                     .map { |section| section.attributes['ID'] }.freeze,
            site_building_ids: building_ids.call(site, "*[local-name()='Buildings']/*[local-name()='Building']"),
            facility_building_ids: building_ids.call(facility, "*[local-name()='Sites']/*[local-name()='Site']" \
                                                               "/*[local-name()='Buildings']/*[local-name()='Building']"))
      end

      # @param value [ModeledBuilding, REXML::Element, nil]
      # @return [ModeledBuilding, nil]
      # @raise [ArgumentError] for any other value
      def self.coerce(value)
        case value
        when nil, ModeledBuilding then value
        when REXML::Element then from(value)
        else
          raise ArgumentError, "building: expects a PremisesScope::ModeledBuilding, a Building REXML::Element or nil, got #{value.class}"
        end
      end

      def premise = { type: 'Building', id: }

      # Whether the premise is this building as a whole: its Building, or a Site or Facility that holds
      # only this building.
      def covers?(premise)
        case premise[:type]
        when 'Building' then premise[:id] == id
        when 'Site' then !site_id.nil? && premise[:id] == site_id && site_building_ids.length == 1
        when 'Facility' then !facility_id.nil? && premise[:id] == facility_id && facility_building_ids.length == 1
        else false
        end
      end

      def section?(premise) = premise[:type] == 'Section' && section_ids.include?(premise[:id])
    end

    # @param node [REXML::Document, REXML::Element, nil] any node of the BuildingSync document
    # @return [ModeledBuilding, nil] the building BOSS models (MODELED_BUILDING_PATH)
    def self.modeled_building(node)
      return nil if node.nil?

      doc = node.is_a?(REXML::Document) ? node : node.document
      return nil if doc.nil?

      ModeledBuilding.from(REXML::XPath.first(doc, MODELED_BUILDING_PATH))
    end

    # Premises that cover the modeled building become that Building: a link to the building itself, or
    # to its Site or Facility when that holds no other Building (ModeledBuilding#covers?), with any of
    # its Sections beside it; or Section links that cover it (covered_building_id). Only Sections are
    # absorbed beside a whole-building link; Spaces and ThermalZones keep the premises raw.
    #
    # Invariant: the result is either [building.premise] or the input unchanged. normalize never
    # produces a premise for another building.
    # @param building [ModeledBuilding, nil] the modeled building; nil means none
    # @return [Array<Hash>] premises, or the modeled Building premise when they cover the building
    def self.normalize(premises, document, building: modeled_building(document))
      return premises if building.nil? || premises.empty?

      whole, rest = premises.partition { |premise| building.covers?(premise) }
      if whole.empty?
        return covered_building_id(premises, document, building:) ? [building.premise] : premises
      end

      rest.all? { |premise| building.section?(premise) } ? [building.premise] : premises
    end

    # @param building [ModeledBuilding, nil] the modeled building; nil means none
    # @return [String, nil] the modeled building's ID when every premise is a Section of it and they
    #   include its 'Whole building' section or all of its other non-empty sections
    def self.covered_building_id(premises, document, building: modeled_building(document))
      return nil if building.nil? || premises.empty? || !premises.all? { |premise| premise[:type] == 'Section' }

      linked = premises.map { |premise| premise[:id] }
      return nil if !(linked - building.section_ids).empty?

      sections = REXML::XPath.match(building.element, "*[local-name()='Sections']/*[local-name()='Section'][@ID]")
      whole, parts = sections.partition do |section|
        REXML::XPath.first(section, "*[local-name()='SectionType']")&.text == 'Whole building'
      end
      whole_linked = whole.any? { |section| linked.include?(section.attributes['ID']) }
      parts_linked = !parts.empty? && parts.all? do |section|
        section.elements.empty? || linked.include?(section.attributes['ID'])
      end
      whole_linked || parts_linked ? building.id : nil
    end

    # Normalized premises in a stable order, for comparing two scopes; nil when there are none.
    # @param building [ModeledBuilding, nil] the modeled building; nil means none
    # @return [Array<Hash>, nil]
    def self.key(premises, document, building: modeled_building(document))
      return nil if premises.empty?

      normalize(premises.uniq, document, building:).sort_by { |premise| [premise[:type], premise[:id]] }
    end

    # A 'Whole building' Section covers the whole building, not a part of it.
    def self.whole_building_section?(premise, document)
      premise[:type] == 'Section' &&
        REXML::XPath.first(document, "//*[local-name()='Section'][@ID='#{premise[:id]}']/*[local-name()='SectionType']")&.text ==
          'Whole building'
    end

    # Whether two scopes can share zones: they link the same premise, or one links a whole-building
    # premise (a Building, its 'Whole building' Section, or a Site or Facility, which the step builder also
    # binds to every model zone; HvacStepBuilder::WHOLE_BUILDING_PREMISES) and the other links
    # anything in that building. A Site, a Facility, or a premise whose building cannot be found is
    # taken to share every building.
    # @param first [Array<Hash>] premises, as from key
    # @param second [Array<Hash>]
    def self.overlap?(first, second, document)
      return true if first.any? { |premise| second.include?(premise) }

      whole = ->(premise) { WHOLE_BUILDING_TYPES.include?(premise[:type]) || whole_building_section?(premise, document) }
      [[first, second], [second, first]].any? do |wide, other|
        wide.select(&whole).any? do |premise|
          building = building_id(premise, document)
          other.any? { |part| (part_building = building_id(part, document)).nil? || building.nil? || part_building == building }
        end
      end
    end

    # @return [String, nil] the ID of the Building a premise is or lies in; nil for a Site or Facility
    #   (they can span buildings) and for a premise whose Building is not in the document
    def self.building_id(premise, document)
      return nil if ['Site', 'Facility'].include?(premise[:type])
      if premise[:type] == 'Building'
        return REXML::XPath.first(document, "//*[local-name()='Building'][@ID='#{premise[:id]}']") ? premise[:id] : nil
      end

      REXML::XPath.first(document, "//*[local-name()='Building'][.//*[@ID='#{premise[:id]}']]")&.attributes&.[]('ID')
    end

    # One sentence per premise that names something other than the modeled building: a Building, Site
    # or Facility that is not the modeled building as a whole (ModeledBuilding#covers?), or a Section,
    # Space or ThermalZone of another building. Parts of the modeled building and Section, Space or
    # ThermalZone IDs that are not in the file get no sentence; the step builder reports those.
    # @param label [String] names the system, such as "PTAC (HVACSystem HVACSystem-1)"
    # @param premises [Array<Hash>] premises, as the matcher reads them
    # @param building [ModeledBuilding, nil] the modeled building; nil means none
    # @return [Array<String>] without repeats
    def self.identity_problems(label, premises, document, building: modeled_building(document))
      premises.filter_map { |premise| identity_problem(label, premise, document, building) }.uniq
    end

    # @return [String, nil] identity_problems' sentence for one premise
    def self.identity_problem(label, premise, document, building)
      type = premise[:type]
      id = premise[:id]
      links = "#{label} links #{type} #{id}"
      whole = WHOLE_BUILDING_TYPES.include?(type)
      if building.nil?
        return whole ? "#{links}, but the file has no Building that BOSS can model (#{MODELED_BUILDING_TEXT} must exist and have an ID)." : nil
      end
      return nil if building.covers?(premise)

      only = "BOSS models only Building #{building.id} (#{MODELED_BUILDING_TEXT})"
      if whole
        return "#{links}, but the file has no #{type} with that ID; #{only}." if !element_with_id?(type, id, document)
        return "#{links}, but #{only}." if type == 'Building'

        own_id, building_ids = type == 'Site' ? [building.site_id, building.site_building_ids] : [building.facility_id, building.facility_building_ids]
        if !own_id.nil? && id == own_id
          ids = building_ids.map { |building_id| building_id || 'a Building without an ID' }
          return "#{links}, which holds #{ids.length} buildings (#{ids.join(', ')}); #{only}."
        end
        return "#{links}, but #{only}, which is in #{own_id.nil? ? "another #{type}" : "#{type} #{own_id}"}."
      end
      return nil if !['Section', 'Space', 'ThermalZone'].include?(type)

      other = building_id(premise, document)
      other.nil? || other == building.id ? nil : "#{links}, which is in Building #{other}; #{only}."
    end
    private_class_method :identity_problem

    # Whether the document has a type element (by local name) with this ID.
    def self.element_with_id?(type, id, document)
      !REXML::XPath.first(document, "//*[local-name()='#{type}'][@ID='#{id}']").nil?
    end
    private_class_method :element_with_id?
  end
end
