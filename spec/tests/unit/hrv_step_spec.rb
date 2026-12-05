# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'openstudio'
require 'openstudio-standards'
require 'BOSS/baseline_hvac_planner'

# The baseline fixture runs in 3C, where ComStock already builds an HRV, so it can't tell HRV_STEP
# from a no-op. This runs the step's measure on the exchangers it meets in humid zones.
RSpec.describe 'HRV_STEP on standards-built heat exchangers' do
  measure_path = File.expand_path('../../../vendor/external_measures/buildingsync-measures-gem/lib/measures/' \
                                  'modify_existing_heat_recovery/measure.rb', __dir__)

  before(:all) do
    skip 'external measures are not installed (rake measures:install_external)' unless File.exist?(measure_path)
    load measure_path
  end

  model_with = lambda do |standard, climate_zone|
    model = OpenStudio::Model::Model.new
    loop = OpenStudio::Model::AirLoopHVAC.new(model)
    OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, OpenStudio::Model::ControllerOutdoorAir.new(model))
                                                  .addToNode(loop.supplyOutletNode)
    Standard.build(standard).air_loop_hvac_apply_energy_recovery_ventilator(loop, climate_zone)
    model
  end

  # ComStock's ERV values for humid climate zones, in ComStock's setter order.
  comstock_erv = lambda do |hx|
    hx.setSensibleEffectivenessat100HeatingAirFlow(0.75 * 0.90)
    hx.setSensibleEffectivenessat75HeatingAirFlow(0.78 * 0.90)
    hx.setLatentEffectivenessat100HeatingAirFlow(0.61 * 0.90)
    hx.setLatentEffectivenessat75HeatingAirFlow(0.68 * 0.90)
    hx.setSensibleEffectivenessat100CoolingAirFlow(0.75 * 0.90)
    hx.setSensibleEffectivenessat75CoolingAirFlow(0.78 * 0.90)
    hx.setLatentEffectivenessat100CoolingAirFlow(0.55 * 0.90)
    hx.setLatentEffectivenessat75CoolingAirFlow(0.60 * 0.90)
  end

  def run_step(model)
    measure = ModifyExistingHeatRecovery.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    arguments = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    BOSS::BaselineHvacPlanner::HRV_STEP[:arguments].each do |name, value|
      argument = arguments[name.to_s].clone
      expect(argument.setValue(value)).to be(true), name.to_s
      arguments[name.to_s] = argument
    end
    measure.run(model, runner, arguments)
    runner.result
  end

  {
    'a 90.1-2019 code ERV' => ['90.1-2019', 'ASHRAE 169-2013-5A', nil],
    'a ComStock ERV in a humid zone' => ['ComStock 90.1-2019', 'ASHRAE 169-2013-2A', comstock_erv]
  }.each do |label, (standard, climate_zone, setup)|
    it "zeroes latent effectiveness and keeps sensible effectiveness on #{label}" do
      model = model_with.call(standard, climate_zone)
      hx = model.getHeatExchangerAirToAirSensibleAndLatents.first
      setup&.call(hx)
      expect(hx.latentEffectivenessat100HeatingAirFlow).to be > 0
      sensible = [hx.sensibleEffectivenessat100HeatingAirFlow, hx.sensibleEffectivenessat100CoolingAirFlow]

      result = run_step(model)

      expect(result.value.valueName).to eq('Success'), result.errors.map(&:logMessage).join("\n")
      expect([hx.latentEffectivenessat100HeatingAirFlow, hx.latentEffectivenessat100CoolingAirFlow]).to all(be_within(1e-9).of(0.0))
      expect([hx.sensibleEffectivenessat100HeatingAirFlow, hx.sensibleEffectivenessat100CoolingAirFlow]).to eq(sensible)
      expect([hx.sensibleEffectivenessat75HeatingAirFlow, hx.sensibleEffectivenessat75CoolingAirFlow]).to all(be <= 1.0)
    end
  end
end
