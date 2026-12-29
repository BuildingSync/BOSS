# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'fileutils'
require 'openstudio'
require 'tmpdir'

# Every fixture under spec/files/v2.7.0 must validate against BuildingSync 2.7.0, except files named
# '*Invalid Schema*', which must not. BOSS itself parses with REXML and never validates, so without
# this spec an invalid fixture passes every other spec.
#
# It uses OpenStudio::XMLValidator, OpenStudio's own libxml2 validator, so it needs no XML gem.
RSpec.describe 'BuildingSync 2.7.0 fixtures' do
  schema_dir = File.expand_path('../../schemas', __dir__)
  fixture_dir = File.expand_path('../../files/v2.7.0', __dir__)
  gbxml_url = 'https://github.com/BuildingSync/gbXML_Schemas/releases/download/v6.01/GreenBuildingXML_Ver6.01.xsd'
  fixtures = Dir.glob(File.join(fixture_dir, '**', '*.xml')).sort
  invalid, valid = fixtures.partition { |path| File.basename(path).include?('Invalid Schema') }

  # libxml2 cannot follow the https import of gbXML, so the validator reads a copy of the XSD, in a
  # temporary directory, that imports the vendored gbXML file next to it (spec/schemas/README.md).
  before(:all) do
    xsd = File.read(File.join(schema_dir, 'BuildingSync-2.7.0.xsd'))
    raise 'the gbXML import location changed' if !xsd.include?("schemaLocation=\"#{gbxml_url}\"")

    @schema_copy_dir = Dir.mktmpdir('boss-fixture-schemas')
    xsd_path = File.join(@schema_copy_dir, 'BuildingSync-2.7.0.xsd')
    File.write(xsd_path, xsd.sub("schemaLocation=\"#{gbxml_url}\"", 'schemaLocation="GreenBuildingXML_Ver6.01.xsd"'))
    FileUtils.cp(File.join(schema_dir, 'GreenBuildingXML_Ver6.01.xsd'), @schema_copy_dir)
    @validator = OpenStudio::XMLValidator.new(OpenStudio::Path.new(xsd_path))
  end

  after(:all) do
    FileUtils.rm_rf(@schema_copy_dir) if @schema_copy_dir
  end

  # The validator's error messages for the file at path; none when it is valid. A file that is not
  # well-formed has errors too. The validator also logs each error, so the standard out log hides its
  # channel meanwhile. (Disabling that log would not mute it: with no log enabled, every message prints.)
  def schema_errors(path)
    stdout_log = OpenStudio::Logger.instance.standardOutLogger
    channels = stdout_log.channelRegex
    stdout_log.setChannelRegex('(?!openstudio\\.XMLValidator$).*')
    valid = @validator.validate(OpenStudio::Path.new(path))
    messages = @validator.errors.map(&:logMessage)
    return messages if valid || !messages.empty?

    ['not valid, with no error message']
  ensure
    channels.is_initialized ? stdout_log.setChannelRegex(channels.get) : stdout_log.resetChannelRegex
  end

  it 'finds the fixtures' do
    expect(valid.length).to be > 50
    expect(invalid.map { |path| File.basename(path) }).to eq(['Example - Invalid Schema.xml'])
  end

  valid.each do |path|
    it "#{path.delete_prefix("#{fixture_dir}/")} validates" do
      expect(schema_errors(path)).to eq([])
    end
  end

  invalid.each do |path|
    it "#{path.delete_prefix("#{fixture_dir}/")} does not validate" do
      expect(schema_errors(path)).not_to be_empty
    end
  end

  it 'rejects a file that is not well-formed' do
    path = File.join(@schema_copy_dir, 'not_well_formed.xml')
    File.write(path, '<auc:BuildingSync xmlns:auc="http://buildingsync.net/schemas/bedes-auc/2019"><auc:Facilities>')
    expect(schema_errors(path)).not_to be_empty
  end
end
