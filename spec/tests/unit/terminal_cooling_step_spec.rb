# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'openstudio'
require 'openstudio-standards'
require 'BOSS/hvac_configuration_matcher'

# Pin-adoption regressions: the planner can accept these configurations without the former
# baseboard approximation only if the installed measure puts ventilation before zone heating.
RSpec.describe 'Terminal cooling step priorities and boiler fuel' do
  measure_path = File.expand_path('../../../vendor/external_measures/buildingsync-measures-gem/lib/measures/' \
                                  'hvac_heating_with_terminal_cooling/measure.rb', __dir__)

  before(:all) do
    skip 'external measures are not installed (rake measures:install_external)' unless File.exist?(measure_path)
    load measure_path
  end

  def run_step(model, source)
    measure = HvacHeatingWithTerminalCooling.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    arguments = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    { 'heating_source' => source,
      'boiler_fuel' => BOSS::HvacConfigurationMatcher::BOILER_FUELS.fetch('Fuel oil no 1') }.each do |name, value|
      argument = arguments[name].clone
      expect(argument.setValue(value)).to be true
      arguments[name] = argument
    end
    expect(measure.run(model, runner, arguments)).to be(true), runner.result.errors.map(&:logMessage).join("\n")
    expect(runner.result.value.valueName).to eq 'Success'
  end

  %w[central_gas_furnace electric_baseboard hot_water_baseboard hot_water_ptac_coil].each do |source|
    it "puts the outdoor-air equipment first for #{source}, using FuelOilNo1 for hydronic heat" do
      model = OpenStudio::Model::Model.new
      zone = OpenStudio::Model::ThermalZone.new(model)
      zone.setName('Zone 1')
      run_step(model, source)

      ptac = model.getZoneHVACPackagedTerminalAirConditioners.first
      other = zone.equipment.find { |equipment| equipment.handle != ptac.handle }
      expected = source == 'central_gas_furnace' ? [other, ptac] : [ptac, other].compact
      expect(zone.equipmentInHeatingOrder.map(&:handle)).to eq expected.map(&:handle)
      expect(zone.equipmentInCoolingOrder.map(&:handle)).to eq expected.map(&:handle)
      if source.start_with?('hot_water')
        expect(model.getBoilerHotWaters.map(&:fuelType)).to eq ['FuelOilNo1']
      end
    end
  end

  %w[electric_baseboard hot_water_baseboard hot_water_ptac_coil].each do |source|
    it "preserves DOAS priority and ventilates only the uncovered zone with #{source}" do
      model = OpenStudio::Model::Model.new
      covered, uncovered = ['DOAS zone', 'Uncovered zone'].map do |name|
        OpenStudio::Model::ThermalZone.new(model).tap { |zone| zone.setName(name) }
      end
      doas = OpenStudio::Model::AirLoopHVAC.new(model)
      doas.sizingSystem.setTypeofLoadtoSizeOn('VentilationRequirement')
      terminal = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule)
      expect(doas.addBranchForZone(covered, terminal.to_StraightComponent)).to be true

      run_step(model, source)

      expect(covered.equipmentInHeatingOrder.first.handle).to eq terminal.handle
      expect(covered.equipmentInCoolingOrder.first.handle).to eq terminal.handle
      model.getZoneHVACPackagedTerminalAirConditioners.each do |ptac|
        zone = ptac.thermalZone.get
        if zone.handle == covered.handle
          expect(ptac.outdoorAirFlowRateDuringHeatingOperation.get).to eq 0.0
        else
          expect(zone.handle).to eq uncovered.handle
          expect(ptac.isOutdoorAirFlowRateDuringHeatingOperationAutosized).to be true
          expect(zone.equipmentInHeatingOrder.first.handle).to eq ptac.handle
          expect(zone.equipmentInCoolingOrder.first.handle).to eq ptac.handle
        end
      end
    end
  end
end