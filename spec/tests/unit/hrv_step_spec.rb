# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'openstudio'
require 'openstudio-standards'
require 'BOSS/baseline_hvac_planner'

# Exercise the planned HRV/ERV modifiers on existing tables, not just new bare exchangers.
# The ERV preset must replace the climate-selected HRV in dry zones and remain stable on reapplication.
RSpec.describe 'Recovery steps on standards-built heat exchangers' do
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

  def run_step(model, step = BOSS::BaselineHvacPlanner::HRV_STEP)
    measure = ModifyExistingHeatRecovery.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    arguments = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    step[:arguments].each do |name, value|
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
            expect([hx.latentEffectivenessat100HeatingAirFlow, hx.latentEffectivenessat100CoolingAirFlow,
              hx.latentEffectivenessat75HeatingAirFlow, hx.latentEffectivenessat75CoolingAirFlow]).to all(be_within(1e-9).of(0.0))
      expect([hx.sensibleEffectivenessat100HeatingAirFlow, hx.sensibleEffectivenessat100CoolingAirFlow]).to eq(sensible)
      expect([hx.sensibleEffectivenessat75HeatingAirFlow, hx.sensibleEffectivenessat75CoolingAirFlow]).to all(be <= 1.0)
    end
  end

  {
    'a 90.1-2019 code ERV' => ['90.1-2019', 'ASHRAE 169-2013-5A', nil],
    'a ComStock ERV in a humid zone' => ['ComStock 90.1-2019', 'ASHRAE 169-2013-2A', comstock_erv],
    'a ComStock HRV in a dry zone' => ['ComStock 90.1-2019', 'ASHRAE 169-2013-3C', nil]
  }.each do |label, (standard, climate_zone, setup)|
    it "sets all eight ComStock ERV effectiveness values on #{label}, also on reapplication" do
      model = model_with.call(standard, climate_zone)
      hx = model.getHeatExchangerAirToAirSensibleAndLatents.first
      setup&.call(hx)
      expect(hx.sensibleEffectivenessofHeatingAirFlowCurve.is_initialized).to be true

      2.times do
        result = run_step(model, BOSS::BaselineHvacPlanner::ERV_STEP)
        expect(result.value.valueName).to eq('Success'), result.errors.map(&:logMessage).join("\n")
        expect(result.errors).to be_empty
        {
          sensibleEffectivenessat100HeatingAirFlow: 0.675, sensibleEffectivenessat75HeatingAirFlow: 0.702,
          latentEffectivenessat100HeatingAirFlow: 0.549, latentEffectivenessat75HeatingAirFlow: 0.612,
          sensibleEffectivenessat100CoolingAirFlow: 0.675, sensibleEffectivenessat75CoolingAirFlow: 0.702,
          latentEffectivenessat100CoolingAirFlow: 0.495, latentEffectivenessat75CoolingAirFlow: 0.540
        }.each do |field, expected|
          expect(hx.public_send(field)).to be_within(1e-9).of(expected), field.to_s
        end
      end
    end
  end
end
