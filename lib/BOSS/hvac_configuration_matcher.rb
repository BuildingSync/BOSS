# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/premises_scope'

module BOSS
  # Matches detailed BuildingSync HVACSystem data to split HVAC topology measures using
  # the predicates in buildingsync-measures-gem docs/HVAC_MAPPING_AND_MIGRATION.md.
  #
  # Role: step 1 of BaselineHvacPlanner#plan (step 2 is HvacStepBuilder#build).
  # In: an HVACSystems element and the modeled building (PremisesScope). It reads the XML only;
  #   it needs no model and no template.
  # Out: an Array of Result. A match names the configuration, its topology measure and measure
  #   arguments, and its premises; any other status carries the reason it does not match.
  # Called by: BaselineHvacPlanner#plan, which filters, groups and checks the results.
  #   It does not log; the planner reports what it returns.
  # Flowchart (overview): docs/L200-baseline-HVAC-flowcharts/l200_flow_0_overview.mmd.
  #
  # Every conditioning Delivery and every OtherHVACSystem is covered by exactly one Result, so no
  # constituent is dropped; a heating_with_terminal_cooling configuration covers its heating-only and
  # cooling-only PTAC deliveries. An economizer-only delivery folded into its central delivery
  # yields its own note Result. In an HVACSystem with Deliveries or OtherHVACSystems, the
  # HeatingSource, CoolingSource and plant records that nothing references yield one :unused note
  # Result (_unused_note).
  # Model zone resolution, call grouping, and quantity-vs-zone-count
  # guards need the model crosswalk and are left to later steps; results carry the
  # LinkedPremises references, plant identities and a grouping key for shared air systems.
  class HvacConfigurationMatcher
    STATUSES = [:match, :mapping_gap, :not_mappable, :missing_input, :conflicting_input, :no_hvac, :integrated].freeze

    # Why a result may go ahead without being a plain match:
    #   :doc           - the record does not block the conditioning match (integrated, untyped or None ventilation)
    #   :policy        - BOSS accepts a record the strict rules block (a missing NoCooling/NoHeating reference, an
    #                    economizer-only delivery, VentilationType Unknown, ComStock recovery); needs allow_approximations
    #   :approximation - a match that builds a measure that cannot represent the record exactly;
    #                    needs allow_approximations (reserved for future mappings)
    #   :unused        - records in the file that nothing references, so the baseline does not use them;
    #                    never blocks (data present but unused never fails)
    BASES = [:doc, :policy, :approximation, :unused].freeze

    # The HVACSystem records a Delivery reaches through its source and plant references, by index kind.
    SOURCE_AND_PLANT_PATHS = {
      heating_source: 'HeatingAndCoolingSystems/HeatingSources/HeatingSource',
      cooling_source: 'HeatingAndCoolingSystems/CoolingSources/CoolingSource',
      heating_plant: 'Plants/HeatingPlants/HeatingPlant',
      cooling_plant: 'Plants/CoolingPlants/CoolingPlant',
      condenser_plant: 'Plants/CondenserPlants/CondenserPlant'
    }.freeze
    PLANT_KINDS = [:heating_plant, :cooling_plant, :condenser_plant].freeze
    PROPOSED_REFS_XPATH = "//*[local-name()='Measure']/*[local-name()='TypeOfMeasure']//" \
                "*[local-name()='AlternativeSystemReplacement' or local-name()='ModifiedSystem' or " \
                "local-name()='AlternativeSystemAdded']"

    # A HeatingSource or CoolingSource whose type is only NoHeating or NoCooling records no equipment.
    def self.placeholder_source?(record)
      markers = (Context.nodes(record, 'HeatingSourceType') + Context.nodes(record, 'CoolingSourceType')).flat_map { |t| t.elements.to_a.map(&:name) }
      !markers.empty? && (markers - ['NoHeating', 'NoCooling']).empty?
    end

    # measure_arguments holds topology-measure arguments derived from the data (beyond operation,
    # zones, and template), e.g. { 'supplemental_heating_fuel' => 'NaturalGas' }.
    # blocking is nil (blocking) unless a reviewed branch sets it to false; a non-blocking result is a
    # note that never stops the plan. basis says why a non-blocking result or a departing match is allowed.
    # air_loop is nil, or the outdoor-air air loop a match builds: { layout: :per_zone | :shared,
    # delivery_ids: [...] }. delivery_ids are the deliveries whose outdoor air that loop carries;
    # recovery must link exactly those. Only a match may carry it.
    # plant_ids separates the physical water loops from a self-contained DX condenser.
    Result = Struct.new(:status, :configuration, :measure, :hvac_system_id, :record_ids, :premises,
                        :group_key, :messages, :measure_arguments, :blocking, :basis, :air_loop, :plant_ids, keyword_init: true) do
      def blocking? = blocking != false
    end

    # A plant can be owned by a sibling HVACSystem. Uniqueness is document-wide, even for
    # local hits; availability is narrower, limited to records in this HVACSystems collection.
    class PlantRegistry
      def initialize(systems, indexes, system_ids, &scope_check)
        root = systems.document || systems
        @counts = Hash.new(0)
        root.each_recursive { |el| @counts[el.attributes['ID']] += 1 if el.attributes['ID'] }
        @proposed = REXML::XPath.match(root, "#{PROPOSED_REFS_XPATH}/@IDref").map(&:value)
        @system_ids = system_ids
        @scope_check = scope_check
        @plants = {}
        indexes.each do |sys, (index, _)|
          PLANT_KINDS.each do |kind|
            index[kind].each { |id, plant| @plants[id] = [kind, sys, plant] }
          end
        end
      end

      def retained?(sys)
        id = sys.attributes['ID']
        (@system_ids.nil? || @system_ids.include?(id)) && !@proposed.include?(id)
      end

      # Return the original element (never a copy in the consumer's local index) or a reason.
      def resolve(sys, delivery, kind, id)
        return [nil, 'ambiguous: duplicate ID in the document'] if @counts[id] > 1

        actual, owner, plant = @plants[id]
        return [nil, nil] unless actual == kind
        return [plant, nil] if owner.equal?(sys)
        return [nil, "owner HVACSystem #{owner.attributes['ID']} is excluded or proposed"] unless retained?(owner)
        return [nil, 'plant is proposed by a measure'] if @proposed.include?(id)

        problem = @scope_check.call(owner, plant, sys, delivery)
        problem ? [nil, problem] : [plant, nil]
      end
    end
    private_constant :PlantRegistry

    # Element accessors and predicates for one Delivery. Paths are '/'-separated local names,
    # so namespace prefixes do not matter.
    class Context
      attr_reader :sys, :d, :hs, :cs, :conflicts

      def initialize(sys, delivery, index)
        @sys = sys
        @d = delivery
        @index = index
        @conflicts = []
        @hs = resolve_one(delivery, 'HeatingSourceID', :heating_source)
        @cs = resolve_one(delivery, 'CoolingSourceID', :cooling_source)
        # Validate explicit references even when a predicate short-circuits or a ventilation
        # record consumes this delivery. Omitted optional references remain absent.
        @plants = { heating_plant: hp, cooling_plant: cp, condenser_plant: cn_chiller, dx_condenser: cn_dx }.compact
        @reheat = resolve_one(a, 'ReheatPlantID', :heating_plant)
        if @reheat && hp && !@reheat.equal?(hp)
          @conflicts << "ReheatPlantID '#{@reheat.attributes['ID']}' differs from SourceHeatingPlantID '#{hp.attributes['ID']}'"
        end
      end

      def plant_ids = @plants.transform_values { |plant| plant.attributes['ID'] }
      def reached = [hs, cs, *@plants.values, @reheat].compact
      def reheat_matches? = !hp.nil? && @reheat.equal?(hp)

      def self.nodes(el, path)
        return [] if el.nil?

        path.split('/').reduce([el]) do |current, name|
          current.flat_map { |node| node.elements.to_a.select { |child| child.name == name } }
        end
      end

      def self.texts(el, path)
        nodes(el, path).map { |node| node.text.to_s.strip }
      end

      def nodes(el, path) = self.class.nodes(el, path)
      def node(el, path) = nodes(el, path).first
      def exists(el, path) = !nodes(el, path).empty?
      def absent(el, path) = nodes(el, path).empty?

      def eq(el, path, value)
        values = self.class.texts(el, path)
        !values.empty? && values.all? { |v| v == value }
      end

      def one_of(el, path, allowed)
        values = self.class.texts(el, path)
        !values.empty? && values.all? { |v| allowed.include?(v) }
      end

      # Guards are optional: they pass when the element is absent.
      def guard(el, path, allowed)
        values = self.class.texts(el, path)
        values.empty? || values.all? { |v| Array(allowed).include?(v) }
      end

      def quantity_guard(el, path)
        values = self.class.texts(el, path)
        values.empty? || values.all? { |v| Integer(v, exception: false) == 1 }
      end

      def ref_ids(el, path)
        nodes(el, path).map { |n| n.attributes['IDref'] }
      end

      # Exactly one reference resolving to a record of the given kind, else nil plus a conflict.
      def resolve_one(el, path, kind)
        ids = ref_ids(el, path)
        return nil if ids.empty?

        if ids.length > 1
          @conflicts << "#{el.attributes['ID'] || el.name}/#{path} has #{ids.length} references; expected one"
          return nil
        end
        id = ids.first
        if id.to_s.strip.empty?
          reason = 'missing or blank IDref'
        elsif PLANT_KINDS.include?(kind)
          record, reason = @index.fetch(:registry).resolve(sys, d, kind, id)
        else
          record = @index.dig(kind, id)
        end
        if record.nil?
          @conflicts << "#{el.attributes['ID'] || el.name}/#{path} '#{id}' does not resolve to a #{kind}#{" (#{reason})" if reason}"
        end
        record
      end

      def hc = node(@sys, 'HeatingAndCoolingSystems')
      def z = node(@d, 'DeliveryType/ZoneEquipment')
      def a = node(@d, 'DeliveryType/CentralAirDistribution')
      def h = node(@hs, 'HeatingSourceType')
      def c = node(@cs, 'CoolingSourceType')
      def dx = node(c, 'DX')
      def fc = node(z, 'FanBased/FanBasedDistributionType/FanCoil')
      def mv(other) = node(other, 'OtherHVACType/MechanicalVentilation')

      def hp = memo(:hp) { h && resolve_one(h, 'SourceHeatingPlantID', :heating_plant) }
      def cp = memo(:cp) { c && resolve_one(c, 'CoolingPlantID', :cooling_plant) }
      def cn_dx = memo(:cn_dx) { dx && resolve_one(dx, 'CondenserPlantIDs/CondenserPlantID', :condenser_plant) }

      def cn_chiller
        memo(:cn_chiller) do
          chiller = node(cp, 'Chiller')
          chiller && resolve_one(chiller, 'CondenserPlantIDs/CondenserPlantID', :condenser_plant)
        end
      end

      # Resolves each reference once so a broken reference is reported once.
      def memo(key)
        @memo ||= {}
        @memo[key] = yield unless @memo.key?(key)
        @memo[key]
      end

      def cs_id = @cs&.attributes&.[]('ID')

      def heat_pump_shares_cs
        ids = ref_ids(h, 'HeatPump/CoolingSourceID')
        ids.length == 1 && !cs_id.nil? && ids.first == cs_id
      end

      def air_cooled_dx
        cn = cn_dx
        !cn.nil? && exists(cn, 'AirCooled') && absent(cn, 'AirCooled/EvaporativelyCooledCondenser')
      end

      # Packaged and terminal DX units are self-contained air-cooled units, so an omitted
      # condenser reference reads as air-cooled. VRF keeps the strict air_cooled_dx check.
      def packaged_air_cooled_dx
        absent(dx, 'CondenserPlantIDs') || air_cooled_dx
      end

      def gas_hot_water_plant
        eq(hs, 'HeatingMedium', 'Hot water') && !hp.nil? &&
          eq(hp, 'Boiler/BoilerType', 'Hot water') && eq(hp, 'PrimaryFuel', 'Natural gas')
      end

      def tower_chiller_plant
        eq(cs, 'CoolingMedium', 'Chilled water') && !cp.nil? &&
          eq(cp, 'Chiller/ChillerType', 'Vapor compression') &&
          eq(cp, 'Chiller/ChillerCompressorDriver', 'Electric Motor') && !cn_chiller.nil? &&
          eq(cn_chiller, 'WaterCooled/WaterCooledCondenserType', 'Cooling tower') &&
          absent(cn_chiller, 'WaterCooled/WaterSideEconomizer')
      end

      def single_zone_cav
        exists(@d, 'DeliveryType/CentralAirDistribution') && eq(a, 'AirDeliveryType', 'Central fan') &&
          eq(a, 'TerminalUnit', 'CAV terminal box no reheat') && eq(a, 'ReheatSource', 'None') &&
          eq(hc, 'ZoningSystemType', 'Single zone')
      end

      def multizone_vav(terminal, reheat)
        exists(@d, 'DeliveryType/CentralAirDistribution') && eq(a, 'AirDeliveryType', 'Central fan') &&
          eq(a, 'TerminalUnit', terminal) && eq(hc, 'ZoningSystemType', 'Multi zone') &&
          eq(a, 'ReheatSource', reheat)
      end

      # An empty FanBasedDistributionType (no child elements) counts as absent.
      def fan_based_distribution(el)
        nodes(el, 'FanBased/FanBasedDistributionType').any? { |n| !n.elements.to_a.empty? }
      end

      # The source is fed by a hot-water boiler plant; boiler_fuel_check reads its fuel.
      def hot_water_boiler
        !hp.nil? && eq(hp, 'Boiler/BoilerType', 'Hot water') && guard(hs, 'HeatingMedium', 'Hot water')
      end

      # boiler_fuel for hvac_heating_with_terminal_cooling, from HP/PrimaryFuel, else HS/PrimaryFuel.
      # Unmapped fuels are fallback reasons, not approximations: missing input is its own result, so
      # there is no default fuel.
      # @return [Array(String, nil), Array(nil, Array(Symbol, String, String|nil))] the argument, or
      #   the failure as [status, message, configuration override]
      def boiler_fuel_check
        memo(:boiler_fuel_check) { boiler_fuel_failure || [BOILER_FUELS[boiler_fuel_record.first], nil] }
      end

      # @return [Array(String, String), Array(nil, nil)] the fuel and the record it was read from
      def boiler_fuel_record
        plant = self.class.texts(hp, 'PrimaryFuel').first
        return [plant, "HeatingPlant #{hp.attributes['ID']}"] if plant

        source = self.class.texts(hs, 'PrimaryFuel').first
        source ? [source, "HeatingSource #{hs.attributes['ID']}"] : [nil, nil]
      end

      def boiler_fuel_failure
        fuel, record = boiler_fuel_record
        plant_id = hp&.attributes&.[]('ID')
        source_id = hs&.attributes&.[]('ID')
        source = self.class.texts(hs, 'PrimaryFuel').first
        # 'Liquid propane' and 'Propane' name the same boiler_fuel, so they agree.
        same = source.nil? || source == fuel || (BOILER_FUELS.key?(source) && BOILER_FUELS[source] == BOILER_FUELS[fuel])
        return nil if BOILER_FUELS.key?(fuel) && same

        failure = if fuel.nil?
                    [:missing_input, "Missing boiler fuel: set PrimaryFuel on HeatingPlant #{plant_id} or HeatingSource #{source_id}. " \
                                     "#{TERMINAL_COOLING_MEASURE} needs it for boiler_fuel, and BOSS does not assume natural gas."]
                  elsif !same
                    [:conflicting_input, "Guard failed: HS/PrimaryFuel. HeatingSource #{source_id} PrimaryFuel '#{source}' " \
                                         "differs from its boiler, HeatingPlant #{plant_id} PrimaryFuel '#{fuel}'."]
                  elsif ['District steam', 'District hot water'].include?(fuel)
                    [:not_mappable, "Steam / district / solar-thermal heating: boiler fuel '#{fuel}' (#{record}). District heat is " \
                                    'not a boiler fuel, and buildingsync-measures-gem has no district-heating measure.',
                     'Steam / district / solar-thermal heating']
                  elsif fuel == 'Unknown'
                    [:missing_input, "Boiler fuel 'Unknown' (#{record}) does not identify a boiler_fuel. Use #{BOILER_FUEL_NAMES}."]
                  else
                    [:not_mappable, "Boiler fuel '#{fuel}' (#{record}): #{TERMINAL_COOLING_MEASURE}'s boiler_fuel supports only " \
                                    "#{BOILER_FUEL_NAMES}."]
                  end
        [nil, failure]
      end

      def ptac_cooling
        eq(dx, 'DXSystemType', 'Packaged terminal air conditioner (PTAC)') && packaged_air_cooled_dx
      end

      def gas_air_furnace
        exists(h, 'Furnace') && eq(hs, 'PrimaryFuel', 'Natural gas') && eq(hs, 'HeatingMedium', 'Air')
      end

      # Heating-only: a CoolingSource with NoCooling (the explicit form), or no
      # CoolingSourceID, which only pairing reads as none (BOSS policy).
      def heating_only = ref_ids(d, 'CoolingSourceID').empty? || exists(c, 'NoCooling')

      # Cooling-only: a HeatingSource with NoHeating, or no HeatingSourceID (BOSS policy, as above).
      def cooling_only = ref_ids(d, 'HeatingSourceID').empty? || exists(h, 'NoHeating')

      def zone_equipment_only
        !z.nil? && ['Convection', 'Radiant', 'Other'].all? { |n| absent(z, n) }
      end

      # Perimeter baseboard zone equipment; other mechanisms in the same delivery are checked as :absent.
      def baseboard
        eq(z, 'Convection/ConvectionType', 'Perimeter baseboard')
      end

      def plant_quantities_one(*plants)
        plants.compact.all? do |plant|
          quantity_guard(plant, 'Quantity') && ['Boiler', 'Chiller'].all? { |eq_name| quantity_guard(plant, "#{eq_name}/Quantity") }
        end
      end

      def conditioned
        ['ElectricResistance', 'Furnace', 'HeatPump', 'SourceHeatingPlantID'].any? { |n| exists(h, n) } ||
          ['DX', 'CoolingPlantID', 'EvaporativeCooler'].any? { |n| exists(c, n) }
      end
    end

    ELECTRIC = 'Electricity'
    # BuildingSync PrimaryFuel => hvac_heating_with_terminal_cooling boiler_fuel
    # ('Liquid propane' is the same fuel; EnergyPlus has one propane type.)
    BOILER_FUELS = { 'Natural gas' => 'NaturalGas', 'Electricity' => 'Electricity',
                     'Fuel oil no 1' => 'FuelOilNo1', 'Fuel oil no 2' => 'FuelOilNo2',
                     'Propane' => 'Propane', 'Liquid propane' => 'Propane' }.freeze
    BOILER_FUEL_NAMES = 'Natural gas, Electricity, Fuel oil no 1, Fuel oil no 2 or Propane'
    AIR_REFRIGERANT = ['Air', 'Refrigerant'].freeze
    FURNACE_TYPES = ['Warm air', 'Other'].freeze
    # HeatPumpBackupSystemFuel => hvac_packaged_rooftop_heat_pump supplemental_heating_fuel
    BACKUP_FUELS = { 'Electricity' => 'Electricity', 'Natural gas' => 'NaturalGas' }.freeze

    # Exact rows and mapping-gap rows. :required, :absent, :guards and the optional :check take a Context.
    # :absent and :guards return descriptions of failed checks. :check returns nil, or a failure as
    # [status, message, configuration override]; a :conflicting_input one joins the guard failures,
    # and any other is reported with its own status once absent and guards pass.
    # :air_loop (match rows only) is the layout of the outdoor-air air loop the measure builds
    # (Result#air_loop). The planner puts ComStock recovery there, and adds a DOAS or Ventilation Only
    # configuration only to a match without one (hvac_doas create rejects zones on an air loop):
    #   :per_zone - one loop per zone; ComStock skips loops that serve only Kitchen or Dining zones
    #               (comstock measure.rb:91-98), so those zones get no recovery
    #   :shared   - one loop for all zones, so ComStock covers its kitchen and dining zones
    # Rows without it build no air loop. A PR that promotes a mapping-gap air-loop row (electric
    # reheat, Chilled Beam) sets the role then, with recovery and DOAS specs; without it the planner
    # would add a DOAS to the row's air loop.
    AIR_LOOP_LAYOUTS = [:per_zone, :shared].freeze
    DELIVERY_RULES = [
      {
        configuration: 'Packaged Terminal Air Conditioner', measure: 'hvac_ptac', status: :match, group: :delivery,
        required: lambda { |x|
          x.zone_equipment_only && x.exists(x.h, 'ElectricResistance') &&
            x.eq(x.dx, 'DXSystemType', 'Packaged terminal air conditioner (PTAC)') && x.packaged_air_cooled_dx
        },
        absent: ->(x) { x.fan_based_distribution(x.z) ? ['Z/FanBased/FanBasedDistributionType'] : [] },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', ELECTRIC)],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['HS/HeatingMedium', x.guard(x.hs, 'HeatingMedium', 'Air')],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)]
          ]
        }
      },
      {
        configuration: 'PTAC with hot water coil', measure: 'hvac_heating_with_terminal_cooling', status: :match,
        group: :delivery,
        required: ->(x) { x.zone_equipment_only && x.ptac_cooling && x.hot_water_boiler },
        arguments: ->(x) { { 'heating_source' => 'hot_water_ptac_coil', 'boiler_fuel' => x.boiler_fuel_check.first } },
        check: ->(x) { x.boiler_fuel_check.last },
        absent: ->(x) { x.fan_based_distribution(x.z) ? ['Z/FanBased/FanBasedDistributionType'] : [] },
        guards: lambda { |x|
          [
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)],
            ['plant quantities', x.plant_quantities_one(x.hp)]
          ]
        }
      },
      {
        configuration: 'Four Pipe Fan Coil Unit', measure: 'hvac_four_pipe_fan_coil', status: :match, group: :plants,
        required: lambda { |x|
          x.zone_equipment_only && x.eq(x.fc, 'FanCoilType', 'Fan coil 4 pipe') &&
            x.gas_hot_water_plant && x.tower_chiller_plant
        },
        absent: ->(_x) { [] },
        guards: lambda { |x|
          [
            ['FC/HVACPipeConfiguration', x.guard(x.fc, 'HVACPipeConfiguration', '4 pipe')],
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', 'Natural gas')],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CP/PrimaryFuel', x.guard(x.cp, 'PrimaryFuel', ELECTRIC)],
            ['CP/CondenserType', x.guard(x.cp, 'CondenserType', 'Water Cooled')],
            ['plant quantities', x.plant_quantities_one(x.hp, x.cp, x.cn_chiller)]
          ]
        }
      },
      {
        configuration: 'Packaged Terminal Heat Pump', measure: 'hvac_pthp', status: :match, group: :delivery,
        required: lambda { |x|
          x.zone_equipment_only && x.eq(x.h, 'HeatPump/HeatPumpType', 'Packaged Terminal') && x.heat_pump_shares_cs &&
            x.eq(x.h, 'HeatPump/HeatPumpBackupSystemFuel', ELECTRIC) && x.absent(x.h, 'HeatPump/LinkedHeatingPlantID') &&
            x.eq(x.dx, 'DXSystemType', 'Packaged terminal heat pump (PTHP)') && x.packaged_air_cooled_dx
        },
        absent: ->(x) { x.fan_based_distribution(x.z) ? ['Z/FanBased/FanBasedDistributionType'] : [] },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', ELECTRIC)],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['HS/HeatingMedium', x.guard(x.hs, 'HeatingMedium', AIR_REFRIGERANT)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)]
          ]
        }
      },
      {
        configuration: 'Packaged Rooftop Air Conditioner', measure: 'hvac_packaged_rooftop_ac', status: :match, group: :delivery,
        air_loop: :per_zone,
        required: lambda { |x|
          x.single_zone_cav && x.gas_air_furnace &&
            x.eq(x.dx, 'DXSystemType', 'Packaged/unitary direct expansion/RTU') && x.packaged_air_cooled_dx
        },
        absent: ->(x) { central_air_absent(x) },
        guards: lambda { |x|
          [
            ['H/Furnace/FurnaceType', x.guard(x.h, 'Furnace/FurnaceType', FURNACE_TYPES)],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)]
          ]
        }
      },
      {
        configuration: 'Packaged Rooftop Heat Pump', measure: 'hvac_packaged_rooftop_heat_pump', status: :match, group: :delivery,
        air_loop: :per_zone,
        required: lambda { |x|
          x.single_zone_cav && x.eq(x.h, 'HeatPump/HeatPumpType', 'Packaged Unitary') && x.heat_pump_shares_cs &&
            x.one_of(x.h, 'HeatPump/HeatPumpBackupSystemFuel', BACKUP_FUELS.keys) &&
            x.absent(x.h, 'HeatPump/LinkedHeatingPlantID') &&
            x.eq(x.dx, 'DXSystemType', 'Packaged/unitary heat pump') && x.packaged_air_cooled_dx
        },
        arguments: lambda { |x|
          { 'supplemental_heating_fuel' => BACKUP_FUELS[x.class.texts(x.h, 'HeatPump/HeatPumpBackupSystemFuel').first] }
        },
        absent: ->(x) { central_air_absent(x) },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', ELECTRIC)],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['HS/HeatingMedium', x.guard(x.hs, 'HeatingMedium', AIR_REFRIGERANT)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)]
          ]
        }
      },
      {
        configuration: 'Packaged Rooftop VAV with Hot Water Reheat', measure: 'hvac_packaged_rooftop_vav_hw_reheat',
        status: :match, group: :cooling_source, air_loop: :shared,
        required: lambda { |x|
          x.multizone_vav('VAV terminal box not fan powered with reheat', 'Heating plant') && x.gas_hot_water_plant &&
            x.reheat_matches? &&
            x.eq(x.dx, 'DXSystemType', 'Packaged/unitary direct expansion/RTU') && x.packaged_air_cooled_dx
        },
        absent: ->(x) { x.fan_based_distribution(x.a) ? ['A/FanBased/FanBasedDistributionType'] : [] },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', 'Natural gas')],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)],
            ['CS/Quantity', x.quantity_guard(x.cs, 'Quantity')],
            ['plant quantities', x.plant_quantities_one(x.hp)]
          ]
        }
      },
      {
        configuration: 'Packaged Rooftop VAV with Electric Reheat', measure: 'hvac_packaged_rooftop_vav_electric_reheat',
        status: :mapping_gap, group: :cooling_source,
        gap: 'The terminal enum combines parallel and series fan-powered boxes; the measure builds only parallel boxes.',
        required: lambda { |x|
          x.multizone_vav('VAV terminal box fan powered with reheat', 'Local electric resistance') &&
            x.exists(x.h, 'ElectricResistance') &&
            x.eq(x.dx, 'DXSystemType', 'Packaged/unitary direct expansion/RTU') && x.packaged_air_cooled_dx
        }
      },
      {
        configuration: 'VAV with Hot Water Reheat', measure: 'hvac_vav_hw_reheat', status: :match, group: :cooling_source,
        air_loop: :shared,
        required: lambda { |x|
          x.multizone_vav('VAV terminal box not fan powered with reheat', 'Heating plant') && x.gas_hot_water_plant &&
            x.reheat_matches? && x.tower_chiller_plant
        },
        absent: ->(x) { x.fan_based_distribution(x.a) ? ['A/FanBased/FanBasedDistributionType'] : [] },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', 'Natural gas')],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CS/Quantity', x.quantity_guard(x.cs, 'Quantity')],
            ['CP/PrimaryFuel', x.guard(x.cp, 'PrimaryFuel', ELECTRIC)],
            ['CP/CondenserType', x.guard(x.cp, 'CondenserType', 'Water Cooled')],
            ['plant quantities', x.plant_quantities_one(x.hp, x.cp, x.cn_chiller)]
          ]
        }
      },
      {
        configuration: 'VAV with Electric Reheat', measure: 'hvac_vav_electric_reheat', status: :mapping_gap, group: :cooling_source,
        gap: 'The terminal enum combines parallel and series fan-powered boxes; the measure builds only parallel boxes.',
        required: lambda { |x|
          x.multizone_vav('VAV terminal box fan powered with reheat', 'Local electric resistance') &&
            x.exists(x.h, 'ElectricResistance') && x.tower_chiller_plant
        }
      },
      {
        configuration: 'Warm Air Furnace', measure: 'hvac_warm_air_furnace', status: :match, group: :delivery,
        air_loop: :per_zone,
        required: lambda { |x|
          x.single_zone_cav && x.gas_air_furnace && x.exists(x.c, 'NoCooling')
        },
        absent: ->(x) { central_air_absent(x) },
        guards: ->(x) { [['H/Furnace/FurnaceType', x.guard(x.h, 'Furnace/FurnaceType', FURNACE_TYPES)]] }
      },
      {
        configuration: 'Water Loop Heat Pump', measure: 'hvac_water_loop_heat_pump', status: :mapping_gap, group: :delivery,
        gap: 'BuildingSync does not uniquely encode the generated terminal, shared loop, and fluid-cooler arrangement.',
        required: lambda { |x|
          !x.z.nil? && x.exists(x.h, 'HeatPump') && x.heat_pump_shares_cs && !x.dx.nil? &&
            !x.cn_dx.nil? && x.exists(x.cn_dx, 'WaterCooled')
        }
      },
      {
        configuration: 'Ground Source Heat Pump', measure: 'hvac_ground_source_heat_pump', status: :mapping_gap, group: :delivery,
        gap: 'The measure approximates the ground loop and creates no well or borefield geometry.',
        required: lambda { |x|
          !x.z.nil? && x.exists(x.h, 'HeatPump') && x.heat_pump_shares_cs && !x.cn_dx.nil? &&
            x.exists(x.cn_dx, 'GroundSource')
        }
      },
      {
        configuration: 'VRF Terminal Unit', measure: 'hvac_vrf', status: :match, group: :cooling_source,
        required: lambda { |x|
          x.zone_equipment_only && x.eq(x.fc, 'FanCoilType', 'VRF terminal units') && x.exists(x.h, 'HeatPump') &&
            x.heat_pump_shares_cs && x.absent(x.h, 'HeatPump/LinkedHeatingPlantID') &&
            x.absent(x.h, 'HeatPump/HeatPumpBackupSystemFuel') &&
            x.eq(x.dx, 'DXSystemType', 'Variable refrigerant flow') && x.air_cooled_dx
        },
        absent: ->(x) { x.exists(x.fc, 'HVACPipeConfiguration') ? ['FC/HVACPipeConfiguration'] : [] },
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', ELECTRIC)],
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['HS/HeatingMedium', x.guard(x.hs, 'HeatingMedium', AIR_REFRIGERANT)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)],
            ['CS/Quantity', x.quantity_guard(x.cs, 'Quantity')]
          ]
        }
      },
      {
        configuration: 'Chilled Beam', measure: 'hvac_chilled_beam', status: :mapping_gap, group: :plants,
        gap: 'BuildingSync has no active/passive or beam pipe-arrangement selector; the measure builds active four-pipe beams.',
        required: lambda { |x|
          x.eq(x.z, 'Convection/ConvectionType', 'Chilled beam') && x.gas_hot_water_plant && x.tower_chiller_plant
        }
      },
      {
        configuration: 'Hydronic radiant floor / ceiling', measure: 'hvac_radiant', status: :mapping_gap, group: :plants,
        gap: 'BuildingSync combines floor and ceiling radiant; the measure builds floors only.',
        required: lambda { |x|
          x.eq(x.z, 'Radiant/RadiantType', 'Radiant floor or ceiling') && x.gas_hot_water_plant && x.tower_chiller_plant
        }
      }
    ].freeze

    # A match row without :absent and :guards would raise NoMethodError in _select_delivery. An
    # :air_loop on a mapping-gap row would be ignored, since only a match carries it.
    DELIVERY_RULES.each do |rule|
      if rule.key?(:air_loop) && (rule[:status] != :match || !AIR_LOOP_LAYOUTS.include?(rule[:air_loop]))
        raise ArgumentError, "DELIVERY_RULES row '#{rule[:configuration]}' has an :air_loop that is not one of " \
                             "#{AIR_LOOP_LAYOUTS.inspect} on a match row"
      end
      next if rule[:status] != :match || (rule.key?(:absent) && rule.key?(:guards))

      raise ArgumentError, "DELIVERY_RULES match row '#{rule[:configuration]}' needs :absent and :guards"
    end

    # Configurations the gem cannot generate. Each takes a Context and returns true on a hit.
    NOT_MAPPABLE_DELIVERY = [
      ['Split DX air conditioner', ->(x) { x.eq(x.dx, 'DXSystemType', 'Split DX air conditioner') }],
      ['Split / mini-split / multi-split heat pump', lambda { |x|
        x.eq(x.dx, 'DXSystemType', 'Split heat pump') || x.one_of(x.fc, 'FanCoilType', ['Mini-split', 'Multi-split'])
      }],
      ['Single-package vertical AC / heat pump', lambda { |x|
        x.one_of(x.dx, 'DXSystemType', ['Single package vertical air conditioner', 'Single package vertical heat pump'])
      }],
      ['Field-assembled DX system', ->(x) { x.eq(x.dx, 'DXSystemType', 'Field-assembled DX system') }],
      ['Two-pipe / changeover fan coil', lambda { |x|
        x.eq(x.fc, 'FanCoilType', 'Fan coil 2 pipe') ||
          (x.eq(x.fc, 'HVACPipeConfiguration', '2 pipe') &&
            (x.eq(x.hs, 'HeatingMedium', 'Hot water') || x.eq(x.cs, 'CoolingMedium', 'Chilled water')))
      }],
      ['Baseboard / radiator', lambda { |x|
        x.eq(x.z, 'Convection/ConvectionType', 'Perimeter baseboard') || x.eq(x.z, 'Radiant/RadiantType', 'Radiator')
      }],
      # Built only as the cooling half of a heating_with_terminal_cooling pair, which supersedes this row.
      ['Cooling-only PTAC', lambda { |x|
        x.exists(x.h, 'NoHeating') && x.eq(x.dx, 'DXSystemType', 'Packaged terminal air conditioner (PTAC)')
      }],
      ['Heating-only or cooling-only paired system', lambda { |x|
        paired = x.one_of(x.fc, 'FanCoilType', ['Fan coil 4 pipe', 'VRF terminal units']) ||
                 x.eq(x.z, 'Radiant/RadiantType', 'Radiant floor or ceiling')
        hydronic = x.eq(x.fc, 'FanCoilType', 'Fan coil 4 pipe') || x.eq(x.z, 'Radiant/RadiantType', 'Radiant floor or ceiling')
        (x.exists(x.h, 'NoHeating') && paired) || (x.exists(x.c, 'NoCooling') && hydronic)
      }],
      ['Multizone CAV / CAV with terminal reheat', lambda { |x|
        x.eq(x.a, 'TerminalUnit', 'CAV terminal box with reheat') ||
          (x.eq(x.hc, 'ZoningSystemType', 'Multi zone') && x.eq(x.a, 'TerminalUnit', 'CAV terminal box no reheat') && x.conditioned)
      }],
      ['VAV without terminal reheat', lambda { |x|
        x.one_of(x.a, 'TerminalUnit', ['VAV terminal box fan powered no reheat', 'VAV terminal box not fan powered no reheat'])
      }],
      ['Unsupported VAV terminal / reheat pairing', lambda { |x|
        (x.eq(x.a, 'TerminalUnit', 'VAV terminal box not fan powered with reheat') &&
          x.one_of(x.a, 'ReheatSource', ['Local electric resistance', 'Local gas'])) ||
          (x.eq(x.a, 'TerminalUnit', 'VAV terminal box fan powered with reheat') &&
            x.one_of(x.a, 'ReheatSource', ['Heating plant', 'Local gas']))
      }],
      ['Underfloor air distribution', ->(x) { x.eq(x.a, 'AirDeliveryType', 'Low pressure under floor') }],
      ['Evaporative cooling', lambda { |x|
        x.one_of(x.c, 'EvaporativeCooler/EvaporativeCoolingType', ['Direct', 'Direct indirect', 'Indirect', 'Other'])
      }],
      ['Steam / district / solar-thermal heating', lambda { |x|
        !x.hp.nil? && (x.eq(x.hp, 'Boiler/BoilerType', 'Steam') || x.exists(x.hp, 'DistrictHeating') || x.exists(x.hp, 'SolarThermal'))
      }],
      ['Absorption / non-electric chiller or district cooling', lambda { |x|
        !x.cp.nil? && (x.eq(x.cp, 'Chiller/ChillerType', 'Absorption') ||
          x.one_of(x.cp, 'Chiller/ChillerCompressorDriver', ['Steam', 'Gas Turbine', 'Gas Engine']) ||
          x.exists(x.cp, 'DistrictChilledWater'))
      }],
      ['Air-cooled chiller', ->(x) { !x.cn_chiller.nil? && x.exists(x.cn_chiller, 'AirCooled') }]
    ].freeze

    NOT_MAPPABLE_OTHER = {
      'Exhaust only' => 'Exhaust-only / spot exhaust'
    }.freeze

    # Exhaust-air recovery added by ComStock to existing outdoor-air loops (no arguments).
    RECOVERY_TYPES = ['Heat recovery ventilator', 'Energy recovery ventilator'].freeze
    RECOVERY_CONFIGURATION = 'Exhaust air heat / energy recovery'
    RECOVERY_MEASURE = 'upgrade_hvac_exhaust_air_energy_or_heat_recovery'
    RECOVERY_INTEGRATION = 'Integrated with central air distribution'
    STAND_ALONE = 'Stand-alone'
    # ComStock's recovery measure is not applicable to these standards building types
    # (comstock upgrade_hvac_exhaust_air_energy_or_heat_recovery measure.rb:80-89). It compares them
    # with the model's standardsBuildingType, which create_typical sets from bldg_type_a, the only
    # building type BOSS sets, so the check is exact at plan time.
    COMSTOCK_RECOVERY_EXCLUDED_BUILDING_TYPES = ['QuickServiceRestaurant', 'FullServiceRestaurant', 'RFF', 'RSD'].freeze

    OTHER_EQUIPMENT_NOT_MAPPABLE = {
      'SpotExhaust' => 'Exhaust-only / spot exhaust',
      'Humidifier' => 'Humidification / dehumidification / air cleaning',
      'Dehumidifier' => 'Humidification / dehumidification / air cleaning',
      'AirCleaner' => 'Humidification / dehumidification / air cleaning',
      'NaturalVentilation' => 'Natural ventilation'
    }.freeze

    VENTILATION_MEASURES = {
      'Supply only' => ['Ventilation Only', 'hvac_ventilation_only'],
      'Dedicated outdoor air system' => ['Dedicated Outdoor Air System', 'hvac_doas']
    }.freeze

    INTEGRATED = ['Integrated with central air distribution', 'Integrated with local air distribution'].freeze

    def self.central_air_absent(x)
      failed = x.exists(x.a, 'ReheatPlantID') ? ['A/ReheatPlantID'] : []
      failed << 'A/FanBased/FanBasedDistributionType' if x.fan_based_distribution(x.a)
      failed
    end

    TERMINAL_COOLING_MEASURE = 'hvac_heating_with_terminal_cooling'
    TERMINAL_COOLING_CONFIGURATIONS = {
      'central_gas_furnace' => 'Central furnace with cooling-only PTAC',
      'hot_water_baseboard' => 'Hot water baseboard with cooling-only PTAC',
      'electric_baseboard' => 'Electric baseboard with cooling-only PTAC'
    }.freeze
    PAIRING = 'Pairing heating-only and cooling-only PTAC deliveries'
    # The step builder sends zone_scope all_model_zones, so the measure also equips zones with no thermostat.
    # Drop this clause when the step builder targets conditioned_model_zones (BuildingSync/buildingsync-measures-gem#16).
    TERMINAL_COOLING_ZONE_SCOPE = ', including any zone without a thermostat'
    # Heating variants whose measure call builds one shared plant or furnace, so every heating
    # delivery it covers must name the same one: [Context reader, plural, singular, what is built].
    TERMINAL_COOLING_IDENTITY = {
      'central_gas_furnace' => [:hs, 'furnaces', 'furnace', 'furnace air loop'],
      'hot_water_baseboard' => [:hp, 'boiler plants', 'boiler plant', 'boiler loop']
    }.freeze

    TERMINAL_COOLING_ALWAYS = ->(_x) { true }
    TERMINAL_COOLING_ZONE_FAN_ABSENT = ->(x) { x.fan_based_distribution(x.z) ? ['Z/FanBased/FanBasedDistributionType'] : [] }
    TERMINAL_COOLING_BASEBOARD_ABSENT = lambda { |x|
      ['Radiant', 'Other'].select { |n| x.exists(x.z, n) }.map { |n| "Z/#{n}" } + TERMINAL_COOLING_ZONE_FAN_ABSENT.call(x)
    }
    # A NoCooling baseboard with a radiant floor or 4-pipe fan coil fires the generic heating-only row
    # only in the explicit form; its :absent check names the extra mechanism in both forms.
    TERMINAL_COOLING_BASEBOARD_SUPERSEDES = {
      'Baseboard / radiator' => TERMINAL_COOLING_ALWAYS,
      'Heating-only or cooling-only paired system' => ->(x) { !TERMINAL_COOLING_BASEBOARD_ABSENT.call(x).empty? }
    }.freeze
    # The two halves of a heating_with_terminal_cooling pair, shaped like DELIVERY_RULES rows. The
    # heating halves are listed in the order a heating-only delivery is tried. :required picks the
    # candidate; :absent and :guards fail the pair as they fail a DELIVERY_RULES match row.
    # :check is optional, as in DELIVERY_RULES. :air_loop is as in DELIVERY_RULES; the pair's air loop
    # carries the outdoor air of every heating delivery of that half.
    # :supersedes names NOT_MAPPABLE_DELIVERY rows that do not reject a half when its lambda is true,
    # because the measure builds that configuration when paired, as documented in the measures-gem
    # mapping table and measure README. A superseded row still gives a plain match, so these pairs
    # do not block with allow_approximations false, with or without a DOAS.
    TERMINAL_COOLING_HALVES = {
      'central_gas_furnace' => {
        required: ->(x) { !x.a.nil? && x.gas_air_furnace },
        # The measure builds one 'Central Gas Furnace' loop with an outdoor-air system for all zones,
        # and PTACs without outdoor air (gem hvac_heating_with_terminal_cooling measure.rb:93-97,
        # :141-167). The baseboard variants build no air loop: their PTACs ventilate themselves.
        air_loop: :shared,
        # The measure builds one shared CAV-no-reheat loop; CAV with reheat still rejects.
        supersedes: { 'Multizone CAV / CAV with terminal reheat' => ->(x) { x.eq(x.a, 'TerminalUnit', 'CAV terminal box no reheat') } },
        absent: ->(x) { central_air_absent(x) },
        guards: lambda { |x|
          [
            ['A/AirDeliveryType', x.guard(x.a, 'AirDeliveryType', 'Central fan')],
            ['A/TerminalUnit', x.guard(x.a, 'TerminalUnit', 'CAV terminal box no reheat')],
            ['A/ReheatSource', x.guard(x.a, 'ReheatSource', 'None')],
            ['HC/ZoningSystemType', x.guard(x.hc, 'ZoningSystemType', ['Single zone', 'Multi zone'])],
            ['H/Furnace/FurnaceType', x.guard(x.h, 'Furnace/FurnaceType', FURNACE_TYPES)],
            # One shared furnace loop is built, so the source must be one furnace.
            ['HS/Quantity', x.quantity_guard(x.hs, 'Quantity')]
          ]
        }
      },
      'electric_baseboard' => {
        required: ->(x) { x.baseboard && x.exists(x.h, 'ElectricResistance') },
        supersedes: TERMINAL_COOLING_BASEBOARD_SUPERSEDES,
        absent: TERMINAL_COOLING_BASEBOARD_ABSENT,
        guards: lambda { |x|
          [
            ['HS/PrimaryFuel', x.guard(x.hs, 'PrimaryFuel', ELECTRIC)],
            ['HS/HeatingMedium', x.guard(x.hs, 'HeatingMedium', 'Air')]
          ]
        }
      },
      'hot_water_baseboard' => {
        required: ->(x) { x.baseboard && x.hot_water_boiler },
        supersedes: TERMINAL_COOLING_BASEBOARD_SUPERSEDES,
        absent: TERMINAL_COOLING_BASEBOARD_ABSENT,
        guards: ->(x) { [['plant quantities', x.plant_quantities_one(x.hp)]] },
        check: ->(x) { x.boiler_fuel_check.last }
      },
      cooling: {
        required: ->(x) { x.zone_equipment_only && x.ptac_cooling },
        # Fires only in the explicit form (a NoHeating HeatingSource).
        supersedes: { 'Cooling-only PTAC' => TERMINAL_COOLING_ALWAYS },
        absent: TERMINAL_COOLING_ZONE_FAN_ABSENT,
        guards: lambda { |x|
          [
            ['CS/PrimaryFuel', x.guard(x.cs, 'PrimaryFuel', ELECTRIC)],
            ['CS/CoolingMedium', x.guard(x.cs, 'CoolingMedium', AIR_REFRIGERANT)]
          ]
        }
      }
    }.freeze

    # A half without its checks would raise NoMethodError in pairing, and a supersedes key that names
    # no reject row would silently supersede nothing.
    reject_rows = NOT_MAPPABLE_DELIVERY.map(&:first)
    unless (TERMINAL_COOLING_HALVES.keys - [:cooling]).sort == TERMINAL_COOLING_CONFIGURATIONS.keys.sort
      raise ArgumentError, 'TERMINAL_COOLING_HALVES needs one heating half per TERMINAL_COOLING_CONFIGURATIONS key'
    end

    TERMINAL_COOLING_HALVES.each do |name, half|
      missing = [:required, :supersedes, :absent, :guards].reject { |key| half.key?(key) }
      raise ArgumentError, "TERMINAL_COOLING_HALVES '#{name}' needs #{missing.join(', ')}" unless missing.empty?

      unknown = half[:supersedes].keys - reject_rows
      raise ArgumentError, "TERMINAL_COOLING_HALVES '#{name}' supersedes unknown rows: #{unknown.join(', ')}" unless unknown.empty?
      next unless half.key?(:air_loop) && (name == :cooling || !AIR_LOOP_LAYOUTS.include?(half[:air_loop]))

      raise ArgumentError, "TERMINAL_COOLING_HALVES '#{name}' has an :air_loop that is not one of #{AIR_LOOP_LAYOUTS.inspect} " \
                           'on a heating half'
    end

    # @param allow_approximations [Boolean] when false, records BOSS accepts by policy or as an
    #   approximation keep their blocking status (:not_mappable, :missing_input, :mapping_gap)
    # @param building_type [String, nil] the standards building type BOSS passes to create_typical
    def initialize(allow_approximations: true, building_type: nil)
      @allow_approximations = allow_approximations
      @building_type = building_type.is_a?(String) ? building_type : nil
    end

    # @param hvac_systems [REXML::Element] an HVACSystems element (or any parent of HVACSystem elements)
    # @param building [PremisesScope::ModeledBuilding, REXML::Element, nil] the building BOSS models, for
    #   premises scope; defaults to the first Facility / Site / Building of hvac_systems' document; nil means none
    # @param system_ids [Array<String, nil>, nil] the HVACSystem IDs the caller plans; only retained
    #   systems participate in shared plant usage and pairing hints. nil means every HVACSystem.
    #   Every HVACSystem still gets its Results.
    # @return [Array<Result>]
    def match(hvac_systems, building: PremisesScope.modeled_building(hvac_systems), system_ids: nil)
      @building = PremisesScope::ModeledBuilding.coerce(building)
      systems = Context.nodes(hvac_systems, 'HVACSystem')
      return [] if systems.empty?

      indexes = {}.compare_by_identity
      systems.each { |sys| indexes[sys] = _index(sys) }
      registry = PlantRegistry.new(hvac_systems, indexes, system_ids, &method(:_plant_scope_problem))
      # Resolve from equipment roots before emitting any owner's unused notes. An unattached
      # source or an arbitrary IDref in the XML cannot establish usage of a remote plant.
      @reached = {}.compare_by_identity
      indexes.each do |sys, (index, duplicates)|
        index[:registry] = registry
        index[:contexts] = {}.compare_by_identity
        next unless duplicates.empty? && registry.retained?(sys)

        (index[:delivery].values + index[:other].values).each do |root|
          _context(sys, root, index).reached.each { |record| @reached[record] = true }
        end
      end
      unpaired = []
      results = systems.flat_map { |sys| _select_system(sys, *indexes.fetch(sys), unpaired) }
      _cross_system_hints(system_ids.nil? ? unpaired : unpaired.select { |u| system_ids.include?(u[:sys_id]) })
      results
    end

    private

    def _context(sys, record, index)
      index[:contexts][record] ||= Context.new(sys, record, index)
    end

    # Shared plants can serve different Sections of the same modeled building. Do not require
    # equal delivery scopes or reinterpret a link to another building as a local plant.
    def _plant_scope_problem(owner, plant, sys, delivery)
      return unless @building

      facility = REXML::XPath.first(owner, "ancestor::*[local-name()='Facility'][1]")
      return 'owner is in a different Facility' if facility && facility.attributes['ID'] != @building.facility_id

      [[owner, plant], [sys, delivery]].each do |system, record|
        links = (_linked_premises(system) + _linked_premises(record)).uniq
        problem = PremisesScope.identity_problems("HVACSystem #{system.attributes['ID']}", links, system.document, building: @building).first
        return problem if problem
      end
      nil
    end

    # @param unpaired [Array<Hash>] collects the pairing candidates left over on one side, with their
    #   Results, for _cross_system_hints
    def _select_system(sys, index, duplicates, unpaired)
      sys_id = sys.attributes['ID']
      deliveries = Context.nodes(sys, 'HeatingAndCoolingSystems/Deliveries/Delivery')
      others = Context.nodes(sys, 'OtherHVACSystems/OtherHVACSystem')

      unless duplicates.empty?
        return [_result(:conflicting_input, sys_id, [sys_id], [], nil, ["Duplicate IDs: #{duplicates.join(', ')}"])]
      end

      if deliveries.empty? && others.empty?
        principal = Context.texts(sys, 'PrimaryHVACSystemType') + Context.texts(sys, 'PrincipalHVACSystemType')
        # Sources and plants are detailed records too, so their IDs, not the HVACSystem's, are the
        # record IDs; the planner reads [sys_id] as family-level data (BaselineHvacPlanner#family_level?).
        # NoHeating and NoCooling placeholders record no equipment, so they leave the system family-level.
        detailed = SOURCE_AND_PLANT_PATHS.values.flat_map { |path| Context.nodes(sys, path) }.reject { |el| self.class.placeholder_source?(el) }
        unless detailed.empty?
          used = detailed.select { |record| @reached.key?(record) }
          unless used.empty?
            used_ids = used.map { |record| record.attributes['ID'] }
            note = _result(:integrated, sys_id, used_ids, [], nil,
                           ["Shared plant records #{used_ids.join(', ')} are supplied to other HVACSystems."],
                           configuration: 'Shared plant', blocking: false, basis: :doc)
            return [note, _unused_note(sys, index)].compact
          end
          ids = detailed.filter_map { |el| el.attributes['ID'] }
          listed = [ids.join(', '), ("family-level: #{principal.join(', ')}" unless principal.empty?)].compact.reject(&:empty?)
          referrers = _referrers(sys, ids)
          advice = if referrers.empty?
                     'add one that references them to select a topology.'
                   else
                     "referenced from #{referrers.join(', ')}, but no retained delivery reaches them. " \
                       'Only plants can be shared; sources and deliveries must be local.'
                   end
          return [_result(:missing_input, sys_id, ids, [], nil,
                          ["HVACSystem has HeatingSource, CoolingSource or plant records#{" (#{listed.join('; ')})" unless listed.empty?} " \
                           "but no Delivery or OtherHVACSystem records in this HVACSystem; #{advice}"])]
        end

        message = if principal.empty?
                    'HVACSystem has no Delivery or OtherHVACSystem records.'
                  else
                    "Only family-level data (#{principal.join(', ')}); detailed records are required to select a topology."
                  end
        return [_result(:missing_input, sys_id, [sys_id], [], nil, [message])]
      end

      # Recovery records that own their deliveries stay out of ventilation_links, so a DOAS or
      # ventilation-only unit linked to the same delivery is not a shared-link conflict; recovery
      # overlaps are caught in _select_recovery.
      # Recovery links name the delivery after economizer folding, as _select_recovery reads them.
      folded = _economizer_folds(deliveries)
      ventilation_links = Hash.new { |h, k| h[k] = [] }
      recovery_owned = []
      # Delivery ID => the OtherHVACSystems that take it out of conditioning selection (pairing hints).
      taken_by = Hash.new { |h, k| h[k] = [] }
      others.each do |other|
        links = Context.nodes(other, 'LinkedDeliveryIDs/LinkedDeliveryID').map { |link| link.attributes['IDref'] }
        if _recovery?(sys, other, index)
          next unless _recovery_owns_deliveries?(sys, other, index)

          # A folded delivery has its host's sources, so _recovery_own_path? can read the raw links.
          owned = links.map { |id| folded.fetch(id, id) }
          recovery_owned += owned
          owned.each { |id| taken_by[id] << other }
        elsif _consumes_deliveries?(sys, other, index)
          links.each do |id|
            ventilation_links[id] << other.attributes['ID']
            taken_by[id] << other
          end
        end
      end

      open = deliveries.reject do |d|
        id = d.attributes['ID']
        ventilation_links.key?(id) || recovery_owned.include?(id) || folded.key?(id)
      end
      consumed = taken_by.filter_map { |id, records| [index[:delivery][id], records.uniq] if index[:delivery][id] && !folded.key?(id) }
      pairs, paired_ids, hints, leftovers = _heating_with_terminal_cooling(sys, open, index, consumed)
      results = open.reject { |d| paired_ids.include?(d.attributes['ID']) }.map do |delivery|
        id = delivery.attributes['ID']
        result = _select_delivery(sys, delivery, index)
        # A pairing hint explains a blocking reason; a delivery that matches on its own needs none.
        result.messages = result.messages + [hints[id]] if hints.key?(id) && result.blocking? && result.status != :match
        unpaired << leftovers[id].merge(sys_id:, id:, result:) if leftovers.key?(id)
        result
      end
      fold_notes = folded.map { |delivery_id, host_id| _economizer_note(sys, index[:delivery][delivery_id], host_id) }
      # The PTAC deliveries of a pair that builds an air loop (only the central furnace variant does),
      # with the heating deliveries on that loop.
      loop_ptacs = pairs.select(&:air_loop).each_with_object({}) do |pair, by_id|
        (pair.group_key.drop(1) - pair.air_loop[:delivery_ids]).each { |id| by_id[id] = pair.air_loop[:delivery_ids] }
      end
      pairs + results + fold_notes + others.map { |other| _select_other(sys, other, index, ventilation_links, folded, loop_ptacs) } +
        [_unused_note(sys, index)].compact
    end

    # The HeatingSource, CoolingSource and plant records that no Delivery reaches, directly or through
    # a source, plant, reheat plant or condenser reference, and that no OtherHVACSystem references:
    # one non-blocking :unused note listing them, or nil. _select_system reports an HVACSystem with
    # neither Deliveries nor OtherHVACSystems itself. A source that is only NoHeating or NoCooling
    # records no equipment, so it is not listed.
    def _unused_note(sys, index)
      records = SOURCE_AND_PLANT_PATHS.keys.flat_map { |kind| index[kind].to_a }.to_h
      unused = records.reject { |_, record| @reached.key?(record) || self.class.placeholder_source?(record) }.keys
      return nil if unused.empty?

      sys_id = sys.attributes['ID']
      verb = unused.length == 1 ? 'is' : 'are'
      referrers = _referrers(sys, unused)
      elsewhere = referrers.empty? ? '' : " (referenced from #{referrers.join(', ')}, but not reached by a retained delivery)"
      _result(:missing_input, sys_id, unused, [], nil,
              ["Not modeled: #{unused.join(', ')} #{verb} not referenced by any Delivery in #{sys_id || 'the HVACSystem'}#{elsewhere}."],
              configuration: UNUSED_CONFIGURATION, blocking: false, basis: :unused)
    end

    # Raw mentions help explain unused records, but do not establish a valid equipment path.
    def _referrers(sys, ids)
      return [] if ids.empty? || sys.parent.nil?

      Context.nodes(sys.parent, 'HVACSystem').reject { |other| other.equal?(sys) }
             .select { |other| REXML::XPath.match(other, './/@IDref').any? { |ref| ids.include?(ref.value) } }
             .map { |other| other.attributes['ID'] || 'an HVACSystem without an ID' }
    end

    UNUSED_CONFIGURATION = 'Unreferenced records'

    # Extra delivery mechanisms are rejected, not ignored; reading an economizer-only
    # delivery as its central delivery's controls is BOSS policy, so it blocks without approximations.
    def _economizer_note(sys, delivery, host_id)
      delivery_id = delivery.attributes['ID']
      # _economizer_folds also folds a delivery with one reference into a host with the same single
      # reference (the absent-reference pair form, _absent_pair_reference_message).
      heating, cooling = ['HeatingSourceID', 'CoolingSourceID'].map { |path| Context.nodes(delivery, path).any? }
      shared = {
        [true, true] => 'the same heating and cooling sources as',
        [true, false] => 'the same heating source and no cooling source, as',
        [false, true] => 'the same cooling source and no heating source, as'
      }.fetch([heating, cooling])
      message = if @allow_approximations
                  "Delivery #{delivery_id} has only air-side economizer and reset controls, and #{shared} " \
                    "central delivery #{host_id}, so it is read as #{host_id}'s controls, not separate " \
                    'equipment. This is BOSS policy; without approximations an extra delivery mechanism is rejected, not ignored. ' \
                    "Economizer settings in the file are not transferred; the baseline economizer follows the standards template's rules."
                else
                  "Delivery #{delivery_id} has only air-side economizer and reset controls and no equipment of its own; " \
                    "extra delivery mechanisms are rejected, not ignored. Move them into #{host_id}'s " \
                    'CentralAirDistribution/FanBased (after ReheatSource), or allow approximations to read them as ' \
                    "#{host_id}'s controls."
                end
      _result(:missing_input, sys.attributes['ID'], [delivery_id, host_id], _premises(delivery, sys), nil, [message],
              configuration: 'Economizer-only delivery', blocking: @allow_approximations ? false : nil,
              basis: @allow_approximations ? :policy : nil)
    end

    # The heating_with_terminal_cooling variant of a heating-only delivery, or nil.
    def _separate_heating_variant(x)
      return nil if x.hs.nil? || !x.heating_only

      (TERMINAL_COOLING_HALVES.keys - [:cooling]).find { |variant| TERMINAL_COOLING_HALVES[variant][:required].call(x) }
    end

    # Heating-only deliveries (central gas furnace, or hot-water or electric perimeter baseboard) plus
    # cooling-only zone-equipment deliveries from PTACs, in the same HVACSystem and on the same
    # normalized premises (PremisesScope), are heating_with_terminal_cooling configurations:
    #   1. one heating and one PTAC delivery per premises key;
    #   2. then the leftovers as one configuration, when the heating deliveries share a variant and
    #      both sides split the same premises into distinct parts (_terminal_cooling_union?).
    # Configurations must not overlap premises (_terminal_cooling_overlap), and every configuration of
    # a variant must use one plant or furnace (_terminal_cooling_identity).
    # Leftovers on both sides give one blocking result; leftovers on one side, candidates without
    # premises, and candidates with their own broken references are selected alone, with a pairing
    # hint (_terminal_cooling_hints).
    # Each half is heating-only or cooling-only through an explicit NoCooling / NoHeating source (a
    # plain match) or a missing reference (BOSS policy; see _absent_pair_reference_message).
    # @param consumed [Array<Array(REXML::Element, Array<REXML::Element>)>] deliveries an
    #   OtherHVACSystem takes out of conditioning, with those records
    # @return [Array(Array<Result>, Array<String>, Hash{String => String}, Hash{String => Hash})] the
    #   results, the delivery IDs they cover, pairing hints by delivery ID, and the one-side leftovers
    #   ({ kind:, key: } by delivery ID)
    def _heating_with_terminal_cooling(sys, deliveries, index, consumed = [])
      contexts = deliveries.map { |d| _context(sys, d, index) }
      key = contexts.to_h { |x| [x, _scope_key(_premises(x.d, sys), sys)] }.to_proc
      halves = contexts.to_h { |x| [x, _terminal_cooling_half(x)] }
      # A candidate with its own conflicts is left to _select_delivery, which reports them; one with
      # no premises cannot be matched.
      unscoped, scoped = halves.select { |x, half| half && x.conflicts.empty? }.partition { |x, _| key.call(x).nil? }
      heating = scoped.filter_map { |x, (kind, variant)| [x, variant] if kind == :heating }
      cooling = scoped.filter_map { |x, (kind, _)| x if kind == :cooling }

      heating_by = heating.group_by { |x, _| key.call(x) }
      cooling_by = cooling.group_by { |x| key.call(x) }
      groups = (heating_by.keys & cooling_by.keys).filter_map do |scope|
        [heating_by[scope], cooling_by[scope]] if heating_by[scope].length == 1 && cooling_by[scope].length == 1
      end
      paired = groups.flat_map { |hs, cs| hs.map(&:first) + cs }
      left_heating = heating.reject { |x, _| paired.include?(x) }
      left_cooling = cooling - paired
      if _terminal_cooling_union?(sys, left_heating, left_cooling, key)
        groups << [left_heating, left_cooling]
        left_heating = []
        left_cooling = []
      end

      overlap, overlapping = _terminal_cooling_overlap(sys, groups)
      identity, conflicting = _terminal_cooling_identity(sys, groups - overlapping)
      kept = groups - overlapping - conflicting
      results = kept.map { |hs, cs| _terminal_cooling_result(sys, hs, cs) } + overlap + identity
      covered = groups.flat_map { |hs, cs| hs.map(&:first) + cs }
      unless left_heating.empty? || left_cooling.empty?
        results << _unpaired_terminal_cooling_result(sys, left_heating, left_cooling, key)
        covered += left_heating.map(&:first) + left_cooling
        left_heating = []
        left_cooling = []
      end
      left = left_heating.map { |x, variant| [x, :heating, variant] } + left_cooling.map { |x| [x, :cooling, nil] }
      consumed = consumed.filter_map do |delivery, records|
        x = _context(sys, delivery, index)
        half = _terminal_cooling_half(x)
        [x, half.first, _scope_key(_premises(delivery, sys), sys), records] if half
      end
      near = contexts.filter_map { |x| (found = _terminal_cooling_near(x, halves[x])) && [x, *found] }
      hints = _terminal_cooling_hints(sys, key, unscoped, left, near, kept, consumed)
      hints.merge!(_terminal_cooling_shape_hints(key, near, heating: heating.map(&:first), cooling:)) { |_, own, _| own }
      [results, covered.map { |x| x.d.attributes['ID'] }, hints, left.to_h { |x, kind, _| [x.d.attributes['ID'], { kind:, key: key.call(x) }] }]
    end

    # [:heating, variant] or [:cooling, nil] when a delivery passes a pairing half's :required check,
    # else nil. Plant references resolve first, so a broken one is among the conflicts.
    def _terminal_cooling_half(context)
      variant = _separate_heating_variant(context)
      return [:heating, variant] if variant

      [:cooling, nil] if !context.cs.nil? && context.cooling_only && TERMINAL_COOLING_HALVES[:cooling][:required].call(context)
    end

    # A delivery shaped like a pairing half that is not a candidate: [kind, :conflict] when its own
    # references are broken, [kind, :shape] when it fails the half's :required check; else nil.
    # Heating: heating-only baseboard or central air with a real HeatingSource. Cooling: cooling-only
    # zone equipment with a PTAC CoolingSource (or a broken CoolingSourceID). A broken NoCooling or
    # NoHeating reference (the explicit form's likely typo) counts as heating-only or cooling-only.
    def _terminal_cooling_near(context, half)
      return nil if half && context.conflicts.empty?

      reason = context.conflicts.empty? ? :shape : :conflict
      return [half.first, reason] if half

      x = context
      broken = ->(path, source) { source.nil? && !x.ref_ids(x.d, path).empty? }
      heating = (x.heating_only || broken.call('CoolingSourceID', x.cs)) && !x.ref_ids(x.d, 'HeatingSourceID').empty? &&
                x.absent(x.h, 'NoHeating') && (x.baseboard || !x.a.nil?)
      cooling = (x.cooling_only || broken.call('HeatingSourceID', x.hs)) && !x.ref_ids(x.d, 'CoolingSourceID').empty? && !x.z.nil? &&
                (x.cs.nil? || x.eq(x.dx, 'DXSystemType', 'Packaged terminal air conditioner (PTAC)'))
      return [:heating, reason] if heating

      [:cooling, reason] if cooling
    end

    # The pairing rule every pairing hint states, for a half of the given kind.
    def _pairing_rule(kind)
      partner = kind == :heating ? 'a cooling-only PTAC delivery' : 'a heating-only central gas furnace or perimeter baseboard delivery'
      "BOSS pairs it with #{partner} on the same premises in the same HVACSystem"
    end

    def _pairing_half(kind, variant) = kind == :heating ? "heating-only #{variant.tr('_', ' ')}" : 'cooling-only PTAC'

    def _pairing_partner(kind) = kind == :heating ? 'cooling-only PTAC' : 'heating-only'

    def _scope_text(scope) = scope.map { |p| "#{p[:type]} #{p[:id]}" }.join(', ')

    def _other_label(other)
      type = Context.nodes(other, 'OtherHVACType').first&.elements&.to_a&.first&.name || 'OtherHVACSystem'
      "#{other.attributes['ID']} (#{type})"
    end

    # Hints for pairing candidates that were not paired: without premises, left over on one side (no
    # other usable candidate on those premises, noting a partner with its own conflict or one that
    # cannot be paired, and the configurations that did pair), or whose partner an OtherHVACSystem
    # consumed (naming that record).
    # @param groups [Array] the configurations that pair (not those blocked as a whole)
    # @return [Hash{String => String}] by delivery ID
    def _terminal_cooling_hints(sys, key, unscoped, left, near, groups, consumed)
      sys_id = sys.attributes['ID']
      id = ->(x) { x.d.attributes['ID'] }
      hints = {}
      unscoped.each do |x, (kind, variant)|
        hints[id.call(x)] = "#{PAIRING}: #{id.call(x)} is a #{_pairing_half(kind, variant)} delivery, but neither it nor HVACSystem " \
                            "#{sys_id} has LinkedPremises, so BOSS cannot pair it. Link it and its #{_pairing_partner(kind)} delivery " \
                            '(or their HVACSystem) to the premises they serve.'
      end
      paired_text = groups.map { |hs, cs| "#{hs.map { |x, _| id.call(x) }.join(', ')} with #{cs.map { |x| id.call(x) }.join(', ')}" }
      left.each do |x, kind, variant|
        scope = key.call(x)
        other = kind == :heating ? :cooling : :heating
        lead = "#{PAIRING}: #{id.call(x)} is a #{_pairing_half(kind, variant)} delivery on #{_scope_text(scope)}."
        taken = consumed.select { |_, k, s, _| k == other && s == scope }
        unless taken.empty?
          links = taken.map { |cx, _, _, records| "#{id.call(cx)} is linked by #{records.map { |r| _other_label(r) }.join(' and ')}" }
          hints[id.call(x)] = "#{lead} Its #{_pairing_partner(kind)} partner #{links.join('; ')}, which takes it out of conditioning, " \
                              'so they were not paired.'
          next
        end

        notes = near.select { |nx, k, _| k == other && key.call(nx) == scope }.map do |nx, _, reason|
          reason == :conflict ? "#{id.call(nx)} has its own conflict" : "#{id.call(nx)} cannot be paired"
        end
        see = notes.length == 1 ? 'its reason' : 'their reasons'
        note = notes.empty? ? '' : " (#{notes.join('; ')}; see #{see})"
        already = if paired_text.empty?
                    ''
                  else
                    " Every #{_pairing_partner(kind)} delivery in #{sys_id} is already paired (#{paired_text.join('; ')}); if these " \
                      'premises overlap a pair, combine the deliveries that serve the same zones.'
                  end
        hints[id.call(x)] = "#{lead} #{_pairing_rule(kind)}, and #{sys_id} has no other usable #{_pairing_partner(kind)} delivery on " \
                            "those premises#{note}.#{already}"
      end
      hints
    end

    # Hints for deliveries shaped like a pairing half that fail its :required check, when a candidate
    # of the other kind serves the same premises (their own Result keeps its reason).
    # @return [Hash{String => String}] by delivery ID
    # @param candidates [Hash{Symbol => Array<Context>}] the scoped candidates of each kind
    def _terminal_cooling_shape_hints(key, near, candidates)
      near.each_with_object({}) do |(x, kind, reason), hints|
        next unless reason == :shape && !key.call(x).nil?

        partners = candidates[kind == :heating ? :cooling : :heating].select { |px| key.call(px) == key.call(x) }
        next if partners.empty?

        requirement = if kind == :heating
                        'the heating half must be a natural gas Furnace (HeatingMedium Air) on CentralAirDistribution, or a perimeter ' \
                          "baseboard on ElectricResistance or on a 'Hot water' boiler plant"
                      else
                        'the cooling half must be a packaged, air-cooled PTAC on ZoneEquipment with no Convection, Radiant or Other'
                      end
        hints[x.d.attributes['ID']] = "#{PAIRING}: #{x.d.attributes['ID']} is a #{kind == :heating ? 'heating-only' : 'cooling-only PTAC'} " \
                                      "delivery on #{_scope_text(key.call(x))}, but not one #{TERMINAL_COOLING_MEASURE} can pair: " \
                                      "#{requirement}. So BOSS did not pair it with #{_pairing_partner(kind)} delivery " \
                                      "#{partners.map { |px| px.d.attributes['ID'] }.join(', ')}."
      end
    end

    # A heating-only delivery in one HVACSystem and a cooling-only PTAC delivery in another, on the
    # same premises, were each left unpaired: say so on their blocking Results, in place of the
    # one-side hint. Pairing across HVACSystems stays unsupported even for a shared plant.
    def _cross_system_hints(unpaired)
      unpaired.group_by { |u| u[:key] }.each_value do |list|
        heating, cooling = list.partition { |u| u[:kind] == :heating }
        next if heating.empty? || cooling.empty? || list.map { |u| u[:sys_id] }.uniq.length < 2

        names = ->(us) { us.map { |u| "#{u[:id]} (HVACSystem #{u[:sys_id]})" }.join(', ') }
        text = "#{PAIRING}: heating-only #{names.call(heating)} and cooling-only PTAC #{names.call(cooling)} serve the same premises, " \
                    'but BOSS pairs deliveries only within one HVACSystem (sources and deliveries must be local). ' \
               'Put the paired deliveries and their sources in one HVACSystem.'
        list.each do |u|
          result = u[:result]
          next unless result.blocking? && result.status != :match

          result.messages = result.messages.reject { |m| m.start_with?(PAIRING) } + [text]
        end
      end
    end

    # Pass 2: the leftover heating deliveries (one variant) and PTAC deliveries serve the same
    # premises together. A side with several deliveries must split the premises into parts: each
    # links only Sections (not a 'Whole building' Section), Spaces or ThermalZones, and no part twice.
    def _terminal_cooling_union?(sys, heating, cooling, key)
      return false if heating.empty? || cooling.empty? || heating.map(&:last).uniq.length > 1
      return false if (heating.map(&:first) + cooling).any? { |x| key.call(x).nil? }

      parts = lambda do |list|
        next true if list.length == 1

        raw = list.flat_map { |x| _premises(x.d, sys).uniq }
        raw.all? { |p| ['Section', 'Space', 'ThermalZone'].include?(p[:type]) && !PremisesScope.whole_building_section?(p, sys.document) } &&
          raw.map { |p| [p[:type], p[:id]] }.uniq.length == raw.length
      end
      union = ->(list) { _scope_key(list.flat_map { |x| _premises(x.d, sys) }, sys) }
      parts.call(heating.map(&:first)) && parts.call(cooling) && union.call(heating.map(&:first)) == union.call(cooling)
    end

    # Two configurations on overlapping premises would put two heating_with_terminal_cooling systems in
    # the same zones, and two conditioning configurations cannot serve the same zones. The
    # planner merges same-argument pairs without checking, so the matcher blocks them here.
    # @return [Array(Array<Result>, Array)] blocking results, and the groups they replace
    def _terminal_cooling_overlap(sys, groups)
      doc = sys.document
      contexts = ->(group) { group.first.map(&:first) + group.last }
      scope = groups.to_h { |group| [group, _scope_key(contexts.call(group).flat_map { |x| _premises(x.d, sys) }, sys)] }
      clusters = []
      groups.each do |group|
        joined = clusters.select { |cluster| cluster.any? { |member| PremisesScope.overlap?(scope[member], scope[group], doc) } }
        clusters = (clusters - joined) << (joined.flatten(1) + [group]).sort_by { |member| groups.index(member) }
      end
      overlapping = clusters.select { |cluster| cluster.length > 1 }
      results = overlapping.map do |cluster|
        delivery_ids = ->(xs) { xs.map { |x| x.d.attributes['ID'] }.join(', ') }
        named = cluster.map { |hs, cs| "#{delivery_ids.call(hs.map(&:first))} with #{delivery_ids.call(cs)} (#{_scope_text(scope[[hs, cs]])})" }
        message = "#{PAIRING}: the pairs #{named.join('; ')} serve overlapping premises, and two #{TERMINAL_COOLING_MEASURE} " \
                  'configurations cannot serve the same zones. Combine the deliveries that serve the same zones, ' \
                  'or link each pair to premises distinct from the other pairs.'
        members = cluster.flat_map(&contexts)
        _result(:conflicting_input, sys.attributes['ID'], members.map { |x| x.d.attributes['ID'] },
                members.flat_map { |x| _premises(x.d, sys) }.uniq, nil, [message],
                configuration: TERMINAL_COOLING_CONFIGURATIONS[cluster.first.first.first.last])
      end
      [results, overlapping.flatten(1)]
    end

    # One measure call builds one plant (hot water) or one furnace loop, and the planner merges pairs
    # with the same arguments into one call, so a variant's configurations in one HVACSystem must
    # name one plant or furnace.
    # @return [Array(Array<Result>, Array)] blocking results, and the groups they replace
    def _terminal_cooling_identity(sys, groups)
      results = []
      conflicting = []
      groups.group_by { |hs, _| hs.first.last }.each do |variant, list|
        reader, plural, singular, built = TERMINAL_COOLING_IDENTITY[variant]
        next if reader.nil?

        records = list.flat_map { |hs, _| hs.map { |x, _| x.public_send(reader) } }.uniq { |r| r.attributes['ID'] }
        next if records.length < 2

        delivery_ids = ->(xs) { xs.map { |x| x.d.attributes['ID'] }.join(', ') }
        subject = if list.length == 1
                    "heating deliveries #{delivery_ids.call(list.first.first.map(&:first))}"
                  else
                    "the pairs #{list.map { |hs, cs| "#{delivery_ids.call(hs.map(&:first))} with #{delivery_ids.call(cs)}" }.join('; ')}"
                  end
        message = "#{PAIRING}: #{subject} use different #{plural} (#{records.map { |r| r.attributes['ID'] }.join(', ')}); " \
                  "#{TERMINAL_COOLING_MEASURE} builds one #{built} per call, so BOSS cannot keep them apart. " \
                  "Use one #{singular} for these deliveries."
        contexts = list.flat_map { |hs, _| hs.map(&:first) } + list.flat_map(&:last)
        ids = contexts.map { |x| x.d.attributes['ID'] } + records.map { |r| r.attributes['ID'] }
        premises = contexts.flat_map { |x| _premises(x.d, sys) }.uniq
        results << _result(:conflicting_input, sys.attributes['ID'], ids, premises, nil, [message],
                           configuration: TERMINAL_COOLING_CONFIGURATIONS[variant])
        conflicting += list
      end
      [results, conflicting]
    end

    # Heating and PTAC deliveries left over on both sides, all with premises: on different premises,
    # or more than one on the same premises. One blocking result covers them. It replaces an explicit
    # furnace's own Warm Air Furnace match, since the file describes a pairing that BOSS cannot build.
    def _unpaired_terminal_cooling_result(sys, heating, cooling, key)
      contexts = heating.map(&:first) + cooling
      # Raw premises first when they differ from the key, so a Site link is not shown only as its Building.
      describe = lambda do |x|
        scope = key.call(x)
        raw = _premises(x.d, sys).uniq.sort_by { |p| [p[:type], p[:id]] }
        "#{x.d.attributes['ID']} (#{raw == scope ? _scope_text(scope) : "#{_scope_text(raw)}, read as #{_scope_text(scope)}"})"
      end
      repeated = [heating.map { |x, _| key.call(x) }, cooling.map { |x| key.call(x) }].any? { |list| list.uniq.length < list.length }
      lead = if repeated
               'BOSS cannot tell which heating delivery goes with which PTAC delivery: more than one serves the same premises. ' \
                 'Give each heating delivery and its PTAC delivery the same LinkedPremises, distinct from the other pairs.'
             else
               "The heating and cooling deliveries must serve the same premises (#{TERMINAL_COOLING_MEASURE} builds both in the " \
                 'same zones). Link each heating delivery and its PTAC delivery to the same premises.'
             end
      message = "#{PAIRING}: heating #{heating.map { |x, _| describe.call(x) }.join(', ')}; cooling-only PTAC " \
                "#{cooling.map { |x| describe.call(x) }.join(', ')}. #{lead}"
      # With mixed variants, the first heating delivery's configuration labels the result.
      _result(:conflicting_input, sys.attributes['ID'], contexts.map { |x| x.d.attributes['ID'] },
              contexts.flat_map { |x| _premises(x.d, sys) }.uniq, nil, [message],
              configuration: TERMINAL_COOLING_CONFIGURATIONS[heating.first.last])
    end

    # One heating_with_terminal_cooling configuration: heating deliveries of one variant and the PTAC
    # deliveries on the same premises. Each half gets the single-delivery checks (reject rows, absent
    # and guards) through TERMINAL_COOLING_HALVES; any failure blocks the configuration.
    # @param heating [Array<Array(Context, String)>] heating Contexts with their variant
    # @param cooling [Array<Context>]
    def _terminal_cooling_result(sys, heating, cooling)
      variant = heating.first.last
      heaters = heating.map(&:first)
      configuration = TERMINAL_COOLING_CONFIGURATIONS[variant]
      delivery_ids = (heaters + cooling).map { |x| x.d.attributes['ID'] }
      # Heating deliveries first (planner reads record_ids.first), then PTAC deliveries, then sources and plants.
      ids = delivery_ids + ((heaters + cooling).flat_map { |x| [x.hs, x.cs] } + heaters.map(&:hp)).compact.map { |el| el.attributes['ID'] }
      premises = (heaters + cooling).flat_map { |x| _premises(x.d, sys) }.uniq
      sys_id = sys.attributes['ID']
      fail_with = lambda do |status, messages, label = configuration|
        _result(status, sys_id, ids, premises, nil, messages, configuration: label)
      end
      halves = heaters.map { |x| [x, TERMINAL_COOLING_HALVES[variant], 'heating'] } +
               cooling.map { |x| [x, TERMINAL_COOLING_HALVES[:cooling], 'cooling'] }

      # The pairing candidates have already passed source and plant resolution.
      rejects = halves.filter_map do |x, half, role|
        rows = _reject_rows(x, half[:supersedes])
        [x, role, rows] unless rows.empty?
      end
      unless rejects.empty?
        messages = rejects.map do |x, role, rows|
          id = x.d.attributes['ID']
          next "Delivery #{id} matches more than one configuration: #{rows.join(', ')}" if rows.length > 1

          "#{rows.first}: no buildingsync-measures-gem measure for this configuration (#{role} delivery #{id}), " \
            "so it is not paired into #{configuration}."
        end
        return fail_with.call(:conflicting_input, messages) if rejects.any? { |_, _, rows| rows.length > 1 }

        # The first heating half's row when one rejects, else the first cooling half's.
        return fail_with.call(:not_mappable, messages, rejects.first[2].first)
      end

      failures = halves.flat_map { |x, half, _| _rule_failures(half, x).map { |f| "#{x.d.attributes['ID']}: #{f}" } }
      fuels = variant == 'hot_water_baseboard' ? heaters.map { |x| x.boiler_fuel_check.first }.compact.uniq : []
      if fuels.length > 1
        read = heaters.map { |x| "#{x.boiler_fuel_record.last} '#{x.boiler_fuel_record.first}'" }.uniq
        failures << "#{PAIRING}: heating deliveries #{heaters.map { |x| x.d.attributes['ID'] }.join(', ')} use different boiler " \
                    "fuels (#{read.join(', ')}); #{TERMINAL_COOLING_MEASURE} builds one boiler loop with one boiler_fuel. " \
                    'Use one PrimaryFuel for the boiler plant and its HeatingSources.'
      end
      return fail_with.call(:conflicting_input, failures) unless failures.empty?

      # Other :check failures (the hot-water boiler's fuel) keep their own status.
      status, message, label = halves.filter_map { |x, half, _| _rule_check(half, x) }.first
      return fail_with.call(status, [message], label || configuration) if status

      arguments = { 'heating_source' => variant }
      arguments['boiler_fuel'] = fuels.first if variant == 'hot_water_baseboard'
      messages = [_terminal_cooling_generated(variant, fuels.first, heaters, cooling)]
      if delivery_ids.length > 2
        messages << "Heating deliveries #{heaters.map { |x| x.d.attributes['ID'] }.join(', ')} and PTAC deliveries " \
                    "#{cooling.map { |x| x.d.attributes['ID'] }.join(', ')} serve the same premises together, so they are one configuration."
      end
      absent = _absent_pair_reference_message(heaters, cooling)
      return fail_with.call(:missing_input, [absent]) if absent && !@allow_approximations

      messages << absent if absent
      # Every heating delivery of a union shares the one furnace loop, so recovery must link them all.
      layout = TERMINAL_COOLING_HALVES[variant][:air_loop]
      air_loop = layout && { layout:, delivery_ids: heaters.map { |x| x.d.attributes['ID'] } }
      _result(:match, sys_id, ids, premises, [:delivery_pair, *delivery_ids], messages,
              configuration:, measure: TERMINAL_COOLING_MEASURE, measure_arguments: arguments, basis: absent && :policy, air_loop:,
              plant_ids: heaters.first.plant_ids)
    end

    # The pair match's INFO text: what the measure builds, and the recorded source quantities it does
    # not use. The furnace HeatingSource is left out: its HS/Quantity guard holds it to 1. An absent
    # Quantity is not reported, and neither is a Quantity of 1, which is what the measure builds.
    def _terminal_cooling_generated(variant, boiler_fuel, heaters, cooling)
      generated = case variant
                  when 'central_gas_furnace'
                    'one constant-volume gas furnace air loop serving every zone in scope and supplying their outdoor air, ' \
                      "and one cooling-only PTAC without outdoor air per zone in scope#{TERMINAL_COOLING_ZONE_SCOPE}"
                  else
                    baseboard = variant == 'hot_water_baseboard' ? 'hot-water' : 'electric'
                    plant = variant == 'hot_water_baseboard' ? ", the baseboards on a new #{boiler_fuel} boiler loop" : ''
                    "one #{baseboard} baseboard and one cooling-only PTAC per zone in scope#{TERMINAL_COOLING_ZONE_SCOPE}#{plant}, " \
                      'the PTACs supplying outdoor air unless a DOAS or ventilation-only system is also planned'
                  end
      sources = (variant == 'central_gas_furnace' ? [] : heaters.map(&:hs)) + cooling.map(&:cs)
      quantities = sources.uniq { |s| s.attributes['ID'] }.flat_map do |s|
        Context.texts(s, 'Quantity').reject { |q| Integer(q, exception: false) == 1 }.map { |q| "#{s.attributes['ID']} Quantity #{q}" }
      end
      "Generated: #{generated}.#{" Not transferred: #{quantities.join(', ')}." unless quantities.empty?}"
    end

    # Both source references are required on every delivery, including explicit NoCooling /
    # NoHeating sources. Reading a missing reference on a pair half as none is BOSS policy: a WARN
    # note, or blocking missing input when approximations are not allowed.
    # @return [String, nil] nil for the explicit form
    def _absent_pair_reference_message(heating, cooling)
      absent = heating.select { |x| x.ref_ids(x.d, 'CoolingSourceID').empty? }
                      .map { |x| [x.d, 'CoolingSourceID', 'no cooling', 'a CoolingSource with NoCooling'] } +
               cooling.select { |x| x.ref_ids(x.d, 'HeatingSourceID').empty? }
                      .map { |x| [x.d, 'HeatingSourceID', 'no heating', 'a HeatingSource with NoHeating'] }
      return nil if absent.empty?

      unless @allow_approximations
        return "Missing #{absent.map { |d, ref, _, _| "#{d.attributes['ID']}/#{ref}" }.join(', ')}: every Delivery must reference both a HeatingSource and a CoolingSource; " \
               "add #{absent.map(&:last).uniq.join(' and ')}. BOSS reads a missing reference as none only when approximations are allowed."
      end

      "#{absent.map { |d, ref, _, _| "Delivery #{d.attributes['ID']} has no #{ref}" }.join(' and ')}; BOSS reads the missing " \
        "#{absent.length > 1 ? 'references' : 'reference'} as #{absent.map { |a| a[2] }.uniq.join(' and ')} for #{TERMINAL_COOLING_MEASURE}. " \
        'This is BOSS policy; without approximations every Delivery must reference both a HeatingSource and a CoolingSource, ' \
        'with an explicit NoCooling/NoHeating source when it has none. ' \
        "Add #{{ 1 => 'one', 2 => 'both' }.fetch(absent.length, 'them')} to remove this warning."
    end

    ECONOMIZER_ONLY_CHILDREN = ['AirSideEconomizer', 'SupplyAirTemperatureResetControl', 'StaticPressureResetControl'].freeze

    # A zone-equipment delivery whose only content is fan-based economizer/reset controls and
    # whose heating and cooling sources equal those of exactly one central-fan delivery describes
    # that central delivery's controls, not separate equipment. One side may be empty when the host
    # has the same single reference (the absent-reference form of a heating_with_terminal_cooling
    # furnace); a delivery with no references folds into nothing.
    # @return [Hash{String => String}] folded delivery ID => central delivery ID
    def _economizer_folds(deliveries)
      sources = ->(d) { ['HeatingSourceID', 'CoolingSourceID'].map { |p| Context.nodes(d, p).map { |n| n.attributes['IDref'] }.sort } }
      centrals = deliveries.select do |d|
        Context.texts(d, 'DeliveryType/CentralAirDistribution/AirDeliveryType') == ['Central fan']
      end
      deliveries.each_with_object({}) do |delivery, folds|
        next unless _economizer_only?(delivery)

        key = sources.call(delivery)
        next if key.all?(&:empty?)

        hosts = centrals.select { |c| sources.call(c) == key }
        folds[delivery.attributes['ID']] = hosts.first.attributes['ID'] if hosts.length == 1
      end
    end

    def _economizer_only?(delivery)
      return false unless (delivery.elements.to_a.map(&:name) - ['DeliveryType', 'HeatingSourceID', 'CoolingSourceID']).empty?

      type = Context.nodes(delivery, 'DeliveryType').first
      zone = type && Context.nodes(type, 'ZoneEquipment').first
      fan = zone && Context.nodes(zone, 'FanBased').first
      return false if fan.nil? || type.elements.to_a.length != 1 || zone.elements.to_a.length != 1

      names = fan.elements.to_a.map(&:name)
      names.include?('AirSideEconomizer') && (names - ECONOMIZER_ONLY_CHILDREN).empty?
    end

    # A MechanicalVentilation record with VentilationType None or no type names no ventilation
    # equipment. 'Unknown' is read as untyped (BOSS policy; the rule covers only None and absent).
    # Every other MechanicalVentilation child (rates, DCV, controls, capacity, makeup-air
    # source) is an unmapped property the topology match does not transfer.
    # @return [Symbol, nil] :none, :untyped, :unknown, or nil when the record is not a
    #   MechanicalVentilation-only record with one of those types
    def _untyped_ventilation_type(other)
      type_node = Context.nodes(other, 'OtherHVACType').first
      return nil if type_node.nil? || type_node.elements.to_a.map(&:name) != ['MechanicalVentilation']

      case Context.texts(type_node.elements.to_a.first, 'VentilationType')
      when [] then :untyped
      when ['None'] then :none
      when ['Unknown'] then :unknown
      end
    end

    # Unmapped MechanicalVentilation properties, named in a note so the reader sees what was ignored.
    def _ignored_ventilation_properties(other)
      mv = Context.nodes(other, 'OtherHVACType/MechanicalVentilation').first
      return [] if mv.nil?

      (mv.elements.to_a.map(&:name) - ['VentilationType']).uniq
    end

    def _ignored_suffix(other)
      ignored = _ignored_ventilation_properties(other)
      ignored.empty? ? '' : " Not transferred: #{ignored.map { |p| "MV/#{p}" }.join(', ')}."
    end

    # Outdoor air delivered through the linked deliveries' own air system, not separate equipment.
    def _integrated?(other)
      texts = Context.texts(other, 'Integration')
      !texts.empty? && texts.all? { |t| INTEGRATED.include?(t) }
    end

    def _recovery?(sys, other, index)
      x = _context(sys, other, index)
      !(Context.texts(x.mv(other), 'VentilationType') & RECOVERY_TYPES).empty?
    end

    # Recovery is modeled on the linked deliveries' existing air loops, so the linked
    # deliveries must be central air and stay selected as conditioning deliveries.
    # Order: explicit unsupported Integration (Stand-alone included), link checks, recovery on
    # ventilation equipment or its own air path, links to a pair's PTAC half, Integration inference,
    # central-air checks, the approximation gate, the building-type check, then property checks.
    # @param loop_ptacs [Hash{String => Array<String>}] see _select_other
    def _select_recovery(sys, other, index, linked_ids, premises, folded, ventilation_links, loop_ptacs = {})
      sys_id = sys.attributes['ID']
      linked_ids = linked_ids.map { |id| folded.fetch(id, id) }.uniq
      ids = [other.attributes['ID']] + linked_ids
      fail_with = lambda do |status, messages|
        _result(status, sys_id, ids, premises, nil, messages, configuration: RECOVERY_CONFIGURATION)
      end
      integration = Context.texts(other, 'Integration')
      hosts = linked_ids.flat_map { |id| ventilation_links.fetch(id, []) }.uniq.select do |other_id|
        VENTILATION_MEASURES.key?(Context.texts(index[:other][other_id], 'OtherHVACType/MechanicalVentilation/VentilationType').first)
      end
      host_failure = ["Recovery on ventilation equipment #{hosts.join(', ')}: no measure adds HRV/ERV " \
                      'to a DOAS or ventilation-only unit.']
      # Explicit unsupported Integration comes first: no link fix can make it mappable. A stand-alone
      # HRV/ERV on a DOAS or ventilation-only unit's delivery gets the more specific reason.
      if integration == [STAND_ALONE]
        return fail_with.call(:not_mappable, host_failure) unless hosts.empty?

        return fail_with.call(:not_mappable, ['Stand-alone HRV/ERV: no measure creates one; BOSS models ' \
                                              "recovery only when it is '#{RECOVERY_INTEGRATION}'."])
      end
      if !integration.empty? && integration != [RECOVERY_INTEGRATION]
        return fail_with.call(:not_mappable, ["Recovery with Integration '#{integration.join(', ')}' is not supported; " \
                                              "only '#{RECOVERY_INTEGRATION}'."])
      end
      return fail_with.call(:missing_input, ['Missing LinkedDeliveryIDs.']) if linked_ids.empty?

      recovery_links = Context.nodes(sys, 'OtherHVACSystems/OtherHVACSystem')
                              .select { |o| _recovery?(sys, o, index) }
                              .flat_map do |o|
                                Context.nodes(o, 'LinkedDeliveryIDs/LinkedDeliveryID')
                                       .map { |l| folded.fetch(l.attributes['IDref'], l.attributes['IDref']) }.uniq
                              end
      conflicts = linked_ids.reject { |id| index[:delivery].key?(id) }
                            .map { |id| "LinkedDeliveryID '#{id}' does not resolve to a Delivery" }
      conflicts += linked_ids.select { |id| recovery_links.count(id) > 1 }.uniq
                             .map { |id| "Delivery '#{id}' is linked more than once by recovery records" }
      return fail_with.call(:conflicting_input, conflicts) unless conflicts.empty?

      return fail_with.call(:not_mappable, host_failure) unless hosts.empty?

      if _recovery_own_path?(sys, other, index)
        return fail_with.call(:not_mappable, ["Recovery on a ventilation-only air path: linked deliveries #{linked_ids.join(', ')} " \
                                              'have NoHeating and NoCooling. No measure creates a separate HRV/ERV; BOSS models recovery ' \
                                              'only on a conditioning air loop.'])
      end

      ptac_links = _recovery_ptac_link_messages(linked_ids, loop_ptacs)
      return fail_with.call(:conflicting_input, ptac_links) unless ptac_links.empty?

      contexts = linked_ids.map { |id| _context(sys, index[:delivery][id], index) }
      conflicts = contexts.flat_map(&:conflicts).uniq
      return fail_with.call(:conflicting_input, conflicts) unless conflicts.empty?

      non_central = contexts.reject { |x| x.exists(x.d, 'DeliveryType/CentralAirDistribution') }.map { |x| x.d.attributes['ID'] }
      messages = []
      if integration.empty?
        unless non_central.empty?
          return fail_with.call(:missing_input, ["Recovery ventilation has no Integration, and it can't be inferred: " \
                                                 "#{non_central.map { |id| "Delivery '#{id}'" }.join(', ')} " \
                                                 "#{non_central.length == 1 ? 'is' : 'are'} not central air distribution. " \
                                                 "BOSS models recovery only as '#{RECOVERY_INTEGRATION}'."])
        end

        messages << "Integration inferred as '#{RECOVERY_INTEGRATION}' because every linked delivery is central air."
      end
      unless non_central.empty?
        return fail_with.call(:conflicting_input, non_central.map { |id| "Delivery '#{id}' must be central air distribution" })
      end

      # buildingsync-measures-gem has no measure that creates recovery; BOSS models it with
      # ComStock's upgrade measure by policy. Property checks come after this gate, so strict mode
      # always reports the missing measure for an otherwise well-formed record.
      unless @allow_approximations
        return fail_with.call(:not_mappable, ["#{RECOVERY_CONFIGURATION}: no buildingsync-measures-gem measure adds it; " \
                                              'BOSS models it with ComStock only when approximations are allowed.'])
      end

      if COMSTOCK_RECOVERY_EXCLUDED_BUILDING_TYPES.any? { |t| t.casecmp?(@building_type.to_s) }
        return _result(:not_mappable, sys_id, ids, premises, nil,
                       ["Not modeled: ComStock's recovery measure excludes building type '#{@building_type}', and " \
                        'buildingsync-measures-gem has no measure that adds recovery. The baseline has no audited ' \
                        'heat or energy recovery (any recovery 90.1 requires is still added by the sizing step).'],
                       configuration: RECOVERY_CONFIGURATION, blocking: false, basis: :policy)
      end

      # One control-property rule (see _select_other): DemandControlVentilation, VentilationControlMethods
      # and VentilationZoneControl block only on stand-alone DOAS and Ventilation Only.
      # Here they are unmapped properties named in the note. MakeupAirSourceID is the one recovery
      # exception: it names another system as the air source.
      x_probe = _context(sys, other, index)
      mv = x_probe.mv(other)
      failures = []
      if x_probe.exists(mv, 'MakeupAirSourceID')
        failures << 'MV/MakeupAirSourceID names another system as the air source, which conflicts with recovery on ' \
                    'the linked central air loop.'
      end
      failures << 'Guard failed: O/PrimaryFuel' unless x_probe.guard(other, 'PrimaryFuel', ELECTRIC)
      return fail_with.call(:conflicting_input, failures) unless failures.empty?

      ventilation_type = (Context.texts(mv, 'VentilationType') & RECOVERY_TYPES).first
      messages << 'Modeled with the ComStock recovery measure, which buildingsync-measures-gem does not provide.'
      messages << RECOVERY_TYPE_NOTES.fetch(ventilation_type)
      messages << RECOVERY_RUN_TIME_NOTE + _ignored_suffix(other)
      # ComStock takes no arguments; ventilation_type selects the planner's HRV or ERV modifier.
      _result(:match, sys_id, ids, premises, [:recovery, other.attributes['ID']], messages,
              configuration: RECOVERY_CONFIGURATION, measure: RECOVERY_MEASURE, basis: :policy,
              measure_arguments: { 'ventilation_type' => ventilation_type })
    end

    # Recovery linked to the PTAC half of a pair that builds an air loop: the PTACs take no outdoor air
    # in the model, so recovery goes on the heating deliveries' loop. Whatever the Integration, the
    # links must name only those deliveries. One message per pair.
    def _recovery_ptac_link_messages(linked_ids, loop_ptacs)
      linked_ids.select { |id| loop_ptacs.key?(id) }.group_by { |id| loop_ptacs[id] }.map do |heating, ptacs|
        quoted = ->(ids) { ids.map { |id| "'#{id}'" }.join(', ') }
        subject = ptacs.length == 1 ? "Delivery #{quoted.call(ptacs)} is a cooling-only PTAC" : "Deliveries #{quoted.call(ptacs)} are cooling-only PTACs"
        furnace = heating.length == 1 ? 'delivery' : 'deliveries'
        "#{subject} paired with central furnace #{furnace} #{quoted.call(heating)}. The PTACs take no outdoor air in the model; " \
          "all outdoor air goes through the furnace air loop, so recovery is modeled there. Link the recovery record to #{quoted.call(heating)} only."
      end
    end

    RECOVERY_TYPE_NOTES = {
      'Heat recovery ventilator' => 'ComStock adds an HRV or an ERV depending on climate zone; BOSS then sets latent ' \
                                    'effectiveness to 0 on every heat exchanger to match the audited HRV. Where ComStock ' \
                                    "chose an ERV (humid zones), sensible effectiveness stays at ComStock's ERV value " \
                                    '(0.675) rather than its HRV value (about 0.75). Exchangers that 90.1 requires keep ' \
                                    'sensible 0.70/0.75.',
      'Energy recovery ventilator' => 'ComStock adds an ERV in humid climate zones and an HRV elsewhere; BOSS then applies ' \
                                      'the comstock_erv preset to every heat exchanger, including those 90.1 requires, ' \
                                      'to model the audited ERV in every climate zone. Audited effectiveness values are not transferred.'
    }.freeze
    # Which loops get a 90.1 exchanger or are skipped by ComStock is decided only at run time.
    RECOVERY_RUN_TIME_NOTE = 'Where 90.1 requires energy recovery, the sizing step adds the heat exchanger and ComStock ' \
                             'leaves that air loop alone. ComStock also adds no recovery to air loops serving only ' \
                             'kitchen or dining zones, so those loops have recovery only if 90.1 requires it.'

    # A recovery record on its own air path: every link resolves to a delivery marked both
    # NoHeating and NoCooling. Missing sources are missing data, not an own path.
    def _recovery_own_path?(sys, other, index)
      ids = Context.nodes(other, 'LinkedDeliveryIDs/LinkedDeliveryID').map { |l| l.attributes['IDref'] }
      !ids.empty? && ids.all? do |id|
        delivery = index[:delivery][id]
        next false if delivery.nil?

        x = _context(sys, delivery, index)
        x.exists(x.h, 'NoHeating') && x.exists(x.c, 'NoCooling')
      end
    end

    # Ventilation equipment that replaces a delivery owns it (D1): a stand-alone HRV/ERV, or
    # one on its own air path. Integrated recovery keeps its deliveries selected as conditioning.
    def _recovery_owns_deliveries?(sys, other, index)
      Context.texts(other, 'Integration') == [STAND_ALONE] || _recovery_own_path?(sys, other, index)
    end

    def _explicit_no_hvac?(x)
      !x.d.nil? && x.exists(x.h, 'NoHeating') && x.exists(x.c, 'NoCooling') && x.absent(x.d, 'DeliveryType')
    end

    # Untyped or None ventilation records own their linked deliveries only when every one is
    # explicitly unconditioned; otherwise those deliveries are still evaluated as conditioning
    # deliveries, so a record with extra MechanicalVentilation children cannot hide the
    # conditioning match. Integrated records never own their deliveries; recovery records are
    # handled by _recovery_owns_deliveries?.
    # Other equipment records (spot exhaust, air cleaners, ...) still do; their results block,
    # so the plan falls back either way.
    # TODO: when those become non-blocking notes, apply the same rule to them too.
    def _consumes_deliveries?(sys, other, index)
      return false if _recovery?(sys, other, index) || _integrated?(other)
      return true if _untyped_ventilation_type(other).nil?

      ids = Context.nodes(other, 'LinkedDeliveryIDs/LinkedDeliveryID').map { |l| l.attributes['IDref'] }
      !ids.empty? && ids.all? do |id|
        delivery = index[:delivery][id]
        !delivery.nil? && _explicit_no_hvac?(_context(sys, delivery, index))
      end
    end

    def _index(sys)
      kinds = { delivery: 'HeatingAndCoolingSystems/Deliveries/Delivery', **SOURCE_AND_PLANT_PATHS,
                other: 'OtherHVACSystems/OtherHVACSystem' }
      seen = Hash.new(0)
      index = kinds.transform_values do |path|
        Context.nodes(sys, path).each_with_object({}) do |el, by_id|
          id = el.attributes['ID']
          next if id.nil?

          seen[id] += 1
          by_id[id] = el
        end
      end
      [index, seen.select { |_, count| count > 1 }.keys]
    end

    def _select_delivery(sys, delivery, index)
      x = _context(sys, delivery, index)
      ids = [delivery, x.hs, x.cs].compact.map { |el| el.attributes['ID'] }
      premises = _premises(delivery, sys)

      missing = []
      missing << 'Delivery/HeatingSourceID' if x.ref_ids(delivery, 'HeatingSourceID').empty?
      missing << 'Delivery/CoolingSourceID' if x.ref_ids(delivery, 'CoolingSourceID').empty?
      missing << 'LinkedPremises on Delivery or HVACSystem' if premises.empty?
      return _result(:conflicting_input, sys.attributes['ID'], ids, premises, nil, x.conflicts) unless x.conflicts.empty?
      return _result(:missing_input, sys.attributes['ID'], ids, premises, nil, missing.map { |m| "Missing #{m}" }) unless missing.empty?

      hits = DELIVERY_RULES.select { |rule| rule[:required].call(x) }
      not_mappable = _reject_rows(x)

      if hits.length + not_mappable.length > 1
        names = hits.map { |r| r[:configuration] } + not_mappable
        return _result(:conflicting_input, sys.attributes['ID'], ids, premises, nil,
                       ["Delivery matches more than one configuration: #{names.join(', ')}"])
      end

      if not_mappable.length == 1
        return _result(:not_mappable, sys.attributes['ID'], ids, premises, nil, [_not_mappable_message(not_mappable.first, x)],
                       configuration: not_mappable.first)
      end

      rule = hits.first
      if rule.nil?
        return _result(:missing_input, sys.attributes['ID'], ids, premises, nil,
                       ['Detailed HVAC data does not identify a supported or known configuration.'])
      end

      group_key = _group_key(rule[:group], x)
      if rule[:status] == :mapping_gap
        return _result(:mapping_gap, sys.attributes['ID'], ids, premises, group_key, [rule[:gap]],
                       configuration: rule[:configuration], measure: rule[:measure])
      end

      failures = _rule_failures(rule, x)
      unless failures.empty?
        return _result(:conflicting_input, sys.attributes['ID'], ids, premises, group_key, failures,
                       configuration: rule[:configuration])
      end
      status, message, label = _rule_check(rule, x)
      return _result(status, sys.attributes['ID'], ids, premises, group_key, [message], configuration: label || rule[:configuration]) if status

      _result(:match, sys.attributes['ID'], ids, premises, group_key, [],
              configuration: rule[:configuration], measure: rule[:measure], plant_ids: x.plant_ids,
              measure_arguments: rule[:arguments] ? rule[:arguments].call(x) : {},
              air_loop: rule[:air_loop] && { layout: rule[:air_loop], delivery_ids: [delivery.attributes['ID']] })
    end

    # A cooling-only PTAC, or a heating-only perimeter baseboard that a pairing half would take, is
    # built only as one half of hvac_heating_with_terminal_cooling; the pairing hint appended in
    # _select_system says why it was not paired. Other rows keep the generic text.
    def _not_mappable_message(row, context)
      id = context.d.attributes['ID']
      if row == 'Cooling-only PTAC'
        return "Cooling-only PTAC: Delivery #{id} has a PTAC CoolingSource and a NoHeating HeatingSource. buildingsync-measures-gem " \
               "builds a cooling-only PTAC only as the cooling half of #{TERMINAL_COOLING_MEASURE}, not on its own."
      end
      if row == 'Baseboard / radiator' && context.exists(context.c, 'NoCooling') &&
         ['electric_baseboard', 'hot_water_baseboard'].include?(_separate_heating_variant(context))
        return "Baseboard / radiator: Delivery #{id} is heating-only perimeter baseboard (NoCooling). buildingsync-measures-gem builds " \
               "perimeter baseboard only as the heating half of #{TERMINAL_COOLING_MEASURE}, with cooling-only PTACs, not on its own."
      end
      "#{row}: no buildingsync-measures-gem measure for this configuration."
    end

    # NOT_MAPPABLE_DELIVERY rows that fire on a Context, minus rows whose supersedes lambda is true.
    def _reject_rows(context, supersedes = {})
      NOT_MAPPABLE_DELIVERY.filter_map do |name, test|
        name if test.call(context) && !supersedes.fetch(name, ->(_x) { false }).call(context)
      end
    end

    # Failed :absent and :guards checks of a DELIVERY_RULES match row or a TERMINAL_COOLING_HALVES half,
    # plus a :conflicting_input :check failure.
    def _rule_failures(rule, context)
      check = rule[:check]&.call(context)
      rule[:absent].call(context).map { |p| "#{p} must be absent" } +
        rule[:guards].call(context).reject { |_, ok| ok }.map { |name, _| "Guard failed: #{name}" } +
        (check&.first == :conflicting_input ? [check[1]] : [])
    end

    # A :check failure with a status other than :conflicting_input, or nil.
    # @return [Array(Symbol, String, String|nil), nil] status, message, configuration override
    def _rule_check(rule, context)
      check = rule[:check]&.call(context)
      check unless check.nil? || check.first == :conflicting_input
    end

    # @param loop_ptacs [Hash{String => Array<String>}] PTAC delivery ID => the heating deliveries on
    #   its pair's air loop (_select_system)
    def _select_other(sys, other, index, ventilation_links, folded = {}, loop_ptacs = {})
      sys_id = sys.attributes['ID']
      other_id = other.attributes['ID']
      linked_ids = Context.nodes(other, 'LinkedDeliveryIDs/LinkedDeliveryID').map { |l| l.attributes['IDref'] }
      ids = [other_id] + linked_ids
      premises = _premises(other, sys)
      type_node = Context.nodes(other, 'OtherHVACType').first
      equipment = type_node.nil? ? [] : type_node.elements.to_a.map(&:name)

      unsupported = equipment.filter_map { |name| OTHER_EQUIPMENT_NOT_MAPPABLE[name] }.uniq
      unless unsupported.empty?
        return _result(:not_mappable, sys_id, ids, premises, nil,
                       unsupported.map { |c| "#{c}: no buildingsync-measures-gem measure for this configuration." },
                       configuration: unsupported.join(', '))
      end

      x_probe = _context(sys, other, index)
      mv = x_probe.mv(other)
      ventilation_types = Context.texts(mv, 'VentilationType')
      if ventilation_types.length > 1
        return _result(:conflicting_input, sys_id, ids, premises, nil, ['Multiple VentilationType values.'])
      end

      if mv.nil?
        return _result(:missing_input, sys_id, ids, premises, nil,
                       ['OtherHVACSystem does not identify a supported ventilation configuration.'])
      end

      ventilation_type = ventilation_types.first
      if RECOVERY_TYPES.include?(ventilation_type) || VENTILATION_MEASURES.key?(ventilation_type)
        premises = _ventilation_premises(other, sys, index, linked_ids, folded)
      end
      # Order matters: recovery and exhaust-only come before the integrated check, so an integrated
      # HRV/ERV keeps its own rules (ComStock recovery or a blocking result) and is never reduced to
      # an integrated-outdoor-air note that drops the heat recovery.
      if RECOVERY_TYPES.include?(ventilation_type)
        return _select_recovery(sys, other, index, linked_ids, premises, folded, ventilation_links, loop_ptacs)
      end

      if NOT_MAPPABLE_OTHER.key?(ventilation_type)
        configuration = NOT_MAPPABLE_OTHER[ventilation_type]
        return _result(:not_mappable, sys_id, ids, premises, nil,
                       ["#{configuration}: no buildingsync-measures-gem measure creates this equipment."],
                       configuration: configuration)
      end

      return _select_integrated(sys_id, other, ids, premises, linked_ids, index, ventilation_type) if _integrated?(other)

      untyped_type = _untyped_ventilation_type(other)
      return _select_untyped_ventilation(sys, other, ids, premises, linked_ids, index, ventilation_links, untyped_type) if untyped_type

      if ventilation_type.nil?
        return _result(:missing_input, sys_id, ids, premises, nil,
                       ['OtherHVACSystem does not identify a supported ventilation configuration.'])
      end

      return _result(:missing_input, sys_id, ids, premises, nil, ['Missing LinkedDeliveryIDs.']) if linked_ids.empty?

      # Untyped or None ventilation records on conditioned deliveries never register in
      # ventilation_links (see _consumes_deliveries?), so several of them on one conditioned delivery
      # are not a shared-link conflict, the same as integrated records. This check fires only for
      # deliveries that consuming records share.
      shared = linked_ids.select { |id| ventilation_links[id].length > 1 }
      broken = linked_ids.reject { |id| index[:delivery].key?(id) }
      conflicts = broken.map { |id| "LinkedDeliveryID '#{id}' does not resolve to a Delivery" } +
                  shared.map { |id| "Delivery '#{id}' is linked by more than one OtherHVACSystem" }
      return _result(:conflicting_input, sys_id, ids, premises, nil, conflicts) unless conflicts.empty?

      contexts = linked_ids.map { |id| _context(sys, index[:delivery][id], index) }
      linked_conflicts = contexts.flat_map(&:conflicts)
      return _result(:conflicting_input, sys_id, ids, premises, nil, linked_conflicts) unless linked_conflicts.empty?

      configuration, measure = VENTILATION_MEASURES[ventilation_type]
      if configuration.nil?
        return _result(:missing_input, sys_id, ids, premises, nil,
                       ["VentilationType '#{ventilation_type}' does not identify a supported configuration."])
      end

      if contexts.any?(&:conditioned)
        return _result(:not_mappable, sys_id, ids, premises, nil,
                       ['Conditioned DOAS / makeup-air unit: neither ventilation measure creates conditioning coils.'],
                       configuration: 'Conditioned DOAS / heated or cooled makeup-air unit')
      end

      required = contexts.all? do |x|
        x.exists(x.d, 'DeliveryType/CentralAirDistribution') && x.eq(x.a, 'AirDeliveryType', 'Central fan') &&
          x.eq(x.a, 'TerminalUnit', 'CAV terminal box no reheat') && x.eq(x.a, 'ReheatSource', 'None') &&
          x.exists(x.h, 'NoHeating') && x.exists(x.c, 'NoCooling')
      end && Context.texts(other, 'Integration') == ['Stand-alone']
      unless required
        return _result(:missing_input, sys_id, ids, premises, nil,
                       ["#{configuration} requires Stand-alone integration and unconditioned single-duct CAV deliveries."])
      end

      mv = x_probe.mv(other)
      # These control properties must be absent or pass their guards for stand-alone DOAS and
      # Ventilation Only; everywhere else they are unmapped properties named in a note.
      failures = contexts.flat_map { |x| self.class.central_air_absent(x) }.uniq.map { |p| "#{p} must be absent" }
      failures += ['MakeupAirSourceID', 'VentilationControlMethods', 'VentilationZoneControl']
                  .select { |p| x_probe.exists(mv, p) }.map { |p| "MV/#{p} must be absent" }
      failures << 'Guard failed: MV/DemandControlVentilation' unless x_probe.guard(mv, 'DemandControlVentilation', ['false', '0'])
      failures << 'Guard failed: O/PrimaryFuel' unless x_probe.guard(other, 'PrimaryFuel', ELECTRIC)
      failures << 'Guard failed: O/Quantity' unless x_probe.quantity_guard(other, 'Quantity')
      return _result(:conflicting_input, sys_id, ids, premises, nil, failures, configuration: configuration) unless failures.empty?

      _result(:match, sys_id, ids, premises, [:other, other_id], [], configuration: configuration, measure: measure)
    end

    INTEGRATED_CONFIGURATION = 'Integrated outdoor air'
    NO_VENTILATION_CONFIGURATION = 'No separate ventilation equipment'

    # Outdoor air integrated with the linked deliveries' own air system, for any
    # VentilationType except DOAS, does not block the conditioning match. Links, if any, must resolve.
    # Integrated records never register links, so the shared-link check does not apply to them.
    def _select_integrated(sys_id, other, ids, premises, linked_ids, index, ventilation_type)
      if ventilation_type == 'Dedicated outdoor air system'
        return _result(:conflicting_input, sys_id, ids, premises, nil,
                       ['A dedicated outdoor air system is separate equipment, so it cannot be integrated with ' \
                        'the linked deliveries.'],
                       configuration: INTEGRATED_CONFIGURATION)
      end

      broken = linked_ids.reject { |id| index[:delivery].key?(id) }
      unless broken.empty?
        return _result(:conflicting_input, sys_id, ids, premises, nil,
                       broken.map { |id| "LinkedDeliveryID '#{id}' does not resolve to a Delivery" },
                       configuration: INTEGRATED_CONFIGURATION)
      end

      text = if linked_ids.empty?
               "Outdoor air is integrated with the conditioning equipment's air system; no separate ventilation equipment is modeled."
             else
               "Outdoor air is integrated with the linked deliveries' air system; they are selected as conditioning deliveries."
             end
      _result(:integrated, sys_id, ids, premises, nil, ["#{text}#{_ignored_suffix(other)}"],
              configuration: INTEGRATED_CONFIGURATION, blocking: false, basis: :doc)
    end

    # VentilationType None or untyped on conditioned deliveries names no ventilation equipment
    # and does not block the conditioning match. None on deliveries that are all explicitly
    # unconditioned is explicit no HVAC, which blocks, because the whole-building
    # HVAC steps would condition those zones.
    def _select_untyped_ventilation(sys, other, ids, premises, linked_ids, index, ventilation_links, untyped_type)
      sys_id = sys.attributes['ID']
      return _result(:missing_input, sys_id, ids, premises, nil, ['Missing LinkedDeliveryIDs.']) if linked_ids.empty?

      # These records on conditioned deliveries never register in ventilation_links (see
      # _consumes_deliveries?), so several of them on one conditioned delivery are not a shared-link
      # conflict, the same as integrated records. This check fires only for deliveries that consuming
      # records share.
      shared = linked_ids.select { |id| ventilation_links[id].length > 1 }
      broken = linked_ids.reject { |id| index[:delivery].key?(id) }
      conflicts = broken.map { |id| "LinkedDeliveryID '#{id}' does not resolve to a Delivery" } +
                  shared.map { |id| "Delivery '#{id}' is linked by more than one OtherHVACSystem" }
      return _result(:conflicting_input, sys_id, ids, premises, nil, conflicts) unless conflicts.empty?

      contexts = linked_ids.map { |id| _context(sys, index[:delivery][id], index) }
      linked_conflicts = contexts.flat_map(&:conflicts)
      return _result(:conflicting_input, sys_id, ids, premises, nil, linked_conflicts) unless linked_conflicts.empty?

      explicit = contexts.select { |x| _explicit_no_hvac?(x) }
      if explicit.length == contexts.length
        if untyped_type == :none
          return _result(:no_hvac, sys_id, ids, premises, nil,
                         ["Deliveries #{linked_ids.join(', ')} are explicitly unconditioned (NoHeating, NoCooling, " \
                          'no DeliveryType), but the baseline HVAC steps apply to all model zones and would condition them.'],
                         configuration: 'Explicitly no HVAC')
        end

        return _result(:missing_input, sys_id, ids, premises, nil,
                       ['MechanicalVentilation without VentilationType None on explicitly unconditioned deliveries ' \
                        "#{linked_ids.join(', ')}; VentilationType None marks them as having no HVAC."])
      end
      unless explicit.empty?
        return _result(:missing_input, sys_id, ids, premises, nil,
                       ['MechanicalVentilation links both explicitly unconditioned deliveries ' \
                        "(#{explicit.map { |x| x.d.attributes['ID'] }.join(', ')}) and conditioned deliveries."])
      end
      # The None or untyped rule applies only when at least one linked delivery is not marked both
      # NoHeating and NoCooling. Deliveries with both markers and a DeliveryType are ventilation deliveries.
      if contexts.all? { |x| x.exists(x.h, 'NoHeating') && x.exists(x.c, 'NoCooling') }
        return _result(:conflicting_input, sys_id, ids, premises, nil,
                       ["MechanicalVentilation links only unconditioned ventilation deliveries (#{linked_ids.join(', ')}); " \
                        'a MechanicalVentilation record with VentilationType None, Unknown or no type needs at least one conditioned delivery.'])
      end

      suffix = _ignored_suffix(other)
      selected = 'the linked deliveries are selected as conditioning deliveries.'
      case untyped_type
      when :none
        _result(:no_hvac, sys_id, ids, premises, nil,
                ["VentilationType None names no ventilation equipment; #{selected}#{suffix}"],
                configuration: NO_VENTILATION_CONFIGURATION, blocking: false, basis: :doc)
      when :untyped
        _result(:missing_input, sys_id, ids, premises, nil,
                ["MechanicalVentilation has no VentilationType, so it names no separate ventilation equipment; #{selected}#{suffix}"],
                configuration: NO_VENTILATION_CONFIGURATION, blocking: false, basis: :doc)
      when :unknown
        unless @allow_approximations
          return _result(:missing_input, sys_id, ids, premises, nil,
                         ["VentilationType 'Unknown' does not identify a supported configuration."])
        end

        _result(:missing_input, sys_id, ids, premises, nil,
                ["VentilationType Unknown is read as untyped, so it names no separate ventilation equipment; #{selected}#{suffix}"],
                configuration: NO_VENTILATION_CONFIGURATION, blocking: false, basis: :policy)
      end
    end

    def _group_key(group, x)
      case group
      when :delivery then [:delivery, x.d.attributes['ID']]
      when :cooling_source then [:cooling_source, x.cs_id]
      when :plants then [:plants, x.hp&.attributes&.[]('ID'), x.cp&.attributes&.[]('ID'), x.cn_chiller&.attributes&.[]('ID')]
      end
    end

    # LinkedPremises references as [{ type: 'ThermalZone', id: 'ThermalZone-1' }, ...]. A record
    # without its own links inherits the parent HVACSystem's links (ventilation and recovery records:
    # _ventilation_premises).
    def _premises(record, sys)
      own = _linked_premises(record)
      own.empty? ? _linked_premises(sys) : own
    end

    # A DOAS, ventilation-only or recovery record serves what its linked deliveries serve: its own
    # LinkedPremises; else, when LinkedDeliveryIDs resolve, the union of those deliveries' premises
    # (each delivery's own, else the HVACSystem's, as _premises reads them); else the HVACSystem's.
    # Links name a folded economizer-only delivery's host, as _select_recovery reads them.
    def _ventilation_premises(other, sys, index, linked_ids, folded)
      own = _linked_premises(other)
      return own unless own.empty?

      deliveries = linked_ids.map { |id| folded.fetch(id, id) }.uniq.filter_map { |id| index[:delivery][id] }
      served = deliveries.flat_map { |delivery| _premises(delivery, sys) }.uniq
      served.empty? ? _linked_premises(sys) : served
    end

    # PremisesScope.key against the building this match call models.
    def _scope_key(premises, sys) = PremisesScope.key(premises, sys.document, building: @building)

    def _linked_premises(record)
      Context.nodes(record, 'LinkedPremises').flat_map do |linked|
        linked.elements.to_a.flat_map do |premise_type|
          premise_type.elements.to_a.filter_map do |link|
            id = link.attributes['IDref']
            { type: premise_type.name, id: id } if id
          end
        end
      end
    end

    def _result(status, sys_id, ids, premises, group_key, messages, configuration: nil, measure: nil, measure_arguments: {},
                blocking: nil, basis: nil, air_loop: nil, plant_ids: {})
      _check_result(status, measure, messages, blocking, basis, air_loop)
      Result.new(status:, configuration:, measure:, hvac_system_id: sys_id, record_ids: ids.compact.uniq,
                 premises:, group_key:, messages:, measure_arguments:, blocking:, basis:, air_loop:, plant_ids:)
    end

    # Catches matcher branches that would build nothing, or wave a record through silently.
    def _check_result(status, measure, messages, blocking, basis, air_loop = nil)
      raise ArgumentError, "Unknown status #{status.inspect}" unless STATUSES.include?(status)
      raise ArgumentError, "Unknown basis #{basis.inspect}" unless basis.nil? || BASES.include?(basis)
      raise ArgumentError, 'blocking must be nil or false' unless blocking.nil? || blocking == false

      unless air_loop.nil?
        raise ArgumentError, 'Only a match can carry an air loop' if status != :match

        ids = air_loop.is_a?(Hash) ? air_loop[:delivery_ids] : nil
        unless air_loop.is_a?(Hash) && AIR_LOOP_LAYOUTS.include?(air_loop[:layout]) &&
               ids.is_a?(Array) && !ids.empty? && ids.all?(String)
          raise ArgumentError, "An air loop needs a layout (#{AIR_LOOP_LAYOUTS.join(', ')}) and delivery_ids"
        end
      end

      if status == :match
        raise ArgumentError, 'A match must name a measure' if measure.nil?
        raise ArgumentError, 'A match cannot be non-blocking' if blocking == false
      elsif basis == :approximation
        raise ArgumentError, 'Only a match can be an approximation'
      end
      raise ArgumentError, 'A non-blocking result needs a basis' if blocking == false && basis.nil?
      raise ArgumentError, 'A result with a basis needs a message' if !basis.nil? && messages.empty?
    end
  end
end
