# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'

module BOSS
  # Normalizes LinkedPremises references, so the selector's pairing and the planner's merge read
  # the same scope. Premises are [{ type: 'Section', id: 'Section-1' }, ...].
  #
  # This is the single seam for premises scope: the modeled-building helper (fix-plan item 4) that
  # replaces the document-wide //Building lookups below goes here, not into its callers.
  module PremisesScope
    # Premise types that cover a whole building (as HvacTargetBinder::WHOLE_BUILDING_PREMISES binds them).
    WHOLE_BUILDING_TYPES = ['Building', 'Site', 'Facility'].freeze

    # @return [Array<Hash>] premises, or one Building premise when Section links cover the building
    def self.normalize(premises, document)
      linked_buildings = premises.select { |premise| premise[:type] == 'Building' }
      if linked_buildings.length == 1 && premises.length > 1
        # A Building link already covers that building's Sections.
        building_id = linked_buildings.first[:id]
        section_ids = REXML::XPath.match(document, "//*[local-name()='Building'][@ID='#{building_id}']" \
                                                   "/*[local-name()='Sections']/*[local-name()='Section']/@ID").map(&:value)
        others = premises - linked_buildings
        return linked_buildings if others.all? { |premise| premise[:type] == 'Section' && section_ids.include?(premise[:id]) }
      end
      building_id = covered_building_id(premises, document)
      building_id ? [{ type: 'Building', id: building_id }] : premises
    end

    # @return [String, nil] the building ID when every premise is a Section of the one
    #   building and they include its 'Whole building' section or all of its other
    #   non-empty sections
    def self.covered_building_id(premises, document)
      return nil if premises.empty? || !premises.all? { |premise| premise[:type] == 'Section' }

      buildings = REXML::XPath.match(document, "//*[local-name()='Building'][@ID]")
      return nil if buildings.length != 1

      sections = REXML::XPath.match(buildings.first, "*[local-name()='Sections']/*[local-name()='Section'][@ID]")
      section_ids = sections.map { |section| section.attributes['ID'] }
      linked = premises.map { |premise| premise[:id] }
      return nil if !(linked - section_ids).empty?

      whole, parts = sections.partition do |section|
        REXML::XPath.first(section, "*[local-name()='SectionType']")&.text == 'Whole building'
      end
      whole_linked = whole.any? { |section| linked.include?(section.attributes['ID']) }
      parts_linked = !parts.empty? && parts.all? do |section|
        section.elements.empty? || linked.include?(section.attributes['ID'])
      end
      whole_linked || parts_linked ? buildings.first.attributes['ID'] : nil
    end

    # Normalized premises in a stable order, for comparing two scopes; nil when there are none.
    # @return [Array<Hash>, nil]
    def self.key(premises, document)
      return nil if premises.empty?

      normalize(premises.uniq, document).sort_by { |premise| [premise[:type], premise[:id]] }
    end

    # A 'Whole building' Section covers the whole building, not a part of it.
    def self.whole_building_section?(premise, document)
      premise[:type] == 'Section' &&
        REXML::XPath.first(document, "//*[local-name()='Section'][@ID='#{premise[:id]}']/*[local-name()='SectionType']")&.text ==
          'Whole building'
    end

    # Whether two scopes can share zones: they link the same premise, or one links a whole-building
    # premise (a Building, its 'Whole building' Section, or a Site or Facility, which the binder also
    # binds to every model zone; HvacTargetBinder::WHOLE_BUILDING_PREMISES) and the other links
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
  end
end
