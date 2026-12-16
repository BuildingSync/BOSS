# frozen_string_literal: true

# *******************************************************************************
# OpenStudio(R), Copyright (c) Alliance for Energy Innovation, LLC.
# BuildingSync(R), Copyright (c) Alliance for Energy Innovation, LLC.
# See also https://github.com/BuildingSync/BOSS/blob/develop/LICENSE.md
# *******************************************************************************

require 'rexml/document'
require 'BOSS/baseline_hvac_planner'

# Documents and premises shared by the PremisesScope specs.
module PremisesScopeSpecDocuments
  # Facility F-1 / Site Site-1 holding Building B-1 with Sections S-A and S-B (each with content), an
  # empty Section S-E, and optionally a 'Whole building' Section S-W.
  # @param second_building [false, Symbol] where Building B-2 goes: false (none), :site (an empty B-2
  #   after B-1 in Site-1), :other_site (Site-2 with B-2 in F-1) or :other_facility (F-2 / Site-2 / B-2)
  # @param b2_first [Boolean] B-2 before B-1 in Site-1
  # @param b2_sections [Boolean] B-2 gets Section S-X, with ThermalZone TZ-X and Space SP-X (a non-empty B-2)
  # @param idless_building [Boolean] an extra <Building/> in Site-1
  # @param site_id [String, nil] Site-1's ID; nil omits the attribute
  def document(whole: false, second_building: false, b2_first: false, b2_sections: false, idless_building: false, site_id: 'Site-1')
    if ![false, :site, :other_site, :other_facility].include?(second_building)
      raise ArgumentError, "second_building: expects false, :site, :other_site or :other_facility, got #{second_building.inspect}"
    end
    raise ArgumentError, 'b2_first: puts B-2 in Site-1; use it without second_building' if b2_first && second_building

    sections = ['S-A', 'S-B'].map { |id| "<Section ID=\"#{id}\"><SectionType>Space function</SectionType></Section>" }
    sections << '<Section ID="S-E"/>'
    sections << '<Section ID="S-W"><SectionType>Whole building</SectionType></Section>' if whole
    b1 = "<Building ID=\"B-1\"><Sections>#{sections.join}</Sections></Building>"
    b2 = if b2_sections
           '<Building ID="B-2"><Sections><Section ID="S-X"><SectionType>Space function</SectionType>' \
             '<ThermalZones><ThermalZone ID="TZ-X"><Spaces><Space ID="SP-X"/></Spaces></ThermalZone></ThermalZones>' \
             '</Section></Sections></Building>'
         else
           '<Building ID="B-2"/>'
         end
    site_buildings = b2_first ? [b2, b1] : [b1]
    site_buildings << b2 if second_building == :site
    site_buildings << '<Building/>' if idless_building
    site_attr = site_id.nil? ? '' : " ID=\"#{site_id}\""
    sites = "<Site#{site_attr}><Buildings>#{site_buildings.join}</Buildings></Site>"
    sites += "<Site ID=\"Site-2\"><Buildings>#{b2}</Buildings></Site>" if second_building == :other_site
    facilities = "<Facility ID=\"F-1\"><Sites>#{sites}</Sites></Facility>"
    if second_building == :other_facility
      facilities += "<Facility ID=\"F-2\"><Sites><Site ID=\"Site-2\"><Buildings>#{b2}</Buildings></Site></Sites></Facility>"
    end
    REXML::Document.new("<BuildingSync><Facilities>#{facilities}</Facilities></BuildingSync>")
  end

  # The same document with every element in the auc: namespace prefix.
  def prefixed(doc)
    xml = doc.to_s.gsub(%r{<(/?)(\w)}, '<\\1auc:\\2').sub('<auc:BuildingSync', '<auc:BuildingSync xmlns:auc="http://buildingsync.net/schemas/bedes-auc/2019"')
    REXML::Document.new(xml)
  end

  def b2_element(doc) = REXML::XPath.first(doc, "//*[local-name()='Building'][@ID='B-2']")

  def premise(type, id) = { type:, id: }
end

