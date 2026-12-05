# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/hvac_topology_selector'
require 'BOSS/hvac_target_binder'

module BOSS
  # Decides whether the baseline builds HVAC from split topology measures or keeps
  # create_typical_building_from_model HVAC.
  #
  # Every binder step resolves to all model zones, so a topology plan allows one
  # conditioning configuration plus, for zone-equipment configurations only, one
  # ventilation configuration (DOAS create rejects zones already on an air loop).
  # Results with the same measure and measure arguments are one configuration. Its
  # Section links count as whole-building when they cover the building's sections.
  class BaselineHvacPlanner
    SIZING_MEASURE = 'apply_standard_hvac_sizing_and_efficiency'
    VENTILATION_MEASURES = HvacTopologySelector::VENTILATION_MEASURES.values.map(&:last).freeze
    ZONE_EQUIPMENT_MEASURES = ['hvac_ptac', 'hvac_pthp', 'hvac_four_pipe_fan_coil', 'hvac_vrf'].freeze
    RECOVERY_MEASURE = HvacTopologySelector::RECOVERY_MEASURE
    HRV_TYPE = 'Heat recovery ventilator'
    # An audited HRV has no latent recovery. Latent 0 is the only modify_existing_heat_recovery
    # setting that stays physical on ComStock and 90.1 exchangers: the measure leaves the 75%-flow
    # normalization table inconsistent, and 0 times any table value is 0. For the same reason there is
    # no ERV step: comstock_erv gives part-flow effectiveness above 1, so an audited ERV keeps
    # ComStock's climate-zone HRV/ERV choice until the gem measure rebuilds the table.
    HRV_STEP = { measure_dir_name: 'modify_existing_heat_recovery',
                 arguments: { target_heat_exchanger_names: '*', effectiveness_metric: 'latent_effectiveness',
                              effectiveness: 0.0 } }.freeze
    RECOVERY_HOST_MEASURES = ['hvac_packaged_rooftop_ac', 'hvac_packaged_rooftop_heat_pump', 'hvac_warm_air_furnace',
                              'hvac_packaged_rooftop_vav_hw_reheat', 'hvac_vav_hw_reheat'].freeze
    # These hosts build one air loop per zone. ComStock skips loops that serve only Kitchen or Dining
    # zones (comstock measure.rb:91-98), so those zones get no recovery. The VAV and PVAV hosts build
    # one loop for all zones, so ComStock covers them.
    PER_ZONE_RECOVERY_HOSTS = ['hvac_packaged_rooftop_ac', 'hvac_packaged_rooftop_heat_pump', 'hvac_warm_air_furnace'].freeze
    # Standards building types with Kitchen or Dining space types in every 90.1 template; the
    # restaurant types are excluded from ComStock recovery altogether (selector).
    KITCHEN_DINING_BUILDING_TYPES = ['PrimarySchool', 'SecondarySchool', 'Hospital', 'LargeHotel', 'SuperMarket'].freeze

    WARN_BASES = [:policy, :approximation].freeze

    # messages are the fallback reasons (empty on a topology plan). notes are the selector results
    # worth reporting on either path: non-blocking records, and matches that carry a basis or a message.
    Plan = Struct.new(:status, :steps, :messages, :notes, keyword_init: true) do
      def initialize(notes: [], **members)
        super(notes:, **members)
      end

      def topology? = status == :topology

      # Notes deduplicated by configuration, status, basis and text, listing every record ID.
      # A match on a fallback plan built nothing, so it is marked as not applied.
      # @return [Array<Hash>] { level: :info | :warn, basis:, applied:, text: }
      def note_entries
        notes.group_by { |n| [n.configuration || n.hvac_system_id, n.status, n.basis, n.messages] }.map do |(label, status, basis, messages), members|
          applied = members.first.status != :match || topology?
          kind = [status, basis].compact.join(', ')
          ids = members.flat_map(&:record_ids).uniq
          text = "#{label} (#{kind}; #{ids.join(', ')}): #{messages.join(' ')}"
          text += ' (not applied)' unless applied
          { level: WARN_BASES.include?(basis) ? :warn : :info, basis:, applied:, text: }
        end
      end
    end

    # @param selector [HvacTopologySelector, nil] defaults to one built with allow_approximations and building_type
    # @param allow_approximations [Boolean] whether records BOSS accepts by policy or as an
    #   approximation are allowed; when false they keep the mapping doc's blocking status
    # @param building_type [String, nil] the standards building type BOSS passes to create_typical
    def initialize(selector: nil, binder: HvacTargetBinder.new, allow_approximations: true, building_type: nil)
      @building_type = building_type.is_a?(String) ? building_type : nil
      @selector = selector || HvacTopologySelector.new(allow_approximations:, building_type: @building_type)
      @binder = binder
    end

    # @param hvac_systems [REXML::Element, nil] the facility HVACSystems element
    # @param standards_template [String] baseline create_typical template
    # @param operation [String] binder operation for the conditioning step; ventilation is always created
    # @param include_system_ids [Array<String>, nil] when given, only these HVACSystems are planned
    # @param exclude_system_ids [Array<String>] HVACSystems left out, such as proposed scenario systems
    # @return [Plan] :topology with ordered OSW steps, or :fallback with the reasons
    def plan(hvac_systems, standards_template, operation: 'create', include_system_ids: nil, exclude_system_ids: [])
      return fallback(['No HVACSystems in the facility.']) if hvac_systems.nil?

      if !HvacTargetBinder::STANDARDS_TEMPLATES.include?(standards_template)
        return fallback(["Template '#{standards_template}' is not supported by the split HVAC measures " \
                         "(#{HvacTargetBinder::STANDARDS_TEMPLATES.join(', ')})."])
      end

      results = @selector.select(hvac_systems).select do |result|
        (include_system_ids.nil? || include_system_ids.include?(result.hvac_system_id)) &&
          !exclude_system_ids.include?(result.hvac_system_id)
      end
      return fallback(['No HVACSystem records.']) if results.empty?

      # Notes are collected before merge, which keeps only the first member of a group.
      notes = results.select { |result| !result.blocking? || (result.status == :match && (result.basis || !result.messages.empty?)) }
      matches = results.select { |result| result.status == :match }
      blocking = results.select { |result| result.status != :match && result.blocking? }
      return fallback(blocking.map { |result| describe(result, result.status, result.messages) }, notes) if !blocking.empty?

      recovery, results = matches.partition { |result| result.measure == RECOVERY_MEASURE }
      groups = results.group_by { |result| [result.measure, result.measure_arguments || {}] }.values
                      .map { |members| merge(members, hvac_systems) }
      ventilation, conditioning = groups.partition { |result| VENTILATION_MEASURES.include?(result.measure) }
      problems = []
      if conditioning.empty?
        only_notes = ventilation.empty? && recovery.empty?
        problems << "Expected one conditioning configuration, found 0#{'; the HVAC records carry only notes' if only_notes}."
      elsif conditioning.length > 1
        problems << "Expected one conditioning configuration, found #{conditioning.length}; " \
                    'zone-level binding is not supported.'
      end
      problems << "Expected at most one ventilation configuration, found #{ventilation.length}." if ventilation.length > 1
      if !ventilation.empty? && conditioning.length == 1 && !ZONE_EQUIPMENT_MEASURES.include?(conditioning.first.measure)
        problems << "#{ventilation.first.configuration} cannot be added to zones served by " \
                    "#{conditioning.first.configuration} air loops."
      end
      problems += recovery_problems(recovery, results, conditioning, ventilation, hvac_systems) if !recovery.empty?
      return fallback(problems, notes) if !problems.empty?

      bindings = conditioning.map { |result| [result, @binder.bind(result, operation:, standards_template:)] } +
                 ventilation.map { |result| [result, @binder.bind(result, operation: 'create', standards_template:)] }
      unbound = bindings.reject { |_, binding| binding.status == :bound }
      if !unbound.empty?
        return fallback(unbound.map { |result, binding| describe(result, binding.status, binding.messages) }, notes)
      end

      sizing_step = { measure_dir_name: SIZING_MEASURE, arguments: { standards_template: } }
      steps = bindings.map { |_, binding| binding.step } + [sizing_step]
      # ComStock's guard always triggers its own sizing run here, because nothing in this chain
      # hard-sets ControllerOutdoorAir max OA. That run comes after the sizing step and before ComStock
      # adds recovery, so from then on the model's attached sizing results are ComStock's.
      steps << { measure_dir_name: RECOVERY_MEASURE, arguments: {} } if !recovery.empty?
      # recovery_problems guarantees every air loop is an audited-recovery host loop, so HRV_STEP's
      # '*' retunes the 90.1 code exchangers on those loops too, on purpose.
      steps << HRV_STEP if recovery.any? { |r| r.measure_arguments['ventilation_type'] == HRV_TYPE }
      Plan.new(status: :topology, steps:, messages: [], notes: kitchen_dining_notes(notes, recovery, conditioning.first))
    end

    # @return [Array<String>] HVACSystem IDs that measures name as alternatives or modified systems
    def self.proposed_system_ids(hvac_systems)
      return [] if hvac_systems.nil?

      system_ids = _system_ids(hvac_systems)
      refs = REXML::XPath.match(
        hvac_systems.document,
        "//*[local-name()='Measure']/*[local-name()='TypeOfMeasure']//" \
        "*[local-name()='AlternativeSystemReplacement' or local-name()='ModifiedSystem']/@IDref"
      ).map(&:value)
      refs.uniq & system_ids
    end

    def self._system_ids(hvac_systems)
      REXML::XPath.match(hvac_systems, "*[local-name()='HVACSystem']/@ID").map(&:value)
    end

    # @return [Array<Hash>] premises, or one Building premise when Section links cover the building
    def self.normalize_premises(premises, document)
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

    private

    # ComStock recovery is model-wide, so it must cover every conditioning delivery of one
    # supported air-loop configuration with the same whole-building scope.
    def recovery_problems(recovery, results, conditioning, ventilation, hvac_systems)
      host = conditioning.first
      return [] if conditioning.length != 1

      problems = []
      problems << 'Recovery ventilation cannot be combined with separate ventilation equipment.' if !ventilation.empty?
      if recovery.map { |r| r.measure_arguments['ventilation_type'] }.uniq.length > 1
        problems << 'Mixed heat and energy recovery ventilators are not supported; ComStock recovery is model-wide.'
      end
      if !RECOVERY_HOST_MEASURES.include?(host.measure)
        problems << "Recovery ventilation is not supported with #{host.configuration}."
      end
      scope = merge(recovery, hvac_systems).premises
      if scope != host.premises || scope.length != 1 || scope.first[:type] != 'Building'
        problems << 'Recovery ventilation and conditioning must both serve the whole building.'
      end
      covered = recovery.flat_map { |r| r.record_ids.drop(1).map { |id| [r.hvac_system_id, id] } }
      deliveries = results.reject { |r| VENTILATION_MEASURES.include?(r.measure) }
                          .map { |r| [r.hvac_system_id, r.record_ids.first] }
      uncovered = deliveries - covered
      if !uncovered.empty?
        problems << "Recovery ventilation does not serve deliveries #{uncovered.map(&:last).join(', ')}."
      end
      problems
    end

    # With one packaged unit per zone in a building type that has Kitchen or Dining zones, say that
    # those zones get no recovery. The recovery notes are replaced with copies; nothing is mutated.
    def kitchen_dining_notes(notes, recovery, host)
      return notes if recovery.empty? || !KITCHEN_DINING_BUILDING_TYPES.include?(@building_type) ||
                      !PER_ZONE_RECOVERY_HOSTS.include?(host.measure)

      sentence = "With one packaged unit per zone, the #{@building_type} kitchen and dining zones have no audited recovery."
      notes.map do |note|
        next note unless recovery.include?(note)

        note.dup.tap { |copy| copy.messages = note.messages + [sentence] }
      end
    end

    def merge(members, hvac_systems)
      merged = members.first.dup
      merged.premises = self.class.normalize_premises(members.flat_map { |member| member.premises || [] }.uniq,
                                                      hvac_systems.document)
      merged
    end

    def fallback(messages, notes = [])
      Plan.new(status: :fallback, steps: [], messages:, notes:)
    end

    def describe(result, status, messages)
      label = result.configuration || result.hvac_system_id || 'HVACSystem'
      "#{label} (#{status}): #{messages.join(' ')}"
    end
  end
end
