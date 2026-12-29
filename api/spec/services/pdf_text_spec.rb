# frozen_string_literal: true

require "rails_helper"

# PdfText must read every page exactly as pdf-reader 2.15.1 did: the same
# Page#text, the same merged runs and the same glyphs, down to each glyph's
# position, width and size. The digests in the fixture were taken by running
# pdf-reader 2.15.1's own Page#text, #runs and #runs(merge: false) on these
# PDFs (synthetic ones from PdfTextFixtures, and the official form templates
# in lib/assets).
#
# Two lib/assets templates are left out: the scanned Guam W-1 and SW-2.
# Their Type1 fonts use the built-in StandardEncoding, which 2.18.0 decodes
# correctly and 2.15.1 didn't (2.15.1 read "EMPLOYER’S" as "EMPLOYER“S" and
# an em dash as a bullet). That fix comes from font decoding, not layout,
# and touches no letter, digit, "$", "," or ".".
RSpec.describe PdfText do
  legacy_digests = JSON.parse(Rails.root.join("spec/fixtures/pdf_text/pdf_reader_2_15_1_digests.json").read)

  def digests(reader)
    rows = ->(runs) { runs.map { |run| [ run.text, run.x, run.y, run.width, run.font_size ] } }
    pages = reader.pages.map do |page|
      { text: described_class.text(page), runs: rows.(described_class.runs(page)), glyphs: rows.(described_class.glyphs(page)) }
    end
    %i[text runs glyphs].to_h { |key| [ key.to_s, Digest::SHA256.hexdigest(JSON.generate(pages.map { |page| page[key] })) ] }
  end

  it "was checked against the pdf-reader in the lockfile" do
    # PdfText subclasses PageTextReceiver. Before moving pdf-reader, rerun this
    # spec and the PDF specs on the new version, then update the constant.
    expect(Gem.loaded_specs.fetch("pdf-reader").version.to_s).to eq(described_class::CHECKED_PDF_READER_VERSION)
  end

  PdfTextFixtures.all.each do |name, bytes|
    it "reads #{name.tr('_', ' ')} as pdf-reader 2.15.1 did" do
      expect(digests(PDF::Reader.new(StringIO.new(bytes)))).to eq(legacy_digests.fetch(name))
    end

    it "reads #{name.tr('_', ' ')} differently with pdf-reader's own Page#text" do
      reader = PDF::Reader.new(StringIO.new(bytes))
      native = reader.pages.map { |page| page.runs(merge: false).map(&:text) }
      legacy = reader.pages.map { |page| described_class.glyphs(page).map(&:text) }
      text_changed = reader.pages.any? { |page| page.text != described_class.text(page) }
      expect(text_changed || native != legacy).to be(true), "#{name} no longer shows how 2.18 differs"
    end
  end

  legacy_digests.keys.grep(%r{\Alib/assets/}).each do |path|
    it "reads #{File.basename(path)} as pdf-reader 2.15.1 did" do
      expect(digests(PDF::Reader.new(Rails.root.join(path).to_s))).to eq(legacy_digests.fetch(path))
    end
  end
end
