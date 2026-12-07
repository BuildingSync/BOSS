# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'nokogiri'

# Every fixture under spec/files/v2.7.0 must validate against BuildingSync 2.7.0, except files named
# '*Invalid Schema*', which must not. BOSS itself parses with REXML and never validates, so without
# this spec an invalid fixture passes every other spec.
RSpec.describe 'BuildingSync 2.7.0 fixtures' do
  schema_dir = File.expand_path('../../schemas', __dir__)
  fixture_dir = File.expand_path('../../files/v2.7.0', __dir__)
  gbxml_url = 'https://github.com/BuildingSync/gbXML_Schemas/releases/download/v6.01/GreenBuildingXML_Ver6.01.xsd'
  fixtures = Dir.glob(File.join(fixture_dir, '**', '*.xml')).sort
  invalid, valid = fixtures.partition { |path| File.basename(path).include?('Invalid Schema') }

  # Nokogiri cannot follow the https import of gbXML, so point it at the vendored copy (spec/schemas/README.md).
  # Fixtures are parsed strictly, so a file that is not well-formed fails instead of being repaired.
  schema = lambda do
    @schema ||= begin
      xsd = File.read(File.join(schema_dir, 'BuildingSync-2.7.0.xsd'))
      raise 'the gbXML import location changed' if !xsd.include?("schemaLocation=\"#{gbxml_url}\"")

      xsd = xsd.sub("schemaLocation=\"#{gbxml_url}\"", 'schemaLocation="GreenBuildingXML_Ver6.01.xsd"')
      Dir.chdir(schema_dir) { Nokogiri::XML::Schema(xsd) }
    end
  end

  it 'finds the fixtures' do
    expect(valid.length).to be > 50
    expect(invalid.map { |path| File.basename(path) }).to eq(['Example - Invalid Schema.xml'])
  end

  valid.each do |path|
    it "#{path.delete_prefix("#{fixture_dir}/")} validates" do
      errors = schema.call.validate(Nokogiri::XML(File.read(path), &:strict))
      expect(errors.map { |error| "#{error.line}: #{error.message}" }).to eq([])
    end
  end

  invalid.each do |path|
    it "#{path.delete_prefix("#{fixture_dir}/")} does not validate" do
      expect(schema.call.validate(Nokogiri::XML(File.read(path), &:strict))).not_to be_empty
    end
  end
end
