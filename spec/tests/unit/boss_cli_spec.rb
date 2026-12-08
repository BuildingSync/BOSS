# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'tmpdir'
require 'stringio'
require 'json'
require 'fileutils'
require 'BOSS/constants'
require 'boss_cli'

# Drives BOSS::CLI.start with BOSS::Boss stubbed: option parsing, exit status and console lines.
RSpec.describe BOSS::CLI do
  let(:xml) { File.expand_path('../../files/v2.7.0/building_151.xml', __dir__) }
  let(:topology_hvac) do
    { status: 'topology',
      steps: [{ measure_dir_name: 'apply_hvac_topology_to_zone_scope', topology_measure: 'hvac_ptac', topology_arguments_json: '{}' },
              { measure_dir_name: 'apply_hvac_topology_to_zone_scope', topology_measure: 'hvac_doas' },
              { measure_dir_name: 'apply_standard_hvac_sizing_and_efficiency' }],
      messages: [], notes: [{ level: 'warn', basis: 'policy', applied: true, text: 'a' }, { level: 'info', basis: 'doc', applied: true, text: 'b' }] }
  end
  let(:fallback_hvac) { { status: 'fallback', steps: [], messages: ['one', 'two', 'three'], notes: [] } }

  before do
    allow(BOSS::Boss).to receive(:runnable_baseline_osw) { |dir| File.join(dir, 'baseline', 'in.osw') }
  end

  # Runs the CLI and returns [exit status (nil when it returns), stdout, stderr].
  def run_cli(*args)
    stdout = $stdout
    stderr = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    status = begin
      described_class.start(args)
      nil
    rescue SystemExit => e
      e.status
    end
    [status, $stdout.string, $stderr.string]
  ensure
    $stdout = stdout
    $stderr = stderr
  end

  # Stubs Boss.write_baseline_osw to yield a report with the given hvac entry, as the real one does.
  def stub_write(hvac)
    allow(BOSS::Boss).to receive(:write_baseline_osw) do |_file, output_dir, *_args, **_kwargs, &block|
      block&.call({ report_version: 1, outcome: 'written', hvac: })
      File.join(output_dir, 'baseline', 'in.osw')
    end
  end

  describe 'usage errors' do
    before { expect(BOSS::Boss).not_to receive(:write_baseline_osw) }

    [
      [['write_baseline_osw', 'x.xml'], "No value provided for required options '--output-path'"],
      [['write_baseline_osw', 'x.xml', '-o'], "No value provided for option '--output-path'"],
      [['write_baseline_osw', '-o', 'out'], 'ERROR: "boss write_baseline_osw" was called with no arguments'],
      [['write_baseline_osw', 'a.xml', 'b.xml', '-o', 'out'], 'was called with arguments ["a.xml", "b.xml"]'],
      [['run_osw'], "No value provided for required options '--output-path'"],
      [['run_osw', 'x.xml', '-o', 'out'], 'run_osw" was called with arguments ["x.xml"]'],
      [['frobnicate'], 'Could not find command "frobnicate"'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require_l200'], 'Unknown switches "--require_l200"'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--strict'], 'Unknown switches "--strict"'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require-detailed'], "No value provided for option '--require-detailed'"],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require-detailed', ','], 'no part given for --require-detailed (accepted: hvac)'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require-detailed', ''], 'no part given for --require-detailed (accepted: hvac)'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require-detailed', 'bogus', '--require_detailed', 'hvac'],
       '--require-detailed was given more than once; list every part in one option (e.g. --require-detailed hvac,lighting)'],
      [['write_baseline_osw', 'x.xml', '-o', 'out', '--require-detailed=hvac', '--require-detailed', 'hvac'],
       '--require-detailed was given more than once']
    ].each do |args, message|
      it "exits 1 for #{args.join(' ')}" do
        status, stdout, stderr = run_cli(*args)
        expect(status).to eq 1
        expect(stderr).to include(message)
        expect(stderr).not_to include('Deprecation warning')
        expect(stdout).to be_empty
      end
    end
  end

  describe '--require-detailed' do
    it 'passes hvac to the library, in either spelling' do
      stub_write(topology_hvac)
      Dir.mktmpdir do |dir|
        ['--require-detailed', '--require_detailed'].each do |flag|
          expect(run_cli('write_baseline_osw', xml, '-o', dir, flag, 'hvac').first).to be_nil
        end
        expect(run_cli('write_baseline_osw', xml, '-o', dir, '--require-detailed=hvac').first).to be_nil
        expect(BOSS::Boss).to have_received(:write_baseline_osw)
          .with(xml, dir, nil, ASHRAE90_1, require_detailed: ['hvac'], allow_approximations: true).exactly(3).times
      end
    end

    it 'passes nothing required by default' do
      stub_write(fallback_hvac)
      Dir.mktmpdir do |dir|
        run_cli('write_baseline_osw', xml, '-o', dir)
        expect(BOSS::Boss).to have_received(:write_baseline_osw)
          .with(xml, dir, nil, ASHRAE90_1, require_detailed: [], allow_approximations: true)
      end
    end

    {
      ['hvac,lighting'] => "BOSS can't require lighting from the file's data yet (accepted: hvac)\n",
      ['hvac', 'schedules'] => "BOSS can't require schedules from the file's data yet (accepted: hvac)\n",
      ['bogus'] => "unknown part 'bogus' for --require-detailed (accepted: hvac)\n"
    }.each do |values, message|
      it "refuses #{values.join(' ')} with exit 1 before calling the library" do
        expect(BOSS::Boss).not_to receive(:write_baseline_osw)
        status, _stdout, stderr = run_cli('write_baseline_osw', xml, '-o', 'out', '--require-detailed', *values)
        expect([status, stderr]).to eq [1, message]
      end
    end

    it 'says to put BUILDINGSYNC_FILE first when the option took it as a part' do
      expect(BOSS::Boss).not_to receive(:write_baseline_osw)
      status, _stdout, stderr = run_cli('write_baseline_osw', '--require-detailed', 'hvac', xml, '-o', 'out')
      expect(status).to eq 1
      expect(stderr).to eq "unknown part '#{xml}' for --require-detailed (accepted: hvac); " \
                           "if '#{xml}' is BUILDINGSYNC_FILE, put it before --require-detailed\n"
    end
  end

  describe 'per-command help' do
    before do
      expect(BOSS::Boss).not_to receive(:write_baseline_osw)
      expect(BOSS::Boss).not_to receive(:run_baseline_osw)
    end

    [
      ['write_baseline_osw', '--help'],
      ['write_baseline_osw', '-h'],
      ['write-baseline-osw', '--help'],
      ['write_baseline_osw', 'f.xml', '-o', 'd', '--require-detailed', 'hvac', '--help'],
      ['run_osw', '--help'],
      ['run_osw', '-o', 'd', '-h']
    ].each do |args|
      it "prints the command help and exits 0 for #{args.join(' ')}" do
        status, stdout, stderr = run_cli(*args)
        expect([status, stderr]).to eq [nil, '']
        # Thor names the program after $0, which is rspec here.
        expect(stdout).to match(/\AUsage:\n  \S+ #{args.first.tr('-', '_')} /)
      end
    end
  end

  describe 'on/off flags' do
    before { stub_write(fallback_hvac) }

    {
      ['--no-allow-approximations'] => { allow_approximations: false },
      ['--no-allow_approximations'] => { allow_approximations: false },
      ['--allow_approximations=false'] => { allow_approximations: false },
      ['--allow-approximations'] => { allow_approximations: true }
    }.each do |args, expected|
      it "maps #{args.join(' ')} to #{expected}" do
        Dir.mktmpdir do |dir|
          run_cli('write_baseline_osw', xml, '-o', dir, *args)
          expect(BOSS::Boss).to have_received(:write_baseline_osw).with(xml, dir, nil, ASHRAE90_1, require_detailed: [], **expected)
        end
      end
    end

    it 'treats -r as a switch: -r false does not run, and a file after -r is BUILDINGSYNC_FILE' do
      allow(BOSS::Boss).to receive(:run_baseline_osw).and_return([])
      Dir.mktmpdir do |dir|
        run_cli('write_baseline_osw', xml, '-o', dir, '-r', 'false')
        run_cli('write_baseline_osw', xml, '-o', dir, '--no-run')
        expect(BOSS::Boss).not_to have_received(:run_baseline_osw)

        status, stdout, = run_cli('write_baseline_osw', '-r', xml, '-o', dir)
        expect(BOSS::Boss).to have_received(:write_baseline_osw).with(xml, dir, any_args).exactly(3).times
        expect(BOSS::Boss).to have_received(:run_baseline_osw).with(dir).once
        expect(stdout).to include("Running #{File.join(dir, 'baseline', 'in.osw')}")
        # The stub wrote no out.osw.
        expect(status).to eq 1
      end
    end
  end

  describe 'write_baseline_osw output' do
    it 'names the OSW, the detailed HVAC measures with the warning count, and the report' do
      stub_write(topology_hvac)
      Dir.mktmpdir do |dir|
        status, stdout, stderr = run_cli('write_baseline_osw', xml, '-o', dir)
        expect([status, stderr]).to eq [nil, '']
        expect(stdout.lines.map(&:chomp)).to eq [
          "Baseline OSW written to: #{File.join(dir, 'baseline', 'in.osw')}",
          'HVAC: detailed records -> hvac_ptac, hvac_doas (1 warning note)',
          "Report: #{File.join(dir, 'baseline', 'baseline_report.json')}"
        ]
      end
    end

    it 'leaves out the warning count when there is none' do
      stub_write(topology_hvac.merge(notes: [{ level: 'info', basis: 'doc', applied: true, text: 'b' }]))
      Dir.mktmpdir do |dir|
        expect(run_cli('write_baseline_osw', xml, '-o', dir)[1]).to include("\nHVAC: detailed records -> hvac_ptac, hvac_doas\n")
      end
    end

    it 'counts the fallback reasons' do
      stub_write(fallback_hvac)
      Dir.mktmpdir do |dir|
        expect(run_cli('write_baseline_osw', xml, '-o', dir)[1]).to include("\nHVAC: create_typical fallback (3 reasons)\n")
      end
    end

    it 'prints a BaselineError and the report path on stderr, without a backtrace, and exits 1' do
      error = BOSS::BaselineError.new("Detailed HVAC required (--require-detailed hvac), but ...\n  - reason", stage: 'hvac_plan')
      error.report_path = 'out/baseline/baseline_report.json'
      allow(BOSS::Boss).to receive(:write_baseline_osw).and_raise(error)
      status, stdout, stderr = run_cli('write_baseline_osw', xml, '-o', 'out', '--require-detailed', 'hvac')
      expect([status, stdout]).to eq [1, '']
      expect(stderr).to eq "Detailed HVAC required (--require-detailed hvac), but ...\n  - reason\nSee out/baseline/baseline_report.json\n"
    end

    it 'lets an unexpected error raise with its backtrace' do
      allow(BOSS::Boss).to receive(:write_baseline_osw).and_raise(NoMethodError, 'a bug')
      expect { described_class.start(['write_baseline_osw', xml, '-o', 'out']) }.to raise_error(NoMethodError, 'a bug')
    end
  end

  describe 'run_osw' do
    def write_out_osw(dir, completed_status)
      File.write(File.join(dir, 'baseline', 'out.osw'), JSON.generate(completed_status:))
    end

    it 'prints the OSW it runs and the completed_status, and exits 0 on Success' do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, 'baseline'))
        allow(BOSS::Boss).to receive(:run_baseline_osw) { write_out_osw(dir, 'Success') && [] }
        status, stdout, = run_cli('run_osw', '-o', dir)
        expect(status).to be_nil
        expect(stdout.lines.map(&:chomp)).to eq ["Running #{File.join(dir, 'baseline', 'in.osw')}",
                                                 "Simulation completed_status: Success (#{File.join(dir, 'baseline', 'out.osw')})"]
      end
    end

    it 'exits 1 when the simulation fails' do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, 'baseline'))
        allow(BOSS::Boss).to receive(:run_baseline_osw) { write_out_osw(dir, 'Fail') && ["Failed to run OSW 'x'"] }
        status, _stdout, stderr = run_cli('run_osw', '-o', dir)
        expect(status).to eq 1
        expect(stderr).to eq "Failed to run OSW 'x'\nSimulation completed_status: Fail (#{File.join(dir, 'baseline', 'out.osw')})\n"
      end
    end

    it 'ignores an out.osw left by an earlier run' do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, 'baseline'))
        write_out_osw(dir, 'Success')
        File.utime(Time.now - 60, Time.now - 60, File.join(dir, 'baseline', 'out.osw'))
        allow(BOSS::Boss).to receive(:run_baseline_osw).and_return([])
        status, _stdout, stderr = run_cli('run_osw', '-o', dir)
        expect([status, stderr]).to eq [1, "The simulation wrote no #{File.join(dir, 'baseline', 'out.osw')}\n"]
      end
    end

    it 'prints a refusal and the report path before printing Running, and exits 1' do
      error = BOSS::BaselineError.new('The last write_baseline_osw into out failed (stage hvac_plan), ...', stage: 'run')
      error.report_path = 'out/baseline/baseline_report.json'
      allow(BOSS::Boss).to receive(:runnable_baseline_osw).and_raise(error)
      expect(BOSS::Boss).not_to receive(:run_baseline_osw)
      status, stdout, stderr = run_cli('run_osw', '-o', 'out')
      expect([status, stdout]).to eq [1, '']
      expect(stderr).to eq "The last write_baseline_osw into out failed (stage hvac_plan), ...\nSee out/baseline/baseline_report.json\n"
    end
  end
end
