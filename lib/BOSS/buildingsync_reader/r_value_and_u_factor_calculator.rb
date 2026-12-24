module RValueAndUFactorCalculator
  # Smallest share of the wall (or roof) area that must have a value for the average to be used
  MINIMUM_ENVELOPE_COVERAGE = 0.5

  def zip_envelope_data(section_ids, systems, area_path, r_value_path, u_factor_path, system_name)
    # pair systems and sections, agg data
    data_by_id = Hash.new { |h, k| h[k] = {area: 0, r_value: nil, u_factor: nil} }
    section_ids.each do |section_id|
      id = section_id.attributes["IDref"]
      area = section_id.elements[area_path]&.first&.to_s&.to_f
      BOSS.BOSS_logger.info("|\t|\t|\t|\t|\t  - type: #{id}, area: #{area}")
      data_by_id[id][:area] += section_id.elements[area_path]&.first&.to_s&.to_f
    end
    systems.each do |system|
      id = system.attributes["ID"]
      data_by_id[id][:r_value] = system.elements[r_value_path]&.first&.to_s&.to_f
      # an R-value of 0 can't be averaged as 1/R, so treat it as missing
      data_by_id[id][:r_value] = nil if data_by_id[id][:r_value] == 0
      data_by_id[id][:u_factor] = system.elements[u_factor_path]&.first&.to_s&.to_f
    end

    BOSS.BOSS_logger.info("|\t|\t|\t|\t - #{system_name} information aggregation: #{data_by_id}")
    return data_by_id
  end

  def get_sum_weighted_by_area(data_by_id, field_to_sum, system_name)
    # check which have a value
    total_area = (data_by_id.map {|k, v| v[:area]}).sum
    missing_data = data_by_id.filter {|key, value| value[field_to_sum.to_sym].nil?}
    data_by_id = data_by_id.reject {|key, value| missing_data.key?(key)}
    known_area = (data_by_id.map {|k, v| v[:area]}).sum
    # require 'pry'; binding.pry;
    if data_by_id.empty?
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  Cannot calculate weighted #{field_to_sum} as these #{system_name} do not have an #{field_to_sum}: #{missing_data.keys}")

      return nil
    # calculate weighted average
    else
      if total_area <= 0
        BOSS.BOSS_logger.warn("|\t|\t|\t|\t  Cannot calculate weighted #{field_to_sum} as no #{system_name} has an area above 0")
        return nil
      end

      # leave out types that these sections don't use
      missing_data = missing_data.filter {|key, value| value[:area] > 0}
      if known_area < total_area * MINIMUM_ENVELOPE_COVERAGE
        BOSS.BOSS_logger.warn("|\t|\t|\t|\t  Cannot calculate weighted #{field_to_sum} as more than half of the #{system_name} area has no #{field_to_sum} above 0: #{missing_data.keys}")
        return nil
      elsif !missing_data.empty?
        BOSS.BOSS_logger.warn("|\t|\t|\t|\t  These #{system_name} do not have an #{field_to_sum} above 0, so the average of the others is used for them: #{missing_data.keys}")
      end

      if field_to_sum == "r_value"
        # heat loss follows area / R, so average 1/R rather than R
        heat_loss = (data_by_id.map{|k, v| v[:area] / v[:r_value]}).sum
        sum = known_area / heat_loss
      else
        sum = (data_by_id.map{|k, v|  v[field_to_sum.to_sym] * (v[:area] / known_area)}).sum
      end
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  weighted average of #{field_to_sum} calculated to be #{sum}")

      return sum
    end
  end

  def _get_target_r_value_and_u_factor_for_sections(sections, systems, system_name, section_id_path, section_id_name, area_path, r_value_path, u_factor_path)
    # get section_id
    section_ids = sections.map {|s| s.elements.each("#{section_id_path}") {|s_id| s_id}}.flatten!()
    # require 'pry'; binding.pry
    if section_ids.nil? || section_ids.empty?
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  no #{section_id_name} found in given sections.")
      return nil, nil
    end
    BOSS.BOSS_logger.info("|\t|\t|\t|\t - #{section_ids.length} #{section_id_name}s found in these sections:")

    # check all sections have area
    section_ids_missing_area = section_ids.filter {|section_id| section_id.elements["#{area_path}/"].nil?}
    if !section_ids_missing_area.empty?
      BOSS.BOSS_logger.warn("|\t|\t|\t|\t  Some #{section_id_name} are missing area and will be skipped")
      section_ids = section_ids.filter {|section_id| !section_id.elements["#{area_path}/"].nil?}
    end

    # pair systems and sections, agg data
    data_by_id = zip_envelope_data(section_ids, systems, area_path, r_value_path, u_factor_path, system_name)

    # R-values leave out air films and U-factors include them, so use the one given for more of the area, not a mix
    r_value_area = (data_by_id.map {|k, v| v[:r_value].nil? ? 0 : v[:area]}).sum
    u_factor_area = (data_by_id.map {|k, v| v[:u_factor].nil? ? 0 : v[:area]}).sum

    # calculate r value
    r_value = get_sum_weighted_by_area(data_by_id, "r_value", system_name) if r_value_area >= u_factor_area

    # calculate u factor
    u_factor = get_sum_weighted_by_area(data_by_id, "u_factor", system_name) if r_value.nil?

    return (r_value.nil?? nil:  r_value * 0.176110), (u_factor.nil?? nil:  u_factor * 5.678263)
  end
end