RSpec.describe BOSS::PremisesScope do
  include PremisesScopeSpecDocuments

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

    it 'reads covering Sections as the modeled Building when the file has other Buildings' do
      [:site, :other_site, :other_facility].each do |second_building|
        expect(described_class.normalize([sa, sb], document(second_building:))).to eq([building]), second_building.to_s
      end
    end

    it 'keeps Sections of the first Building when another Building is modeled' do
      expect(described_class.covered_building_id([sa, sb], document(b2_first: true))).to be_nil
      expect(described_class.normalize([sa, sb], document(b2_first: true))).to eq [sa, sb]
    end

    it 'keeps Sections without a modeled building' do
      expect(described_class.normalize([sa, sb], document, building: nil)).to eq [sa, sb]
    end

    it 'reads Sections against the building it is given' do
      doc = document(second_building: :site)
      expect(described_class.normalize([sa, sb], doc)).to eq [building]
      b2 = BOSS::PremisesScope::ModeledBuilding.from(b2_element(doc))
      expect(described_class.normalize([sa, sb], doc, building: b2)).to eq [sa, sb]
    end

    it 'keeps Spaces and ThermalZones' do
      premises = [premise('Space', 'Space-1'), premise('ThermalZone', 'TZ-1')]
      expect(described_class.normalize(premises, document)).to eq premises
    end

    it 'reads premises that cover the modeled building as that Building' do
      site = premise('Site', 'Site-1')
      {
        'its Building plus its own Section' => [[building, sa], document],
        'its Building plus its one-building Site' => [[building, site], document],
        'its one-building Site' => [[site], document],
        'its one-building Facility' => [[premise('Facility', 'F-1')], document],
        "its Building plus its 'Whole building' Section" => [[building, sw], document(whole: true)],
        'its Building plus its empty Section' => [[building, premise('Section', 'S-E')], document]
      }.each do |label, (premises, doc)|
        expect(described_class.normalize(premises, doc)).to eq([building]), label
      end
    end

    it 'keeps premises that do not cover the modeled building, and never reads another building as a whole' do
      {
        'a Site that also holds an empty B-2' => [[premise('Site', 'Site-1')], document(second_building: :site)],
        'a Facility that also holds Site-2' => [[premise('Facility', 'F-1')], document(second_building: :other_site)],
        'another Site, which holds only B-2' => [[premise('Site', 'Site-2')], document(second_building: :other_site)],
        'a Site that is not in the file' => [[premise('Site', 'Site-nope')], document],
        'another Building plus its own Section' =>
          [[premise('Building', 'B-2'), premise('Section', 'S-X')], document(second_building: :site, b2_sections: true)],
        'the Building plus a Section of another building' => [[building, premise('Section', 'S-OTHER')], document],
        'the Building plus a Space' => [[building, premise('Space', 'Space-1')], document]
      }.each do |label, (premises, doc)|
        expect(described_class.normalize(premises, doc)).to eq(premises), label
      end
    end

    it 'keeps a Building link plus its own Section without a modeled building' do
      expect(described_class.normalize([building, sa], document, building: nil)).to eq [building, sa]
    end
  end

  describe '.key' do
    it 'is nil without premises' do
      expect(described_class.key([], document)).to be_nil
    end

    it 'reads covering Sections as the modeled Building when the file has other Buildings' do
      [:site, :other_site, :other_facility].each do |second_building|
        expect(described_class.key([sb, sa, sa], document(second_building:))).to eq([building]), second_building.to_s
        expect(described_class.key([sa, sb], document(second_building:))).to eq([building]), second_building.to_s
      end
    end

    it 'is the same for the same premises in any order or with repeats' do
      expect(described_class.key([sb, sa, sa], document, building: nil)).to eq [sa, sb]
      expect(described_class.key([sa, sb], document, building: nil)).to eq [sa, sb]
    end

    it 'compares normalized scopes' do
      expect(described_class.key([building, sa], document)).to eq described_class.key([sa, sb], document)
      expect(described_class.key([premise('Site', 'Site-1')], document)).to eq described_class.key([building, sa], document)
    end
  end

  describe '.overlap?' do
    it 'finds a shared premise, or a building beside anything in it, but not distinct parts or another building' do
      doc = document(whole: true, second_building: :site)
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

  describe '.modeled_building' do
    it 'reads the IDs premises checks need' do
      expect(described_class.modeled_building(document(second_building: :other_site))).to have_attributes(
        id: 'B-1', site_id: 'Site-1', facility_id: 'F-1', section_ids: ['S-A', 'S-B', 'S-E'],
        site_building_ids: ['B-1'], facility_building_ids: ['B-1', 'B-2']
      )
    end

    it 'counts every Building element, including empty ones and ones without an ID' do
      found = described_class.modeled_building(document(second_building: :site, idless_building: true))
      expect(found.site_building_ids).to eq ['B-1', 'B-2', nil]
      expect(found.facility_building_ids).to eq ['B-1', 'B-2', nil]
      expect([found.section_ids, found.site_building_ids, found.facility_building_ids]).to all(be_frozen)
    end

    it 'has no site_id when the Site has no ID' do
      expect(described_class.modeled_building(document(site_id: nil))).to have_attributes(id: 'B-1', site_id: nil, facility_id: 'F-1')
    end

    it 'is the first Building in the first Site of the first Facility' do
      expect(described_class.modeled_building(document(second_building: :site)).id).to eq 'B-1'
      expect(described_class.modeled_building(document(second_building: :other_facility)).id).to eq 'B-1'
      expect(described_class.modeled_building(document(b2_first: true)).id).to eq 'B-2'
      expect(described_class::MODELED_BUILDING_TEXT).to eq 'the first Building in the first Site of the first Facility'
    end

    it 'is nil without a Facility / Site / Building path, or when the first Building has no ID' do
      no_facilities = REXML::Document.new('<BuildingSync><Buildings><Building ID="B-1"/></Buildings></BuildingSync>')
      no_buildings = REXML::Document.new('<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"/></Sites>' \
                                         '</Facility></Facilities></BuildingSync>')
      idless_first = REXML::Document.new('<BuildingSync><Facilities><Facility ID="F-1"><Sites><Site ID="Site-1"><Buildings>' \
                                         '<Building/><Building ID="B-1"/></Buildings></Site></Sites></Facility></Facilities></BuildingSync>')
      expect([no_facilities, no_buildings, idless_first].map { |doc| described_class.modeled_building(doc) }).to eq [nil, nil, nil]
      expect(described_class.modeled_building(nil)).to be_nil
      expect(described_class.modeled_building(REXML::Element.new('Building'))).to be_nil
    end

    it 'works from the Document, from an inner element, and with an auc: prefix' do
      doc = document
      section = REXML::XPath.first(doc, "//*[local-name()='Section'][@ID='S-A']")
      expect(described_class.modeled_building(doc).element).to equal REXML::XPath.first(doc, "//*[local-name()='Building']")
      expect(described_class.modeled_building(section).id).to eq 'B-1'
      auc = prefixed(document(second_building: :site))
      expect(auc.root.prefix).to eq 'auc'
      expect(described_class.modeled_building(auc)).to have_attributes(
        id: 'B-1', site_id: 'Site-1', facility_id: 'F-1', section_ids: ['S-A', 'S-B', 'S-E'], site_building_ids: ['B-1', 'B-2']
      )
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
    expect(BOSS::BaselineHvacPlanner.normalize_premises([sa, sb], doc, building: nil)).to eq [sa, sb]
    expect(BOSS::BaselineHvacPlanner.covered_building_id([sa, sb], doc, building: nil)).to be_nil
  end
