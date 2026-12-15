# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'BOSS/constants'
require 'BOSS/external_measure_repo_manager'
require 'BOSS/hvac_configuration_matcher'

module BOSS
  # Builds the OSW step for a matched HvacConfigurationMatcher result, binding its premises to model zones.
  #
  # Role: step 2 of BaselineHvacPlanner#plan (step 1 is HvacConfigurationMatcher#match).
  # In: one configuration (a matcher Result whose premises the planner has merged), the operation,
  #   the standards template, and optionally the exact model zone names.
  # Out: a Binding. :bound carries one apply_hvac_topology_to_zone_scope step; any other status
  #   carries the reason, and the planner then falls back.
  # Called by: BaselineHvacPlanner#plan only, once per conditioning or ventilation configuration.
  #   It does not log; the planner reports what it returns.
  # Flowchart (overview): docs/L200-baseline-HVAC-flowcharts/l200_flow_0_overview.mmd.
  #
  # BOSS baseline geometry is generated (create_bar_from_building_type_ratios), so model zones
  # have no BuildingSync IDs. Whole-building premises resolve to every model zone at run time
  # through buildingsync-measures-gem apply_hvac_topology_to_zone_scope. Other premises bind only
  # when the caller passes the exact model zone names; otherwise they return :missing_input.
  # The planner has already checked that whole-building premises are the modeled building
  # (PremisesScope.identity_problems); build checks their type only.
  class HvacStepBuilder
    BINDING_MEASURE = 'apply_hvac_topology_to_zone_scope'
    PACKAGED_VAV = 'hvac_packaged_rooftop_vav_hw_reheat'
    WHOLE_BUILDING_PREMISES = ['Building', 'Site', 'Facility'].freeze
    # Templates the split HVAC measures support. BaselineHvacPlanner#plan checks the template against
    # this list before step 1 and falls back when it is not here; build raises for any other.
    STANDARDS_TEMPLATES = ['DOE Ref Pre-1980', 'DOE Ref 1980-2004', '90.1-2004', '90.1-2007', '90.1-2010',
                           '90.1-2013', '90.1-2016', '90.1-2019'].freeze
    OPERATIONS = ['create', 'replace'].freeze
    # Topology measures whose operation choice offers only 'create' (mirrors the measures' operation
    # choices; hvac_heating_with_terminal_cooling measure.rb:19-20).
    CREATE_ONLY_MEASURES = [HvacConfigurationMatcher::TERMINAL_COOLING_MEASURE].freeze

    Binding = Struct.new(:status, :step, :messages, keyword_init: true)

    # @param result [HvacConfigurationMatcher::Result]
    # @param operation [String] 'create' or 'replace'
    # @param standards_template [String] one of STANDARDS_TEMPLATES
    # @param zone_names [Array<String>, nil] exact model zone names for the result's premises;
    #   when given, the step uses zone_scope explicit_zone_names instead of all_model_zones
    # @return [Binding] status :bound with an OSW step spec, or the reason it cannot bind (:not_mappable
    #   for an operation other than 'create' on a CREATE_ONLY_MEASURES measure)
    def build(result, operation:, standards_template:, zone_names: nil)
      raise ArgumentError, "Unsupported operation '#{operation}'" if !OPERATIONS.include?(operation)
      if !STANDARDS_TEMPLATES.include?(standards_template)
        raise ArgumentError, "Unsupported standards_template '#{standards_template}'"
      end
      if !zone_names.nil? && (zone_names.empty? || !zone_names.all? { |name| name.is_a?(String) && !name.strip.empty? })
        raise ArgumentError, 'zone_names must be a non-empty array of non-empty strings'
      end
      return Binding.new(status: result.status, step: nil, messages: result.messages) if result.status != :match

      if operation != 'create' && CREATE_ONLY_MEASURES.include?(result.measure)
        return Binding.new(status: :not_mappable, step: nil,
                           messages: ["#{result.measure} can only create HVAC in zones that have none apart from a DOAS; " \
                                      "operation '#{operation}' is not supported."])
      end
      return Binding.new(status: :bound, step: step(result, operation, standards_template, zone_names), messages: []) if zone_names

      unbound = result.premises.reject { |premise| WHOLE_BUILDING_PREMISES.include?(premise[:type]) }
      if result.premises.empty? || !unbound.empty?
        refs = unbound.map { |premise| "#{premise[:type]} #{premise[:id]}" }
        return Binding.new(
          status: :missing_input, step: nil,
          messages: ["#{result.configuration} links #{refs.empty? ? 'no premises' : refs.join(', ')}; " \
                     'only whole-building premises can be bound to generated baseline zones.']
        )
      end

      Binding.new(status: :bound, step: step(result, operation, standards_template, nil), messages: [])
    end

    private

    # The wrapper loads its sibling topology measure and rejects unknown arguments. Older
    # installations can still build the existing single-configuration, plant-empty baseline.
    def keyed_pvav?
      manager = ExternalMeasureRepoManager.new
      roots = manager.local_measure_directories + manager.resolved_measure_directories
      root = roots.find { |dir| File.file?(File.join(dir, BINDING_MEASURE, 'measure.rb')) }
      return false unless root

      metadata = File.join(root, PACKAGED_VAV, 'measure.xml')
      File.file?(metadata) && REXML::Document.new(File.read(metadata)).elements['measure/arguments/argument[name="heating_plant_id"]']
    end

    def step(result, operation, standards_template, zone_names)
      scope = zone_names ? { zone_scope: 'explicit_zone_names', zone_names_json: JSON.generate(zone_names.uniq) } : { zone_scope: 'all_model_zones' }
      arguments = { topology_measure: result.measure, operation: operation, **scope, standards_template: standards_template }
      extra = result.measure_arguments || {}
      if operation == 'create' && result.measure == PACKAGED_VAV && result.plant_ids&.key?(:heating_plant) && keyed_pvav?
        extra = extra.merge('heating_plant_id' => result.plant_ids.fetch(:heating_plant))
      end
      arguments[:topology_arguments_json] = JSON.generate(extra) if !extra.empty?
      { measure_dir_name: BINDING_MEASURE, arguments: arguments }
    end
  end
end
