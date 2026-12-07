# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/hvac_topology_selector'
require 'BOSS/baseline_hvac_planner'

# spec/files/v2.7.0/l200_hvac: the l200_*.xml files come from generate.rb; the NYC file is hand-written.
RSpec.describe 'L200 HVAC fixtures' do
  selector = BOSS::HvacTopologySelector
  dir = File.expand_path('../../files/v2.7.0/l200_hvac', __dir__)
  generated = Dir.glob(File.join(dir, 'l200_*.xml')).sort
  all = Dir.glob(File.join(dir, '*.xml')).sort

  hvac_systems = lambda do |path|
    doc = REXML::Document.new(File.read(path), ignore_whitespace_nodes: :all)
    REXML::XPath.first(doc, "//*[local-name()='HVACSystems']")
  end
  # file name => the :match results, read once per mode
  matches = Hash.new do |memo, (path, allow)|
    memo[[path, allow]] = selector.new(allow_approximations: allow).select(hvac_systems.call(path)).select { |r| r.status == :match }
  end
  # The fixtures with a plain match (no :policy or :approximation basis) for the configuration, in both modes.
  covering = lambda do |paths, configuration, &extra|
    paths.select do |path|
      [true, false].all? do |allow|
        matches[[path, allow]].any? { |r| r.configuration == configuration && r.basis.nil? && (extra.nil? || extra.call(r)) }
      end
    end
  end

  it 'finds the generated fixtures' do
    expect(generated.length).to be >= 17
  end

  selector::DELIVERY_RULES.select { |rule| rule[:status] == :match }.each do |rule|
    it "has a generated fixture that selects the '#{rule[:configuration]}' row" do
      found = covering.call(generated, rule[:configuration]) { |r| r.measure == rule[:measure] }
      expect(found).not_to be_empty, "no l200_*.xml from generate.rb matches '#{rule[:configuration]}' in both modes"
    end
  end

  selector::TERMINAL_COOLING_CONFIGURATIONS.each do |variant, configuration|
    it "has a fixture that pairs the '#{variant}' heating_with_terminal_cooling variant" do
      found = covering.call(all, configuration) do |r|
        r.measure == selector::TERMINAL_COOLING_MEASURE && r.measure_arguments['heating_source'] == variant
      end
      expect(found).not_to be_empty, "no l200_hvac fixture pairs '#{variant}' in both modes"
    end
  end

  {
    'l200_ptac_hot_water_coil.xml' => [['Delivery-1'], { 'heating_source' => 'hot_water_ptac_coil', 'boiler_fuel' => 'NaturalGas' }],
    'l200_electric_baseboard_ptac.xml' => [['Delivery-1', 'Delivery-2'], { 'heating_source' => 'electric_baseboard' }],
    'l200_hot_water_baseboard_ptac.xml' => [['Delivery-1', 'Delivery-2'],
                                            { 'heating_source' => 'hot_water_baseboard', 'boiler_fuel' => 'NaturalGas' }]
  }.each do |name, (deliveries, arguments)|
    it "selects one heating_with_terminal_cooling match for #{name}, covering #{deliveries.join(' and ')}" do
      results = selector.new.select(hvac_systems.call(File.join(dir, name)))
      expect(results.length).to eq(1)
      expect(results.first).to have_attributes(status: :match, measure: selector::TERMINAL_COOLING_MEASURE,
                                               measure_arguments: arguments, blocking: nil, basis: nil, air_loop: nil)
      expect(results.first.record_ids.first(deliveries.length)).to eq(deliveries)
    end
  end

  it 'writes the baseboard pairs in the explicit form, with NoHeating and NoCooling sources' do
    ['l200_electric_baseboard_ptac.xml', 'l200_hot_water_baseboard_ptac.xml'].each do |name|
      systems = hvac_systems.call(File.join(dir, name))
      refs = ['Delivery-1', 'Delivery-2'].map do |id|
        delivery = REXML::XPath.first(systems, ".//*[@ID='#{id}']")
        ['HeatingSourceID', 'CoolingSourceID'].map { |ref| delivery.elements["*[local-name()='#{ref}']"].attributes['IDref'] }
      end
      expect(refs).to eq([['HeatingSource-1', 'CoolingSource-None'], ['HeatingSource-None', 'CoolingSource-1']]), name
      expect(REXML::XPath.first(systems, ".//*[@ID='HeatingSource-None']//*[local-name()='NoHeating']")).not_to be_nil
      expect(REXML::XPath.first(systems, ".//*[@ID='CoolingSource-None']//*[local-name()='NoCooling']")).not_to be_nil
    end
  end

  generated.each do |path|
    it "plans topology for #{File.basename(path)} in both modes" do
      [true, false].each do |allow|
        plan = BOSS::BaselineHvacPlanner.new(allow_approximations: allow).plan(hvac_systems.call(path), '90.1-2013')
        expect(plan.status).to eq(:topology), "allow_approximations #{allow}: #{plan.messages.join("\n")}"
      end
    end
  end
end
