# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'BOSS/osw_arg_populator'
require 'BOSS/buildingsync_reader/buildingsync_reader'

RSpec.describe 'OSWArgPopulator.populate_set_electric_equipment_loads_by_epd_args' do
  def epd_step(density)
    reader = instance_double(BOSS::BuildingSyncReader, get_plug_load_density: density)
    osw = { steps: [] }
    OSWArgPopulator.populate_set_electric_equipment_loads_by_epd_args(osw, reader)
    osw[:steps].find { |step| step[:measure_dir_name] == 'set_electric_equipment_loads_by_epd' }[:arguments]
  end

  it 'passes the plug load density as epd, without dividing it by floor area' do
    expect(epd_step(0.63)).to eq(__SKIP__: false, epd: 0.63)
  end

  it 'skips the step when there is no plug load density' do
    expect(epd_step(nil)).to eq(__SKIP__: true)
  end

  it 'skips the step when the plug load density is 0' do
    expect(epd_step(0.0)).to eq(__SKIP__: true)
  end

  it 'warns when the density is above 10 W/ft2, and still uses it' do
    expect(BOSS.BOSS_logger).to receive(:warn).with(/plug load density 25\.0 W\/ft2 is above 10 W\/ft2/)
    expect(epd_step(25.0)).to eq(__SKIP__: false, epd: 25.0)
  end

  it 'warns and skips the step above 50 W/ft2, the most the measure accepts' do
    expect(BOSS.BOSS_logger).to receive(:warn).with(/plug load density 123\.0 W\/ft2 is above the measure's limit of 50 W\/ft2/)
    expect(epd_step(123.0)).to eq(__SKIP__: true)
  end

  it 'uses 50 W/ft2, with the warning' do
    expect(BOSS.BOSS_logger).to receive(:warn).with(/is above 10 W\/ft2/)
    expect(epd_step(50.0)).to eq(__SKIP__: false, epd: 50.0)
  end

  it 'does not warn at 10 W/ft2 or below' do
    expect(BOSS.BOSS_logger).not_to receive(:warn)
    epd_step(10.0)
  end

  it 'gives 1.0 W/ft2 for all_measures_applied_example.xml' do
    path = File.expand_path('../../files/v2.7.0/all_measures_applied_example.xml', __dir__)
    reader = BOSS::BuildingSyncReader.new(File.open(path) { |f| REXML::Document.new(f) }, nil, ASHRAE90_1)
    osw = { steps: [] }
    OSWArgPopulator.populate_set_electric_equipment_loads_by_epd_args(osw, reader)
    expect(osw[:steps].last[:arguments]).to eq(__SKIP__: false, epd: 1.0)
  end
end
