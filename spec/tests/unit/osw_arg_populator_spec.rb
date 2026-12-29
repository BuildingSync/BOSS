# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'json'
require 'BOSS/osw_arg_populator'
require 'BOSS/buildingsync_reader/buildingsync_reader'

RSpec.describe OSWArgPopulator do
  def round_trip(osw)
    JSON.parse(JSON.pretty_generate(osw), symbolize_names: true)
  end

  def results_step
    { measure_dir_name: 'openstudio_results', arguments: { __SKIP__: false } }
  end

  describe '.set_step_argument' do
    it 'serializes boolean, numeric, and string arguments without coercion' do
      osw = { steps: [] }
      step = described_class.append_step(osw, { measure_dir_name: 'm', arguments: {} })
      {
        'on' => true, 'off' => false, 'zero' => 0, 'count' => 4, 'ratio' => 0.6,
        'text' => 'Inferred', 'empty' => '', 'numeric_text' => '4', 'boolean_text' => 'false'
      }.each { |name, value| described_class.set_step_argument(step, name, value) }

      arguments = round_trip(osw)[:steps].first[:arguments]
      expect(arguments).to eq(
        on: true, off: false, zero: 0, count: 4, ratio: 0.6,
        text: 'Inferred', empty: '', numeric_text: '4', boolean_text: 'false'
      )
      expect(arguments[:count]).to be_an Integer
      expect(arguments[:ratio]).to be_a Float
    end

    it 'updates only the given step when other steps share its measure_dir_name' do
      osw = { steps: [] }
      baseline = described_class.append_step(osw, { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { lpd: 1.0 } })
      first = described_class.append_step(osw, { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { lpd: 0.6 } })
      described_class.append_step(osw, { measure_dir_name: 'SetLightingLoadsByLPD', arguments: { lpd: 0.5 } })

      described_class.set_step_argument(first, 'lpd', 0.4)
      described_class.set_step_argument(baseline, '__SKIP__', false)

      expect(osw[:steps].map { |step| step[:arguments] }).to eq [
        { lpd: 1.0, __SKIP__: false }, { lpd: 0.4 }, { lpd: 0.5 }
      ]
      expect(osw[:steps].map { |step| step.key?(:name) }).to all(be false)
    end
  end

  describe '.populate_set_lighting_loads_by_LPD_args' do
    def lighting_arguments(installed_power_kw)
      reader = instance_double(BOSS::BuildingSyncReader, get_total_installed_power: installed_power_kw,
                                                         get_total_floor_area: 1000.0)
      osw = { steps: [] }
      described_class.populate_set_lighting_loads_by_LPD_args(osw, reader)
      osw[:steps].first[:arguments]
    end

    it 'converts kW to W/ft2, up to the 50 W/ft2 the measure accepts' do
      expect(lighting_arguments(1.0)).to eq(__SKIP__: false, lpd: 1.0)
      expect(lighting_arguments(50.0)).to eq(__SKIP__: false, lpd: 50.0)
    end

    it 'warns and skips the step above 50 W/ft2, as when InstalledPower is in W' do
      expect(BOSS.BOSS_logger).to receive(:warn).with(/lighting power density 1000\.0 W\/ft2 is above the measure's limit of 50 W\/ft2/)
      expect(lighting_arguments(1000.0)).to eq(__SKIP__: true)
    end
  end

  describe '.populate_create_typical_building_from_model_args' do
    def create_typical_arguments(add_hvac:, principal_type: 'PTHP')
      reader = instance_double(BOSS::BuildingSyncReader, get_standard_template: '90.1-2013',
                                                         get_principal_HVAC_system_type: principal_type)
      osw = { steps: [] }
      described_class.populate_create_typical_building_from_model_args(osw, reader, add_hvac:)
      [osw[:steps].first[:arguments], reader]
    end

    it 'sets system_type from the principal HVAC system type when it adds HVAC' do
      arguments, = create_typical_arguments(add_hvac: true)
      expect(arguments).to include(system_type: 'PTHP', add_hvac: true)
    end

    it "sets system_type 'Inferred' when no principal type maps to a choice" do
      arguments, = create_typical_arguments(add_hvac: true, principal_type: nil)
      expect(arguments).to include(system_type: 'Inferred', add_hvac: true)
    end

    it "sets system_type 'Inferred' without reading the principal type when it does not add HVAC" do
      arguments, reader = create_typical_arguments(add_hvac: false)
      expect(arguments).to include(system_type: 'Inferred', add_hvac: false)
      expect(reader).not_to have_received(:get_principal_HVAC_system_type)
    end
  end

  describe '.populate_modify_envelope_insulation' do
    # the step's arguments when the reader finds these [R-value, U-factor] pairs
    def envelope_arguments(wall, roof)
      reader = instance_double(BOSS::BuildingSyncReader, get_wall_target_r_value_and_u_factor: wall,
                                                         get_roof_target_r_value_and_u_factor: roof)
      osw = { steps: [] }
      described_class.populate_modify_envelope_insulation(osw, reader)
      osw[:steps].first[:arguments]
    end

    it 'sets U-factors for both walls and roof' do
      arguments = envelope_arguments([nil, 0.5], [nil, 0.2])

      expect(arguments).to eq(__SKIP__: false, wall_target_uvalue: 0.5, roof_target_uvalue: 0.2)
    end

    it 'sets a wall R-value and a roof U-factor' do
      arguments = envelope_arguments([2.3, nil], [nil, 0.2])

      expect(arguments).to eq(__SKIP__: false, wall_target_rvalue: 2.3, roof_target_uvalue: 0.2)
    end

    it 'sets R-values for both walls and roof' do
      arguments = envelope_arguments([2.3, nil], [5.3, nil])

      expect(arguments).to eq(__SKIP__: false, wall_target_rvalue: 2.3, roof_target_rvalue: 5.3)
    end

    it 'sets only the walls when there is no roof value' do
      arguments = envelope_arguments([2.3, nil], [nil, nil])

      expect(arguments).to eq(__SKIP__: false, wall_target_rvalue: 2.3)
    end

    it 'sets only the roof when there is no wall value' do
      arguments = envelope_arguments([nil, nil], [nil, 0.2])

      expect(arguments).to eq(__SKIP__: false, roof_target_uvalue: 0.2)
    end

    it 'skips the step when there is no wall or roof value' do
      arguments = envelope_arguments([nil, nil], [nil, nil])

      expect(arguments).to eq(__SKIP__: true)
    end
  end

  describe '.append_step' do
    it 'appends at the end by default and keeps prepopulated argument types' do
      osw = { steps: [results_step] }
      described_class.append_step(osw, { measure_dir_name: 'm', arguments: { flag: true, n: 2, x: 1.5, s: '0.50' } })

      steps = round_trip(osw)[:steps]
      expect(steps.map { |step| step[:measure_dir_name] }).to eq ['openstudio_results', 'm']
      expect(steps.last[:arguments]).to eq(flag: true, n: 2, x: 1.5, s: '0.50')
    end

    it 'inserts before the named measure in call order, or appends when it is absent' do
      osw = { steps: [{ measure_dir_name: 'a', arguments: {} }, results_step] }
      described_class.append_step(osw, { measure_dir_name: 'b', arguments: {} }, before_measure: 'openstudio_results')
      described_class.append_step(osw, { measure_dir_name: 'c', arguments: {} }, before_measure: 'openstudio_results')
      described_class.append_step(osw, { measure_dir_name: 'd', arguments: {} }, before_measure: 'missing')

      expect(osw[:steps].map { |step| step[:measure_dir_name] }).to eq ['a', 'b', 'c', 'openstudio_results', 'd']
    end

    it 'adds an arguments hash when the step has none' do
      osw = { steps: [] }
      expect(described_class.append_step(osw, { measure_dir_name: 'm' })).to eq(measure_dir_name: 'm', arguments: {})
    end

    it 'stores independent copies of the source step' do
      source = { measure_dir_name: 'm', arguments: { s: 'value' } }
      osw = { steps: [] }
      first = described_class.append_step(osw, source)
      second = described_class.append_step(osw, source)

      first[:arguments][:s] << '-changed'
      described_class.set_step_argument(second, 'n', 1)

      expect(source).to eq(measure_dir_name: 'm', arguments: { s: 'value' })
      expect(osw[:steps]).to eq [
        { measure_dir_name: 'm', arguments: { s: 'value-changed' } },
        { measure_dir_name: 'm', arguments: { s: 'value', n: 1 } }
      ]
    end
  end
end
