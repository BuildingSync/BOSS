# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/baseline_hvac_planner'

RSpec.describe BOSS::PremisesScope do
  # Building B-1 with Sections S-A and S-B (each with content), an empty Section S-E, and optionally
  # a 'Whole building' Section S-W or a second Building.
  def document(whole: false, second_building: false)
    sections = ['S-A', 'S-B'].map { |id| "<Section ID=\"#{id}\"><SectionType>Space function</SectionType></Section>" }
    sections << '<Section ID="S-E"/>'
    sections << '<Section ID="S-W"><SectionType>Whole building</SectionType></Section>' if whole
    buildings = "<Building ID=\"B-1\"><Sections>#{sections.join}</Sections></Building>"
    buildings += '<Building ID="B-2"/>' if second_building
    REXML::Document.new("<BuildingSync><Buildings>#{buildings}</Buildings></BuildingSync>")
  end

  def premise(type, id) = { type:, id: }

  building = { type: 'Building', id: 'B-1' }
  sa = { type: 'Section', id: 'S-A' }
  sb = { type: 'Section', id: 'S-B' }
  sw = { type: 'Section', id: 'S-W' }

  describe '.normalize' do
    it 'reads a Building link plus its own Sections as the Building' do
      expect(described_class.normalize([building, sa], document)).to eq [building]
    end

    it 'keeps a Building link plus a Section of another building' do
      premises = [building, premise('Section', 'S-OTHER')]
      expect(described_class.normalize(premises, document)).to eq premises
    end

    it 'reads Sections that cover every non-empty part of the building as the Building' do
      expect(described_class.normalize([sa, sb], document)).to eq [building]
    end

    it "reads the 'Whole building' Section as the Building" do
      expect(described_class.normalize([sw], document(whole: true))).to eq [building]
    end

    it 'keeps Sections that cover only part of the building' do
      expect(described_class.normalize([sa], document)).to eq [sa]
    end

    it 'keeps Sections when the document has more than one Building' do
      expect(described_class.normalize([sa, sb], document(second_building: true))).to eq [sa, sb]
    end

    it 'keeps Spaces and ThermalZones' do
      premises = [premise('Space', 'Space-1'), premise('ThermalZone', 'TZ-1')]
      expect(described_class.normalize(premises, document)).to eq premises
    end
  end

  describe '.key' do
    it 'is nil without premises' do
      expect(described_class.key([], document)).to be_nil
    end

    it 'is the same for the same premises in any order or with repeats' do
      expect(described_class.key([sb, sa, sa], document(second_building: true))).to eq [sa, sb]
      expect(described_class.key([sa, sb], document(second_building: true))).to eq [sa, sb]
    end

    it 'compares normalized scopes' do
      expect(described_class.key([building, sa], document)).to eq described_class.key([sa, sb], document)
    end
  end

  describe '.overlap?' do
    it 'finds a shared premise, or a building beside anything in it, but not distinct parts or another building' do
      doc = document(whole: true, second_building: true)
      b2 = premise('Building', 'B-2')
      pairs = [[[sa], [sa, sb]], [[building], [sb]], [[sw], [sa]], [[sa], [sb]], [[building], [b2]], [[sb], [b2]]]
      expect(pairs.map { |first, second| described_class.overlap?(first, second, doc) }).to eq [true, true, true, false, false, false]
    end

    it 'treats a Site, a Facility, or a Building that is not in the file as sharing every building' do
      doc = document
      wide = [premise('Site', 'Site-1'), premise('Facility', 'F-1'), premise('Building', 'B-X')]
      expect(wide.map { |p| described_class.overlap?([p], [sa], doc) }).to eq [true, true, true]
    end
  end

  it "recognizes a 'Whole building' Section" do
    doc = document(whole: true)
    expect([sw, sa, building].map { |p| described_class.whole_building_section?(p, doc) }).to eq [true, false, false]
  end

  it 'is what the planner uses under its public names' do
    doc = document
    expect(BOSS::BaselineHvacPlanner.normalize_premises([building, sa], doc)).to eq [building]
    expect(BOSS::BaselineHvacPlanner.covered_building_id([sa, sb], doc)).to eq 'B-1'
    expect(BOSS::BaselineHvacPlanner.covered_building_id([sa], doc)).to be_nil
  end
end
