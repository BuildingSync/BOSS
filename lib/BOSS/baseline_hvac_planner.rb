# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/boss_logger'
require 'BOSS/hvac_configuration_matcher'
require 'BOSS/hvac_step_builder'
require 'BOSS/premises_scope'

module BOSS
  # Decides whether the baseline builds HVAC from split topology measures or keeps
  # create_typical_building_from_model HVAC.
  #
  # Role: the whole baseline-HVAC pipeline. #plan runs step 1 (HvacConfigurationMatcher#match) and
  # step 2 (HvacStepBuilder#build), with the checks between and after them. Its stages, in order,
  # are private methods: check_inputs, match, exclude_proposed, collect_notes, check_matches, group,
  # check_compatibility, build_steps and add_sizing_and_recovery. A stage that finds a reason to
  # fall back ends the plan there (fall_back!).
  # Logging: #plan logs one planning block to BOSS.BOSS_logger in the populate-block style of
  #   osw_arg_populator.rb: one '- <stage>...' line per logged stage, the matched records and notes, and
  #   any fallback reasons. match and collect_notes log no line of their own; check_matches reports
  #   them as 'matching HVAC records', after exclude_proposed, and lists only the records that remain.
  #   When a stage raises, the block logged so far ends with the error. The matcher and step builder
  #   do not log.
  # In: the facility HVACSystems element, the standards template, the HVACSystem IDs to leave out
  #   (proposed systems), and the modeled building (PremisesScope).
  # Out: a Plan. :topology carries the ordered OSW steps (one per configuration, then sizing and any
  #   recovery steps); :fallback carries the reasons. Both carry the notes.
  # Called by: Boss.plan_baseline_hvac (boss.rb), which also calls proposed_system_ids. Boss puts the
  #   steps in the baseline OSW and writes the plan under hvac in baseline/baseline_report.json.
  # Flowchart: docs/L200-baseline-HVAC-flowcharts/l200_flow_2_planner.mmd.
  #
  # Every step-builder step resolves to all model zones, so a topology plan allows one
  # conditioning configuration plus, only when it builds no air loop (Result#air_loop nil), one
  # ventilation configuration (DOAS create rejects zones already on an air loop).
  # Results with the same measure and measure arguments are one configuration.
  # Premises that cover the modeled building count as that Building (PremisesScope).
  class BaselineHvacPlanner
    SIZING_MEASURE = 'apply_standard_hvac_sizing_and_efficiency'
    VENTILATION_MEASURES = HvacConfigurationMatcher::VENTILATION_MEASURES.values.map(&:last).freeze
    TERMINAL_COOLING_MEASURE = HvacConfigurationMatcher::TERMINAL_COOLING_MEASURE
    RECOVERY_MEASURE = HvacConfigurationMatcher::RECOVERY_MEASURE
    HRV_TYPE = 'Heat recovery ventilator'
    # An audited HRV has no latent recovery. Latent 0 is the only modify_existing_heat_recovery
    # setting that stays physical on ComStock and 90.1 exchangers: the measure leaves the 75%-flow
    # normalization table inconsistent, and 0 times any table value is 0. For the same reason there is
    # no ERV step: comstock_erv gives part-flow effectiveness above 1, so an audited ERV keeps
    # ComStock's climate-zone HRV/ERV choice until the gem measure rebuilds the table.
    HRV_STEP = { measure_dir_name: 'modify_existing_heat_recovery',
                 arguments: { target_heat_exchanger_names: '*', effectiveness_metric: 'latent_effectiveness',
                              effectiveness: 0.0 } }.freeze
    # Standards building types with Kitchen or Dining space types in every 90.1 template; the
    # restaurant types are excluded from ComStock recovery altogether (matcher).
    KITCHEN_DINING_BUILDING_TYPES = ['PrimarySchool', 'SecondarySchool', 'Hospital', 'LargeHotel', 'SuperMarket'].freeze

    WARN_BASES = [:policy, :approximation, :unused].freeze
    # hvac_heating_with_terminal_cooling heating sources whose PTACs supply the outdoor air when no DOAS
    # or ventilation-only configuration is planned (gem measure.rb:93-97).
    BASEBOARD_HEATING_SOURCES = ['electric_baseboard', 'hot_water_baseboard'].freeze
    # The pinned measure gives the baseboard heating priority 1 and the ventilating PTAC, whose heating
    # coil is an always-off placeholder, priority 2, so the PTAC's outdoor air reaches the zone after the
    # baseboard has heated (buildingsync-measures-gem#12, measure.rb:170-185 at the pinned commit). A DOAS
    # or ventilation-only step after the measure puts its terminal first and takes the PTACs' outdoor air.
    # Remove this note with the pin bump that includes the fix.
    BASEBOARD_PRIORITY_NOTE = 'With no DOAS or ventilation-only configuration, the cooling-only PTACs supply the outdoor air, ' \
                              'and the pinned buildingsync-measures-gem gives the baseboards heating priority: the PTACs ' \
                              'bring in outdoor air after the baseboards have heated, and their heating coils do not run, ' \
                              'so the zones can be under-heated (BuildingSync/buildingsync-measures-gem#12).'
    BASEBOARD_PRIORITY_STRICT = 'BOSS builds this pair without a DOAS or ventilation-only system only when approximations are allowed.'
    # Records that make a file detailed rather than family-level (detailed_records?).
    DETAILED_RECORD_PATHS = (['HeatingAndCoolingSystems/Deliveries/Delivery', 'OtherHVACSystems/OtherHVACSystem'] +
                             HvacConfigurationMatcher::SOURCE_AND_PLANT_PATHS.values).map { |path| "HVACSystem/#{path}" }.freeze
    private_constant :DETAILED_RECORD_PATHS

    # The group stage's output. grouped is the non-recovery matches before merging; conditioning and
    # ventilation are merged configurations; recovery is the recovery matches and recovery_scope their merge.
    Groups = Struct.new(:grouped, :conditioning, :ventilation, :recovery, :recovery_scope, keyword_init: true)
    private_constant :Groups

    # messages are the fallback reasons (empty on a topology plan). notes are the matcher results
    # worth reporting on either path: non-blocking records, and matches that carry a basis or a message;
    # check_compatibility adds copies of matches for approximations that depend on the whole plan.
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

    # @param matcher [HvacConfigurationMatcher, nil] defaults to one built with allow_approximations and building_type.
    #   An injected matcher keeps its own flag, so pass the same allow_approximations to both: the planner
    #   uses its flag for plan-level approximations (approximation_notes)
    # @param allow_approximations [Boolean] whether records BOSS accepts by policy or as an
    #   approximation are allowed; when false they keep the mapping doc's blocking status
    # @param building_type [String, nil] the standards building type BOSS passes to create_typical
    def initialize(matcher: nil, step_builder: HvacStepBuilder.new, allow_approximations: true, building_type: nil)
      @allow_approximations = allow_approximations
      @building_type = building_type.is_a?(String) ? building_type : nil
      @matcher = matcher || HvacConfigurationMatcher.new(allow_approximations:, building_type: @building_type)
      @step_builder = step_builder
    end

    # @param hvac_systems [REXML::Element, nil] the facility HVACSystems element
    # @param standards_template [String] baseline create_typical template
    # @param operation [String] step-builder operation for the conditioning step; ventilation is always created
    # @param include_system_ids [Array<String>, nil] when given, only these HVACSystems are planned
    # @param exclude_system_ids [Array<String>] HVACSystems left out, such as proposed scenario systems
    # @param building [PremisesScope::ModeledBuilding, REXML::Element, nil] the building BOSS models; boss.rb
    #   passes BuildingSyncReader#building_xml; defaults to the same first Facility / Site / Building lookup on
    #   hvac_systems' document; nil means none
    # @return [Plan] :topology with ordered OSW steps, or :fallback with the reasons
    def plan(hvac_systems, standards_template, operation: 'create', include_system_ids: nil, exclude_system_ids: [],
             building: PremisesScope.modeled_building(hvac_systems))
      @log = []
      building = PremisesScope::ModeledBuilding.coerce(building)
      # Each stage returns its result, or ends the plan with fall_back! (thrown to this catch).
      plan = catch(:fallback) do
        check_inputs(hvac_systems, standards_template)
        results = exclude_proposed(match(hvac_systems, building, include_system_ids, exclude_system_ids),
                                   hvac_systems, include_system_ids, exclude_system_ids)
        notes = collect_notes(results)
        matches = check_matches(results, notes)
        groups = group(matches, hvac_systems.document, building)
        notes = check_compatibility(groups, matches, hvac_systems.document, building, notes)
        steps = build_steps(groups, operation, standards_template, notes)
        steps = add_sizing_and_recovery(steps, groups.recovery, standards_template)
        Plan.new(status: :topology, steps:, messages: [],
                 notes: kitchen_dining_notes(notes, groups.recovery, groups.conditioning.first))
      end
      log_plan(plan)
      plan
    rescue StandardError => e
      log_plan(nil, e)
      raise
    end

    # The measure elements that name a system as proposed.
    PROPOSED_REFS_XPATH = "//*[local-name()='Measure']/*[local-name()='TypeOfMeasure']//" \
                          "*[local-name()='AlternativeSystemReplacement' or local-name()='ModifiedSystem' or " \
                          "local-name()='AlternativeSystemAdded']"
    # Records inside an HVACSystem that a measure can name as proposed. exclude_proposed leaves out only
    # whole HVACSystems, so a proposed one of these in a planned HVACSystem makes the plan fall back.
    PROPOSED_RECORD_PATHS = { 'Delivery' => 'HeatingAndCoolingSystems/Deliveries/Delivery',
                              'OtherHVACSystem' => 'OtherHVACSystems/OtherHVACSystem' }.freeze
    # Added to that fallback reason when the measure modifies the existing record in place.
    IN_PLACE_HINT = '; for a record modified in place (ExistingSystemAffected and ModifiedSystem with the same ID), ' \
                    'give the modified record its own ID as well'
    private_constant :PROPOSED_RECORD_PATHS, :IN_PLACE_HINT

    # @return [Array<String>] HVACSystem IDs that measures name as alternatives, additions or modified systems
    def self.proposed_system_ids(hvac_systems)
      return [] if hvac_systems.nil?

      system_ids = _system_ids(hvac_systems)
      refs = REXML::XPath.match(hvac_systems.document, "#{PROPOSED_REFS_XPATH}/@IDref").map(&:value)
      refs.uniq & system_ids
    end

    def self._system_ids(hvac_systems)
      REXML::XPath.match(hvac_systems, "*[local-name()='HVACSystem']/@ID").map(&:value)
    end

    # @return [Array<Hash>] premises covering the modeled building become that Building (see PremisesScope)
    def self.normalize_premises(premises, document, **options) = PremisesScope.normalize(premises, document, **options)

    # @return [String, nil] the modeled building ID when the Section premises cover it (see PremisesScope)
    def self.covered_building_id(premises, document, **options) = PremisesScope.covered_building_id(premises, document, **options)

    private

    # Stage: the facility has HVACSystems and the template is one the split HVAC measures support.
    def check_inputs(hvac_systems, standards_template)
      log_stage('checking inputs')
      fall_back!(['No HVACSystems in the facility.'], level: :info) if hvac_systems.nil?
      count = self.class._system_ids(hvac_systems).length
      systems = "#{count} HVACSystem#{'s' if count != 1}"
      supported = HvacStepBuilder::STANDARDS_TEMPLATES.include?(standards_template)
      log_detail(supported ? "#{systems}; template #{standards_template} (supported)" : systems)
      log_detail("building type: #{@building_type || 'none'}")
      return if supported

      fall_back!(["Template '#{standards_template}' is not supported by the split HVAC measures " \
                  "(#{HvacStepBuilder::STANDARDS_TEMPLATES.join(', ')})."],
                 level: detailed_records?(hvac_systems) ? :warn : :info)
    end

    # Stage: step 1, one Result per Delivery and per OtherHVACSystem, a system-level Result for an
    # HVACSystem without them, and note Results (economizer folds, unreferenced sources and plants).
    # Cross-HVACSystem pairing hints name only the HVACSystems exclude_proposed keeps (nil when it
    # keeps every one).
    def match(hvac_systems, building, include_system_ids, exclude_system_ids)
      system_ids = if !include_system_ids.nil? || !exclude_system_ids.empty?
                     HvacConfigurationMatcher::Context.nodes(hvac_systems, 'HVACSystem').map { |sys| sys.attributes['ID'] }
                                                      .select { |id| planned?(id, include_system_ids, exclude_system_ids) }
                   end
      @matcher.match(hvac_systems, building:, system_ids:)
    end

    # Stage: leave out the results of proposed systems (exclude_system_ids) and, when
    # include_system_ids is given, of every HVACSystem not in it. Falls back when a measure names a
    # Delivery or OtherHVACSystem inside a planned HVACSystem as proposed (proposed_record_problems).
    def exclude_proposed(results, hvac_systems, include_system_ids, exclude_system_ids)
      log_stage('excluding proposed systems')
      kept = results.select { |result| planned?(result.hvac_system_id, include_system_ids, exclude_system_ids) }
      excluded = results.map(&:hvac_system_id).uniq - kept.map(&:hvac_system_id)
      log_detail('none') if excluded.empty?
      reasons = excluded.map do |id|
        "#{id || 'an HVACSystem without an ID'} (#{exclusion_reasons(id, hvac_systems, include_system_ids, exclude_system_ids)})"
      end
      reasons.each { |reason| log_detail("excluded #{reason}") }
      if kept.empty?
        fall_back!([excluded.empty? ? 'No HVACSystem records.' : "No HVACSystem left to plan: #{reasons.join(', ')}."], level: :info)
      end
      problems = proposed_record_problems(hvac_systems, include_system_ids, exclude_system_ids)
      fall_back!(problems) if !problems.empty?
      kept
    end

    # A Delivery or OtherHVACSystem that a measure names as proposed, inside an HVACSystem the plan
    # keeps: planning that HVACSystem would build the proposed record into the baseline. Proposed
    # HeatingSource, CoolingSource and plant records are not checked.
    # @return [Array<String>] one fallback reason per such record
    def proposed_record_problems(hvac_systems, include_system_ids, exclude_system_ids)
      refs = REXML::XPath.match(hvac_systems.document, self.class::PROPOSED_REFS_XPATH)
      return [] if refs.empty?

      HvacConfigurationMatcher::Context.nodes(hvac_systems, 'HVACSystem').flat_map do |system|
        system_id = system.attributes['ID']
        next [] if !planned?(system_id, include_system_ids, exclude_system_ids)

        label = system_id ? "HVACSystem #{system_id}" : 'an HVACSystem without an ID'
        PROPOSED_RECORD_PATHS.flat_map do |kind, path|
          HvacConfigurationMatcher::Context.nodes(system, path).filter_map do |record|
            id = record.attributes['ID']
            measures = id.nil? ? [] : proposing_measures(refs, id)
            next if measures.empty?

            "Proposed #{kind} #{id} (#{measures.join('; ')}) is part of #{label}, " \
              'which is planned; BOSS leaves out only whole HVACSystems, so put proposed records in their own HVACSystem' \
              "#{IN_PLACE_HINT if modified_in_place?(refs, id)}."
          end
        end
      end
    end

    # Each measure element in refs that names id, as "AlternativeSystemReplacement in Measure-3".
    def proposing_measures(refs, id)
      refs.select { |ref| ref.attributes['IDref'] == id }.map do |ref|
        "#{ref.name} in #{REXML::XPath.first(ref, "ancestor::*[local-name()='Measure'][1]")&.attributes&.[]('ID')}"
      end.uniq
    end

    # Whether a ModifiedSystem in refs names id and an ExistingSystemAffected beside it names id too:
    # the measure modifies the existing record in place instead of naming a separate modified record.
    def modified_in_place?(refs, id)
      refs.any? do |ref|
        ref.name == 'ModifiedSystem' && ref.attributes['IDref'] == id &&
          REXML::XPath.match(ref.parent, "*[local-name()='ExistingSystemAffected']/@IDref").any? { |attr| attr.value == id }
      end
    end

    def planned?(id, include_system_ids, exclude_system_ids)
      (include_system_ids.nil? || include_system_ids.include?(id)) && !exclude_system_ids.include?(id)
    end

    # Why exclude_proposed left an HVACSystem out: each measure element that names it as proposed
    # ("AlternativeSystemReplacement in Measure-3"), and whether include_system_ids leaves it out.
    def exclusion_reasons(id, hvac_systems, include_system_ids, exclude_system_ids)
      reasons = []
      if exclude_system_ids.include?(id)
        measures = proposing_measures(REXML::XPath.match(hvac_systems.document, self.class::PROPOSED_REFS_XPATH), id)
        reasons += measures.empty? ? ['in exclude_system_ids'] : measures
      end
      reasons << 'not in include_system_ids' if !include_system_ids.nil? && !include_system_ids.include?(id)
      reasons.join('; ')
    end

    # Stage: the results worth reporting on either path: non-blocking records, and matches that carry
    # a basis or a message. Notes are collected before group merges, which keeps only the first member.
    def collect_notes(results)
      results.select { |result| !result.blocking? || (result.status == :match && (result.basis || !result.messages.empty?)) }
    end

    # Stage: no result blocks the plan. Logged as the matching stage: the matcher ran before
    # exclude_proposed, but the log lists only the records that remain, then the notes.
    # @return [Array<Result>] the matches
    def check_matches(results, notes)
      log_stage('matching HVAC records')
      results.each { |result| log_record(result) }
      @log << :notes
      blocking = results.select { |result| result.status != :match && result.blocking? }
      if !blocking.empty?
        # Only family-level data is an L100 file by design, not a problem (fix plan D4 logging).
        level = results.all? { |result| family_level?(result) } ? :info : :warn
        fall_back!(blocking.map { |result| describe(result, result.status, result.messages) }, notes, level:)
      end
      results.select { |result| result.status == :match }
    end

    # Stage: split off recovery matches; group the rest by measure and measure arguments, merging each
    # group's premises; split the groups into conditioning and ventilation.
    def group(matches, document, building)
      recovery, grouped = matches.partition { |result| result.measure == RECOVERY_MEASURE }
      groups = grouped.group_by { |result| [result.measure, result.measure_arguments || {}] }.values
                      .map { |members| merge(members, document, building) }
      ventilation, conditioning = groups.partition { |result| VENTILATION_MEASURES.include?(result.measure) }
      recovery_scope = recovery.empty? ? nil : merge(recovery, document, building)
      log_groups(conditioning, ventilation, recovery_scope)
      Groups.new(grouped:, conditioning:, ventilation:, recovery:, recovery_scope:)
    end

    # Stage: whole-building premises are the modeled building, the configurations fit the zone scope,
    # and recovery fits its host. Every problem is reported together. Plan-level approximations
    # (approximation_notes) are notes, or problems when approximations are not allowed.
    # @return [Array<Result>] notes, with any approximation notes added
    def check_compatibility(groups, matches, document, building, notes)
      log_stage('checking compatibility')
      conditioning = groups.conditioning
      ventilation = groups.ventilation
      recovery = groups.recovery
      # Each match is checked on its own premises, so the message names the HVACSystem to fix;
      # merged groups hold the same offending premises.
      problems = matches.flat_map do |r|
        PremisesScope.identity_problems(member_label(r), r.premises || [], document, building:)
      end.uniq
      if conditioning.empty?
        only_notes = ventilation.empty? && recovery.empty?
        problems << "Expected one conditioning configuration, found 0#{'; the HVAC records carry only notes' if only_notes}."
      elsif conditioning.length > 1
        problems << "Expected one conditioning configuration, found #{conditioning.length}; " \
                    'zone-level binding is not supported.'
      end
      problems << "Expected at most one ventilation configuration, found #{ventilation.length}." if ventilation.length > 1
      if !ventilation.empty? && conditioning.length == 1 && !conditioning.first.air_loop.nil?
        problems << ventilation_problem(ventilation.first, conditioning.first)
      end
      if !recovery.empty?
        problems += recovery_problems(groups.recovery_scope, recovery, groups.grouped, conditioning, ventilation, building)
      end
      approximations = approximation_notes(groups)
      if @allow_approximations
        notes += approximations
      else
        problems += approximations.map { |note| describe(note, note.basis, note.messages + [BASEBOARD_PRIORITY_STRICT]) }.uniq
      end
      fall_back!(problems, notes) if !problems.empty?
      log_detail('ok')
      notes
    end

    # Approximations that depend on the whole plan, not on one record: a baseboard pair with
    # cooling-only PTACs and no ventilation configuration (BASEBOARD_PRIORITY_NOTE). One note Result per
    # pair match, so note_entries lists every record ID once. The matches are copied; nothing is mutated.
    def approximation_notes(groups)
      return [] if !groups.ventilation.empty?

      pairs = groups.grouped.select do |r|
        r.measure == TERMINAL_COOLING_MEASURE && BASEBOARD_HEATING_SOURCES.include?((r.measure_arguments || {})['heating_source'])
      end
      pairs.map do |pair|
        pair.dup.tap do |note|
          note.basis = :approximation
          note.messages = [BASEBOARD_PRIORITY_NOTE]
        end
      end
    end

    # Stage: step 2, one OSW step per configuration (conditioning first; ventilation always creates).
    def build_steps(groups, operation, standards_template, notes)
      log_stage('building steps')
      bindings = groups.conditioning.map { |result| [result, @step_builder.build(result, operation:, standards_template:)] } +
                 groups.ventilation.map { |result| [result, @step_builder.build(result, operation: 'create', standards_template:)] }
      unbound = bindings.reject { |_, binding| binding.status == :bound }
      if !unbound.empty?
        fall_back!(unbound.map { |result, binding| describe(result, binding.status, binding.messages) }, notes)
      end
      steps = bindings.map { |_, binding| binding.step }
      steps.each { |step| log_step(step) }
      steps
    end

    # Stage: the sizing step, then ComStock recovery and the HRV retune when recovery was audited.
    def add_sizing_and_recovery(steps, recovery, standards_template)
      log_stage('adding sizing and recovery')
      count = steps.length
      steps += [{ measure_dir_name: SIZING_MEASURE, arguments: { standards_template: } }]
      # ComStock's guard always triggers its own sizing run here, because nothing in this chain
      # hard-sets ControllerOutdoorAir max OA. That run comes after the sizing step and before ComStock
      # adds recovery, so from then on the model's attached sizing results are ComStock's.
      steps << { measure_dir_name: RECOVERY_MEASURE, arguments: {} } if !recovery.empty?
      # recovery_problems guarantees every air loop is an audited-recovery host loop, so HRV_STEP's
      # '*' retunes the 90.1 code exchangers on those loops too, on purpose.
      steps << HRV_STEP if recovery.any? { |r| r.measure_arguments['ventilation_type'] == HRV_TYPE }
      steps.drop(count).each { |step| log_step(step) }
      log_detail("#{steps.length} steps")
      steps
    end

    # Ends #plan with a fallback Plan, logging each reason as a detail line of the current stage.
    # level: the fix plan's suggested rule (D4 logging, open question "level"): :info when no HVACSystem
    # is left to plan (none in the file, or all are proposed) or the file has only family-level data
    # (no Delivery, OtherHVACSystem, HeatingSource, CoolingSource or plant records, apart from
    # NoHeating and NoCooling placeholder sources); :warn otherwise, since that is when detailed
    # records exist but fail a check and someone expected detailed HVAC.
    def fall_back!(messages, notes = [], level: :warn)
      messages.each { |message| log_detail(message, level) }
      throw :fallback, fallback(messages, notes)
    end

    # A system-level missing_input whose only record is the HVACSystem: it has no Delivery,
    # OtherHVACSystem, HeatingSource, CoolingSource or plant records (placeholder sources aside), so
    # the file carries at most family-level data for it. With sources or plants, the matcher's result
    # names them as its records instead (HvacConfigurationMatcher#_select_system), so it is not
    # family-level.
    def family_level?(result)
      result.status == :missing_input && result.record_ids == [result.hvac_system_id]
    end

    def detailed_records?(hvac_systems)
      DETAILED_RECORD_PATHS.any? do |path|
        HvacConfigurationMatcher::Context.nodes(hvac_systems, path).any? { |el| !HvacConfigurationMatcher.placeholder_source?(el) }
      end
    end

    # The planning block is collected while the stages run and logged once the plan is known, so the
    # notes (final after kitchen_dining_notes) print in the matching stage where :notes was recorded.
    def log_stage(name) = @log << [:info, "|\t- #{name}..."]
    def log_detail(text, level = :info) = @log << [level, "|\t  #{text}"]
    def log_item(text) = @log << [:info, "|\t|\t- #{text}"]

    def log_record(result)
      kind = [result.status, result.basis, ('non-blocking' if !result.blocking?)].compact.join(', ')
      what = result.status == :match ? "#{result.configuration} -> #{result.measure}" : result.configuration || 'no configuration'
      ids = Array(result.record_ids)
      label = [[], [result.hvac_system_id]].include?(ids) ? result.hvac_system_id : "#{ids.join(', ')} (#{result.hvac_system_id})"
      log_item("#{label}: #{[what, "(#{kind})"].compact.join(' ')}")
    end

    def log_groups(conditioning, ventilation, recovery_scope)
      log_stage('grouping configurations')
      log_detail("#{conditioning.length} conditioning, #{ventilation.length} ventilation" \
                 "#{', 1 recovery' if recovery_scope}")
      conditioning.each { |result| log_item("conditioning: #{result.configuration} -> #{result.measure}") }
      ventilation.each { |result| log_item("ventilation: #{result.configuration} -> #{result.measure}") }
      log_item("recovery: #{recovery_scope.configuration} -> #{recovery_scope.measure}") if recovery_scope
    end

    def log_step(step)
      arguments = step[:arguments]
      topology = arguments[:topology_measure] && " (#{arguments[:topology_measure]})"
      scope = [arguments[:operation], arguments[:zone_scope]].compact
      log_item("#{step[:measure_dir_name]}#{topology}#{": #{scope.join(', ')}" if !scope.empty?}")
    end

    # error: a stage raised, so there is no plan; the block ends with the error.
    def log_plan(plan, error = nil)
      logger = BOSS.BOSS_logger
      logger.info(BOSS.banner('planning baseline HVAC'))
      @log.each do |entry|
        if entry == :notes
          plan&.note_entries&.each { |note| logger.send(note[:level], "|\t  note: #{note[:text]}") }
        else
          logger.send(*entry)
        end
      end
      if error
        logger.error("|\t  planning failed: #{error.class}: #{error.message}")
        logger.info(BOSS.banner('planning failed.'))
      else
        logger.info(BOSS.banner(plan.topology? ? 'planned: detailed HVAC (topology).' : 'planned: create_typical HVAC (fallback).'))
      end
      logger.info('')
    end

    # Only the central furnace variant of TERMINAL_COOLING_MEASURE builds an air loop, and it serves
    # every zone in scope (the step builder sends all model zones).
    def ventilation_problem(ventilation, host)
      if host.measure == TERMINAL_COOLING_MEASURE
        return "#{ventilation.configuration} cannot be added to #{host.configuration}: the furnace air loop already serves " \
               'every zone in scope and supplies their outdoor air, and a separate ventilation loop cannot share zones ' \
               'with an air loop (mapping doc line 96).'
      end

      "#{ventilation.configuration} cannot be added to zones served by #{host.configuration} air loops."
    end

    # ComStock recovery is model-wide, so it must cover every delivery whose outdoor air the one
    # conditioning configuration's air loops carry (Result#air_loop), and both must serve the modeled
    # Building. recovery_scope is the recovery results merged (merge).
    def recovery_problems(recovery_scope, recovery, results, conditioning, ventilation, building)
      host = conditioning.first
      return [] if conditioning.length != 1

      problems = []
      problems << 'Recovery ventilation cannot be combined with separate ventilation equipment.' if !ventilation.empty?
      if recovery.map { |r| r.measure_arguments['ventilation_type'] }.uniq.length > 1
        problems << 'Mixed heat and energy recovery ventilators are not supported; ComStock recovery is model-wide.'
      end
      if host.air_loop.nil?
        problems << "Recovery ventilation is not supported with #{host.configuration}: it builds no air loop with outdoor air."
      end
      whole = building && [building.premise]
      if whole.nil? || recovery_scope.premises != whole || host.premises != whole
        problems << 'Recovery ventilation and conditioning must both serve the whole building.'
      end
      covered = recovery.flat_map { |r| r.record_ids.drop(1).map { |id| [r.hvac_system_id, id] } }
      # A pair's PTAC deliveries take no outdoor air, so they are not in its air_loop delivery_ids.
      deliveries = results.reject { |r| VENTILATION_MEASURES.include?(r.measure) }.flat_map do |r|
        (r.air_loop ? r.air_loop[:delivery_ids] : [r.record_ids.first]).map { |id| [r.hvac_system_id, id] }
      end
      uncovered = deliveries - covered
      if !uncovered.empty?
        problems << "Recovery ventilation does not serve deliveries #{uncovered.map(&:last).join(', ')}."
      end
      problems
    end

    # With one packaged unit per zone in a building type that has Kitchen or Dining zones, say that
    # those zones get no recovery: ComStock skips loops that serve only Kitchen or Dining zones
    # (comstock measure.rb:91-98). A shared loop serves other zones too, so ComStock covers it.
    # The recovery notes are replaced with copies; nothing is mutated.
    def kitchen_dining_notes(notes, recovery, host)
      return notes if recovery.empty? || !KITCHEN_DINING_BUILDING_TYPES.include?(@building_type) ||
                      host.air_loop&.fetch(:layout) != :per_zone

      sentence = "With one packaged unit per zone, the #{@building_type} kitchen and dining zones have no audited recovery."
      notes.map do |note|
        next note unless recovery.include?(note)

        note.dup.tap { |copy| copy.messages = note.messages + [sentence] }
      end
    end

    def merge(members, document, building)
      merged = members.first.dup
      merged.premises = self.class.normalize_premises(members.flat_map { |member| member.premises || [] }.uniq,
                                                      document, building:)
      merged
    end

    def fallback(messages, notes = [])
      Plan.new(status: :fallback, steps: [], messages:, notes:)
    end

    def describe(result, status, messages)
      label = result.configuration || result.hvac_system_id || 'HVACSystem'
      "#{label} (#{status}): #{messages.join(' ')}"
    end

    def member_label(result) = "#{result.configuration || 'HVACSystem'} (HVACSystem #{result.hvac_system_id})"
  end
end