end

RSpec.describe BOSS::PremisesScope::ModeledBuilding do
  include PremisesScopeSpecDocuments

  building = { type: 'Building', id: 'B-1' }
  sa = { type: 'Section', id: 'S-A' }

  it 'is nil from nil' do
    expect(described_class.from(nil)).to be_nil
  end

  it 'coerces a ModeledBuilding, a Building element or nil' do
    doc = document
    found = BOSS::PremisesScope.modeled_building(doc)
    expect(described_class.coerce(found)).to equal found
    expect(described_class.coerce(nil)).to be_nil
    element = REXML::XPath.first(doc, "//*[local-name()='Building']")
    expect(described_class.coerce(element)).to be_a(described_class).and have_attributes(id: 'B-1', element:)
    expect { described_class.coerce('B-1') }.to raise_error(
      ArgumentError, 'building: expects a PremisesScope::ModeledBuilding, a Building REXML::Element or nil, got String'
    )
  end

  it 'is the Building premise' do
    expect(BOSS::PremisesScope.modeled_building(document).premise).to eq building
  end

  it 'covers its Building, and its Site and Facility when they hold only it' do
    found = BOSS::PremisesScope.modeled_building(document)
    expect([building, premise('Site', 'Site-1'), premise('Facility', 'F-1')].map { |p| found.covers?(p) }).to eq [true, true, true]
    expect([sa, premise('Space', 'Space-1')].map { |p| found.covers?(p) }).to eq [false, false]
  end

  it 'even an empty Building stops a Site link from counting' do
    found = BOSS::PremisesScope.modeled_building(document(second_building: :site))
    expect(found.covers?(premise('Site', 'Site-1'))).to be false
    expect(found.covers?(premise('Facility', 'F-1'))).to be false
    expect(found.covers?(building)).to be true
  end

  it 'does not cover a Facility with another Site, another Site, or an ID that is not in the file' do
    found = BOSS::PremisesScope.modeled_building(document(second_building: :other_site))
    expect(found.covers?(premise('Site', 'Site-1'))).to be true
    expect(found.covers?(premise('Facility', 'F-1'))).to be false
    expect(found.covers?(premise('Site', 'Site-2'))).to be false
    expect(found.covers?(premise('Building', 'B-2'))).to be false
    expect([premise('Building', 'B-X'), premise('Site', 'Site-X'), premise('Facility', 'F-X')].map { |p| found.covers?(p) })
      .to eq [false, false, false]
  end

  it 'does not cover a Site without an ID' do
    expect(BOSS::PremisesScope.modeled_building(document(site_id: nil)).covers?({ type: 'Site', id: nil })).to be false
  end

  it 'knows its own Sections' do
    found = BOSS::PremisesScope.modeled_building(document(second_building: :site, b2_sections: true))
    expect([sa, premise('Section', 'S-E'), premise('Section', 'S-X'), premise('Space', 'S-A')].map { |p| found.section?(p) })
      .to eq [true, true, false, false]
  end
