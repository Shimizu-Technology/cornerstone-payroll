# frozen_string_literal: true

require "rails_helper"

# PdfText must read every page exactly as pdf-reader 2.15.1 did: the same
# Page#text, the same merged runs and the same glyphs, down to each glyph's
# position, width and size. The digests in the fixture were taken by running
# pdf-reader 2.15.1's own Page#text, #runs and #runs(merge: false) on these
# PDFs (synthetic ones from PdfTextFixtures, and the official form templates
# in lib/assets).
#
# Take digests on Linux, with the app's json version. On a rotated page many
# glyphs tie for position, and 2.15.1 left ties to Array#sort, which orders
# them differently on a Mac. PdfText keeps the Linux (production) order
# everywhere.
#
# Two lib/assets templates are left out: the scanned Guam W-1 and SW-2.
# Their fonts list glyph names from byte 128 on (/Differences), starting with
# /.notdef. 2.15.1 didn't count that unknown name, so every later character
# was one off: "EMPLOYER’S" read as "EMPLOYER“S" and an em dash as a bullet.
# 2.18.0 counts it. That fix comes from font decoding, not layout, and in
# those two forms it touches no letter, digit, "$", "," or ".".
#
# 2.18.0 also reads a symbolic TrueType font with no /Encoding and no
# /ToUnicode as Mac Roman. Plain letters, digits and amounts are the same;
# accented letters in such a font could change. No file we have uses one.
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

  it "refuses a page whose text grid would be enormous" do
    pdf = Prawn::Document.new(page_size: [ 10_000, 10_000 ], margin: 0)
    pdf.draw_text("tiny", at: [ 10, 10 ], size: 1)
    page = PDF::Reader.new(StringIO.new(pdf.render)).pages.first

    expect { described_class.text(page) }.to raise_error(PDF::Reader::MalformedPDFError, /too large/)
  end

  legacy_digests.keys.grep(%r{\Alib/assets/}).each do |path|
    it "reads #{File.basename(path)} as pdf-reader 2.15.1 did" do
      expect(digests(PDF::Reader.new(Rails.root.join(path).to_s))).to eq(legacy_digests.fetch(path))
    end
  end
end
