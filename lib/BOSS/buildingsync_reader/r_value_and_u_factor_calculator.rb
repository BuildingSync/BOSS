module RValueAndUFactorCalculator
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
      data_by_id[id][:u_factor] = system.elements[u_factor_path]&.first&.to_s&.to_f
    end

    BOSS.BOSS_logger.info("|\t|\t|\t|\t - #{system_name} information aggregation: #{data_by_id}")
    return data_by_id
  end

  def get_sum_weighted_by_area(data_by_id, field_to_sum, system_name)
    # check all pairs complete
    missing_data = data_by_id.filter {|key, value| value[field_to_sum.to_sym].nil?}
    # require 'pry'; binding.pry;
    if !missing_data.empty?
      BOSS.BOSS_logger.info("|\t|\t|\t|\t  Cannot calculate weighted #{field_to_sum} as these #{system_name} do not have an #{field_to_sum}: #{missing_data.keys}")

      return nil
    # calculate weighted average
    else
      total_area = (data_by_id.map {|k, v| v[:area]}).sum
      if total_area <= 0
        BOSS.BOSS_logger.warn("|\t|\t|\t|\t  Cannot calculate weighted #{field_to_sum} as no #{system_name} has an area above 0")
        return nil
      end

      if field_to_sum == "r_value"
        # heat loss follows area / R, so average 1/R rather than R
        heat_loss = (data_by_id.filter{|k, v| v[:area] > 0}.map{|k, v| v[:area] / v[:r_value]}).sum
        sum = total_area / heat_loss
      else
        sum = (data_by_id.map{|k, v|  v[field_to_sum.to_sym] * (v[:area] / total_area)}).sum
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

    # calculate r value
    r_value = get_sum_weighted_by_area(data_by_id, "r_value", system_name)

    # calculate u factor
    u_factor = get_sum_weighted_by_area(data_by_id, "u_factor", system_name)

    return (r_value.nil?? nil:  r_value * 0.176110), (u_factor.nil?? nil:  u_factor * 5.678263)
  end
end