end

RSpec.describe BOSS::PremisesScope, '.identity_problems' do
  include PremisesScopeSpecDocuments

  building = { type: 'Building', id: 'B-1' }
  sa = { type: 'Section', id: 'S-A' }

  only = 'BOSS models only Building B-1 (the first Building in the first Site of the first Facility)'

  def problems(premises, doc = document, **options) = described_class.identity_problems('PTAC', premises, doc, **options)

  it 'says when the file has no Building that BOSS can model' do
    expect(problems([building], document, building: nil)).to eq [
      'PTAC links Building B-1, but the file has no Building that BOSS can model ' \
      '(the first Building in the first Site of the first Facility must exist and have an ID).'
    ]
  end

  it 'names a Building, Site or Facility ID that is not in the file' do
    expect(problems([premise('Building', 'B-2'), premise('Site', 'Site-nope'), premise('Facility', 'F-nope')])).to eq [
      "PTAC links Building B-2, but the file has no Building with that ID; #{only}.",
      "PTAC links Site Site-nope, but the file has no Site with that ID; #{only}.",
      "PTAC links Facility F-nope, but the file has no Facility with that ID; #{only}."
    ]
  end

  it "names a Site link to a Building's ID as a Site that is not in the file" do
    expect(problems([premise('Site', 'B-2')], document(second_building: :site))).to eq [
      "PTAC links Site B-2, but the file has no Site with that ID; #{only}."
    ]
  end

  it 'names another Building' do
    expect(problems([premise('Building', 'B-2')], document(second_building: :site))).to eq [
      "PTAC links Building B-2, but #{only}."
    ]
  end

  it 'lists the buildings of its own Site or Facility when it holds more than one' do
    expect(problems([premise('Site', 'Site-1')], document(second_building: :site))).to eq [
      "PTAC links Site Site-1, which holds 2 buildings (B-1, B-2); #{only}."
    ]
    expect(problems([premise('Facility', 'F-1')], document(second_building: :other_site))).to eq [
      "PTAC links Facility F-1, which holds 2 buildings (B-1, B-2); #{only}."
    ]
    expect(problems([premise('Site', 'Site-1')], document(idless_building: true))).to eq [
      "PTAC links Site Site-1, which holds 2 buildings (B-1, a Building without an ID); #{only}."
    ]
  end

  it 'names the Site or Facility of the modeled building when another one is linked' do
    expect(problems([premise('Site', 'Site-2')], document(second_building: :other_site))).to eq [
      "PTAC links Site Site-2, but #{only}, which is in Site Site-1."
    ]
    expect(problems([premise('Facility', 'F-2')], document(second_building: :other_facility))).to eq [
      "PTAC links Facility F-2, but #{only}, which is in Facility F-1."
    ]
    expect(problems([premise('Site', 'Site-2')], document(second_building: :other_site, site_id: nil))).to eq [
      "PTAC links Site Site-2, but #{only}, which is in another Site."
    ]
  end

  it 'names the building of a Section, Space or ThermalZone in another building' do
    premises = [premise('Section', 'S-X'), premise('ThermalZone', 'TZ-X'), premise('Space', 'SP-X')]
    expect(problems(premises, document(second_building: :site, b2_sections: true))).to eq [
      "PTAC links Section S-X, which is in Building B-2; #{only}.",
      "PTAC links ThermalZone TZ-X, which is in Building B-2; #{only}.",
      "PTAC links Space SP-X, which is in Building B-2; #{only}."
    ]
  end

  it 'is empty for the modeled building, its one-building Site, and a Section that is not in the file' do
    expect([[building], [premise('Site', 'Site-1')], [sa], [premise('Section', 'S-nope')]].map { |premises| problems(premises) })
      .to eq [[], [], [], []]
  end

  it 'says each problem once' do
    b2 = premise('Building', 'B-2')
    expect(problems([b2, b2], document(second_building: :site))).to eq ["PTAC links Building B-2, but #{only}."]
  end
end
