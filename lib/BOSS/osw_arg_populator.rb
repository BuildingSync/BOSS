# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'openstudio/extension'
require 'BOSS/boss_logger'

class OSWArgPopulator
  # Inserts a deep copy of step before the first before_measure step, or appends it.
  # Returns the inserted step.
  def self.append_step(osw, step, before_measure: nil)
    new_step = Marshal.load(Marshal.dump(step))
    new_step[:arguments] ||= {}
    steps = osw[:steps]
    index = before_measure && steps.index { |existing| existing[:measure_dir_name] == before_measure }
    steps.insert(index || steps.length, new_step)
    new_step
  end

  # Sets one argument on this step only. set_measure_argument updates every step with the
  # same measure_dir_name, so it is given a one-step workflow.
  def self.set_step_argument(step, name, value)
    OpenStudio::Extension.set_measure_argument({ steps: [step] }, step[:measure_dir_name], name, value)
    step
  end

  def self.step_argument_setter(osw, measure_dir_name)
    step = append_step(osw, { measure_dir_name:, arguments: {} })
    ->(key, value) { set_step_argument(step, key, value) }
  end

  def self.populate_set_run_period_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++++++++++++++++++++++++ populating measure set_run_period +++++++++++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "set_run_period")

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # -  timesteps_per_hour
    BOSS.BOSS_logger.info("|\t- setting arg 'timesteps_per_hour'...")
    BOSS.BOSS_logger.info("|\t  defaults to '4'")
    set_measure_argument.call("timesteps_per_hour", "4")
    # -  begin_date
    BOSS.BOSS_logger.info("|\t- setting arg 'begin_date'...")
    BOSS.BOSS_logger.info("|\t  defaults to '2019-01-01'")
    set_measure_argument.call("begin_date", "2019-01-01")
    # -  end_date
    BOSS.BOSS_logger.info("|\t- setting arg 'end_date'...")
    BOSS.BOSS_logger.info("|\t  defaults to '2019-12-31'")
    set_measure_argument.call("end_date", "2019-12-31")

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  def self.populate_change_building_location_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++++++++++++++++++ populating measure ChangeBuildingLocation +++++++++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "ChangeBuildingLocation")

    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # -  weather_file_name
    BOSS.BOSS_logger.info("|\t- setting arg 'weather_file_name'...")
    weather_file_name = bsync_reader.get_epw_file_path
    BOSS.BOSS_logger.info("|\t  set to #{weather_file_name}")
    set_measure_argument.call("weather_file_name", weather_file_name)
    # -  climate_zone
    BOSS.BOSS_logger.info("|\t- setting arg 'climate_zone'...")
    climate_zone = bsync_reader.get_climate_zone || "Lookup From Stat File"
    BOSS.BOSS_logger.info("|\t  set to #{climate_zone}")
    set_measure_argument.call("climate_zone", climate_zone)

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  def self.populate_create_bar_from_building_type_ratios_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("++++ populating measure create_bar_from_building_type_ratios ++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "create_bar_from_building_type_ratios")

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # -  bldg_type_a
    BOSS.BOSS_logger.info("|\t- setting arg 'bldg_type_a'...")
    building_type, bar_division_method = bsync_reader.get_building_type_and_bar_division_method
    BOSS.BOSS_logger.info("|\t  set to #{building_type}")
    set_measure_argument.call("bldg_type_a", building_type)
    # -  bldg_type_a_num_units
    # -  bldg_type_b
    # -  bldg_type_b_fract_bldg_area
    # -  bldg_type_b_num_units
    # -  bldg_type_c
    # -  bldg_type_c_fract_bldg_area
    # -  bldg_type_c_num_units
    # -  bldg_type_d
    # -  bldg_type_d_fract_bldg_area
    # -  bldg_type_d_num_units
    # -  total_bldg_floor_area
    BOSS.BOSS_logger.info("|\t- setting arg 'total_bldg_floor_area'...")
    total_bldg_floor_area = bsync_reader.get_total_floor_area(num_indent=2)
    BOSS.BOSS_logger.info("|\t  set to #{total_bldg_floor_area}")
    set_measure_argument.call("total_bldg_floor_area", total_bldg_floor_area)
    # -  floor_height -> FloorToFloorHeight, in total building section, else set to 0, smart default.
    BOSS.BOSS_logger.info("|\t- setting arg 'floor_height'...")
    floor_height = bsync_reader.get_floor_to_floor_height || 0
    BOSS.BOSS_logger.info("|\t  set to #{floor_height}")
    set_measure_argument.call("floor_height", floor_height)
    # -  num_stories_above_grade
    BOSS.BOSS_logger.info("|\t- setting arg 'num_stories_above_grade'...")
    num_stories_above_grade = bsync_reader.get_floor_above_grade || 1
    BOSS.BOSS_logger.info("|\t  set to #{num_stories_above_grade}")
    set_measure_argument.call("num_stories_above_grade", num_stories_above_grade)
    # -  num_stories_below_grade
    BOSS.BOSS_logger.info("|\t- setting arg 'num_stories_below_grade'...")
    num_stories_below_grade = bsync_reader.get_floor_below_grade || 0
    BOSS.BOSS_logger.info("|\t  set to #{num_stories_below_grade}")
    set_measure_argument.call("num_stories_below_grade", num_stories_below_grade)
    # -  building_rotation
    # -  template
    BOSS.BOSS_logger.info("|\t- setting arg 'template'...")
    template = bsync_reader.get_standard_template
    BOSS.BOSS_logger.info("|\t  set to #{template}")
    set_measure_argument.call("template", template)
    # -  ns_to_ew_ratio
    BOSS.BOSS_logger.info("|\t- setting arg 'ns_to_ew_ratio'...")
    ns_to_ew_ratio = bsync_reader.get_aspect_ratio || 0
    BOSS.BOSS_logger.info("|\t  set to #{ns_to_ew_ratio}")
    set_measure_argument.call("ns_to_ew_ratio", ns_to_ew_ratio)
    # -  wwr
    # -  party_wall_fraction
    # set_measure_argument.call("party_wall_fraction", building.party_wall_fraction.to_f)
    # -  story_multiplier_method
    BOSS.BOSS_logger.info("|\t- setting arg 'story_multiplier_method'...")
    BOSS.BOSS_logger.info("|\t  defaults to 'None'")
    set_measure_argument.call("story_multiplier_method", "None") # needed until os allows mutli basement
    # -  bar_division_method, as of right now, always use the default
    # set_measure_argument.call("bar_division_method", bar_division_method)

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  # add_hvac_reason, when given, follows add_hvac's value in the log (why it has that value).
  def self.populate_create_typical_building_from_model_args(osw, bsync_reader, add_hvac: true, add_hvac_reason: nil)
    BOSS.BOSS_logger.info("+++++ populating measure create_typical_building_from_model +++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "create_typical_building_from_model")

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # template
    BOSS.BOSS_logger.info("|\t- setting arg 'template'...")
    template = bsync_reader.get_standard_template
    BOSS.BOSS_logger.info("|\t  set to #{template}")
    set_measure_argument.call("template", template)
    # system_type
    # create_typical ignores system_type when add_hvac is false (the L200 topology path), so the
    # file's principal type is not read there.
    BOSS.BOSS_logger.info("|\t- setting arg 'system_type'...")
    if add_hvac
      system_type = bsync_reader.get_principal_HVAC_system_type || "Inferred"
      BOSS.BOSS_logger.info("|\t  set to #{system_type}")
    else
      system_type = 'Inferred'
      BOSS.BOSS_logger.info("|\t  add_hvac is false, so defaults to '#{system_type}'")
    end
    set_measure_argument.call("system_type", system_type)
    # hvac_delivery_type
    # htg_src
    # clg_src
    # swh_src
    # kitchen_makeup
    # exterior_lighting_zone
    # add_constructions
    # wall_construction_type
    # add_space_type_loads
    # add_elevators
    # add_internal_mass
    # add_exterior_lights
    # onsite_parking_fraction
    # add_exhaust
    # add_swh
    BOSS.BOSS_logger.info("|\t- setting arg 'add_swh'...")
    BOSS.BOSS_logger.info("|\t  defaults to 'true'")
    set_measure_argument.call("add_swh", true)
    # add_thermostat
    # add_hvac
    BOSS.BOSS_logger.info("|\t- setting arg 'add_hvac'...")
    BOSS.BOSS_logger.info("|\t  set to '#{add_hvac}'#{" (#{add_hvac_reason})" if add_hvac_reason}")
    set_measure_argument.call("add_hvac", add_hvac)
    # add_refrigeration
    # modify_wkdy_op_hrs
    # wkdy_op_hrs_start_time
    # wkdy_op_hrs_duration
    # modify_wknd_op_hrs
    # wknd_op_hrs_start_time
    # wknd_op_hrs_duration
    # unmet_hours_tolerance
    # remove_objects
    # use_upstream_args - set to false to prevent nested workflow creation
    BOSS.BOSS_logger.info("|\t- setting arg 'use_upstream_args'...")
    BOSS.BOSS_logger.info("|\t  defaults to 'false'")
    set_measure_argument.call("use_upstream_args", false)
    # enable_dst

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  # SetLightingLoadsByLPD fails above this lpd (W/ft2)
  LPD_MEASURE_LIMIT = 50

  def self.populate_set_lighting_loads_by_LPD_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("++++++++++++++++++++++ populating measure SetLightingLoadsByLPD ++++++++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "SetLightingLoadsByLPD")

    # skip if no total_installed_power or no usable floor area
    BOSS.BOSS_logger.info("|\t- gathering measure requirements...")
    BOSS.BOSS_logger.info("|\t|\t- getting total install power...")
    total_installed_power = bsync_reader.get_total_installed_power
    BOSS.BOSS_logger.info("|\t|\t  total install power: #{total_installed_power}")
    BOSS.BOSS_logger.info("|\t|\t- getting total floor area...")
    floor_area = bsync_reader.get_total_floor_area(num_indent=3)
    BOSS.BOSS_logger.info("|\t|\t  total floor area: #{floor_area}")
    if total_installed_power.nil? || total_installed_power == 0 || floor_area.nil? || floor_area <= 0
      BOSS.BOSS_logger.info("|\t  measure requirements unmet. Skippping.")
      BOSS.BOSS_logger.info("+++++++++++++++++++++++++++++++++++ skipped. ++++++++++++++++++++++++++++++++++++++++")
      BOSS.BOSS_logger.info("")
      set_measure_argument.call("__SKIP__", true)
      return
    end

    lpd = total_installed_power * 1000.0 / floor_area
    if lpd > LPD_MEASURE_LIMIT
      BOSS.BOSS_logger.warn("|\t  lighting power density #{lpd.round(2)} W/ft2 is above the measure's limit of " \
                            "#{LPD_MEASURE_LIMIT} W/ft2, so the template LPD is kept; InstalledPower is in kW, " \
                            "so check the file's values")
      BOSS.BOSS_logger.info("|\t  measure requirements unmet. Skippping.")
      BOSS.BOSS_logger.info("+++++++++++++++++++++++++++++++++++ skipped. ++++++++++++++++++++++++++++++++++++++++")
      BOSS.BOSS_logger.info("")
      set_measure_argument.call("__SKIP__", true)
      return
    end

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # space_type "entire building"
    # lpd
    BOSS.BOSS_logger.info("|\t- setting arg 'lpd'...")
    BOSS.BOSS_logger.info("|\t  set to #{lpd}")
    set_measure_argument.call("lpd", lpd)
    # add_instance_all_spaces
    # material_cost
    # demolition_cost
    # years_until_costs_start
    # demo_cost_initial_const
    # expected_life
    # om_cost
    # om_frequency
    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  # Plug load density (W/ft2) above which BOSS warns that WeightedAverageLoad may be in the wrong unit
  PLUG_LOAD_DENSITY_WARNING = 10
  # Highest epd (W/ft2) set_electric_equipment_loads_by_epd accepts; above it the measure fails the run
  EPD_MEASURE_LIMIT = 50

  def self.populate_set_electric_equipment_loads_by_epd_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++ populating measure set_electric_equipment_loads_by_epd ++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "set_electric_equipment_loads_by_epd")

    # skip if no plug load density
    BOSS.BOSS_logger.info("|\t- gathering measure requirements...")
    BOSS.BOSS_logger.info("|\t|\t- getting plug load density...")
    plug_load_density = bsync_reader.get_plug_load_density
    BOSS.BOSS_logger.info("|\t|\t  plug load density: #{plug_load_density} W/ft2")
    if !plug_load_density.nil? && plug_load_density > EPD_MEASURE_LIMIT
      BOSS.BOSS_logger.warn("|\t  plug load density #{plug_load_density.round(2)} W/ft2 is above the measure's limit of " \
                            "#{EPD_MEASURE_LIMIT} W/ft2, so the template EPD is kept; WeightedAverageLoad is in W/ft2, " \
                            "so check the file's values")
      plug_load_density = nil
    end
    if plug_load_density.nil? || plug_load_density <= 0
      BOSS.BOSS_logger.info("|\t  measure requirements unmet. Skippping.")
      BOSS.BOSS_logger.info("+++++++++++++++++++++++++++++++++++ skipped. ++++++++++++++++++++++++++++++++++++++++")
      BOSS.BOSS_logger.info("")
      set_measure_argument.call("__SKIP__", true)
      return
    end

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # space_type "entire building"
    # epd
    BOSS.BOSS_logger.info("|\t- setting arg 'epd'...")
    # WeightedAverageLoad is already W/ft2, the unit the measure's epd takes
    epd = plug_load_density
    BOSS.BOSS_logger.info("|\t  set to #{epd}")
    if epd > PLUG_LOAD_DENSITY_WARNING
      BOSS.BOSS_logger.warn("|\t  plug load density #{epd.round(2)} W/ft2 is above #{PLUG_LOAD_DENSITY_WARNING} W/ft2; " \
                            "WeightedAverageLoad is in W/ft2, so check the file's values")
    end
    set_measure_argument.call("epd", epd)
    # material_cost
    # demolition_cost
    # years_until_costs_start
    # demo_cost_initial_const
    # expected_life
    # om_cost
    # om_frequency
    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  def self.populate_replace_baseline_windows_args(osw, bsync_reader)
    BOSS.BOSS_logger.info(BOSS.banner('populating measure replace_baseline_windows'))
    set_measure_argument = step_argument_setter(osw, "replace_baseline_windows")

    # skip if no window_data
    BOSS.BOSS_logger.info("|\t- gathering measure requirements...")
    BOSS.BOSS_logger.info("|\t|\t- getting window data...")
    window_data = bsync_reader.get_window_data
    if window_data.nil?
      BOSS.BOSS_logger.info("|\t|\t  window data: none usable")
      BOSS.BOSS_logger.info("|\t  measure requirements unmet. Skippping.")
      BOSS.BOSS_logger.info('+++++++++++++++++++++++++++++++++++ skipped. ++++++++++++++++++++++++++++++++++++++++')
      BOSS.BOSS_logger.info('')
      set_measure_argument.call("__SKIP__", true)
      return
    end
    window_pane_type, u_value_ip, shgc, vlt = window_data

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    BOSS.BOSS_logger.info("|\t- setting arg 'window_pane_type'...")
    BOSS.BOSS_logger.info("|\t  set to #{window_pane_type}")
    set_measure_argument.call("window_pane_type", window_pane_type)
    BOSS.BOSS_logger.info("|\t- setting arg 'u_value_ip'...")
    BOSS.BOSS_logger.info("|\t  set to #{u_value_ip}")
    set_measure_argument.call("u_value_ip", u_value_ip)
    BOSS.BOSS_logger.info("|\t- setting arg 'shgc'...")
    BOSS.BOSS_logger.info("|\t  set to #{shgc}")
    set_measure_argument.call("shgc", shgc)
    BOSS.BOSS_logger.info("|\t- setting arg 'vlt'...")
    BOSS.BOSS_logger.info("|\t  set to #{vlt}")
    set_measure_argument.call("vlt", vlt)

    BOSS.BOSS_logger.info('++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++')
    BOSS.BOSS_logger.info('')
  end

  # Appends one step of a :topology baseline HVAC plan (BaselineHvacPlanner) and logs it like the
  # other populate blocks. The banner names the topology measure an apply_hvac_topology_to_zone_scope
  # step calls.
  def self.populate_planned_hvac_step(osw, step)
    topology_measure = step.dig(:arguments, :topology_measure)
    name = [step[:measure_dir_name], ("(#{topology_measure})" if topology_measure)].compact.join(' ')
    BOSS.BOSS_logger.info(BOSS.banner("populating measure #{name}"))
    append_step(osw, step)
    (step[:arguments] || {}).each do |key, value|
      BOSS.BOSS_logger.info("|\t- setting arg '#{key}'...")
      BOSS.BOSS_logger.info("|\t  set to #{value}")
    end
    BOSS.BOSS_logger.info('++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++')
    BOSS.BOSS_logger.info('')
  end

  def self.populate_set_infiltration_by_ach_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++++++++++++++++++ populating measure set_infiltration_by_ach +++++++++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "set_infiltration_by_ach")

    BOSS.BOSS_logger.info("|\t- gathering measure requirements...")
    BOSS.BOSS_logger.info("|\t|\t- getting air infiltration value...")
    input_type, ach_value = bsync_reader.get_air_infiltration_value

    # skip if no input_type
    if input_type.nil?
      BOSS.BOSS_logger.info("|\t|\t- skipping measure...")
      set_measure_argument.call("__SKIP__", true)
      return
    end

    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # -  input_type
    BOSS.BOSS_logger.info("|\t- setting arg 'input_type'...")
    BOSS.BOSS_logger.info("|\t  set to #{input_type}")
    set_measure_argument.call("input_type", input_type)
    # -  ach_value
    BOSS.BOSS_logger.info("|\t- setting arg 'ach_value'...")
    BOSS.BOSS_logger.info("|\t  set to #{ach_value}")
    set_measure_argument.call("ach_value", ach_value)
    # n_factor is left at the measure's default, 20, as BuildingSync has no field for it

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  def self.populate_modify_envelope_insulation(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++++++++++++++++++++++++ populating measure modify_envelope_insulation +++++++++++++++++++++++")
    osw[:steps].append({"measure_dir_name": "modify_envelope_insulation", "arguments": {}})
    set_measure_argument = lambda {| key, value | OpenStudio::Extension.set_measure_argument(osw, "modify_envelope_insulation", key, value) }

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)

    BOSS.BOSS_logger.info("|\t- gathering measure requirements...")
    BOSS.BOSS_logger.info("|\t|\t- calculating wall r value and u factor...")
    wall_target_rvalue, wall_target_uvalue = bsync_reader.get_wall_target_r_value_and_u_factor
    BOSS.BOSS_logger.info("|\t|\t- calculating roof r value and u factor...")
    roof_target_rvalue, roof_target_uvalue = bsync_reader.get_roof_target_r_value_and_u_factor

    # The measure leaves walls or roof unchanged when it gets no value for them, so skip only when both are missing
    no_wall_value = wall_target_rvalue.nil? && wall_target_uvalue.nil?
    no_roof_value = roof_target_rvalue.nil? && roof_target_uvalue.nil?
    if no_wall_value && no_roof_value
      BOSS.BOSS_logger.info("|\t  measure requirements unmet. Skippping.")
      BOSS.BOSS_logger.info('+++++++++++++++++++++++++++++++++++ skipped. ++++++++++++++++++++++++++++++++++++++++')
      BOSS.BOSS_logger.info('')
      set_measure_argument.call("__SKIP__", true)
      return
    end

    # -  wall_target_rvalue
    if wall_target_rvalue
      BOSS.BOSS_logger.info("|\t- setting arg 'wall_target_rvalue'...")
      BOSS.BOSS_logger.info("|\t  set to #{wall_target_rvalue}")
      set_measure_argument.call("wall_target_rvalue", wall_target_rvalue)
    # -  wall_target_rvalue
    else
      BOSS.BOSS_logger.info("|\t- skipping arg 'wall_target_rvalue' as it is blank")
      if wall_target_uvalue
        BOSS.BOSS_logger.info("|\t- setting arg 'wall_target_uvalue'...")
        BOSS.BOSS_logger.info("|\t  set to #{wall_target_uvalue}")
        set_measure_argument.call("wall_target_uvalue", wall_target_uvalue)
      else
        BOSS.BOSS_logger.info("|\t- skipping arg 'wall_target_uvalue' as it is blank")
      end
    end

    # -  roof_target_rvalue
    if roof_target_rvalue
        BOSS.BOSS_logger.info("|\t- setting arg 'roof_target_rvalue'...")
        BOSS.BOSS_logger.info("|\t  set to #{roof_target_rvalue}")
        set_measure_argument.call("roof_target_rvalue", roof_target_rvalue)
    # -  roof_target_uvalue
    else
      BOSS.BOSS_logger.info("|\t- skipping arg 'roof_target_rvalue' as it is blank")
      if roof_target_uvalue
        BOSS.BOSS_logger.info("|\t- setting arg 'roof_target_uvalue'...")
        BOSS.BOSS_logger.info("|\t  set to #{roof_target_uvalue}")
        set_measure_argument.call("roof_target_uvalue", roof_target_uvalue)
      else
        BOSS.BOSS_logger.info("|\t- skipping arg 'roof_target_uvalue' as it is blank")
      end
    end

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end

  def self.populate_openstudio_results_args(osw, bsync_reader)
    BOSS.BOSS_logger.info("+++++++++++++++++++++++++ populating measure openstudio_results +++++++++++++++++++++")
    set_measure_argument = step_argument_setter(osw, "openstudio_results")

    # Add args
    # -  __SKIP__
    set_measure_argument.call("__SKIP__", false)
    # -  reg_monthly_details - enable monthly fuel breakdown for results processing
    BOSS.BOSS_logger.info("|\t- setting arg 'reg_monthly_details'...")
    BOSS.BOSS_logger.info("|\t  defaults to 'true'")
    set_measure_argument.call("reg_monthly_details", true)

    BOSS.BOSS_logger.info("++++++++++++++++++++++++++++++++++ populated. +++++++++++++++++++++++++++++++++++++++")
    BOSS.BOSS_logger.info("")
  end
end
