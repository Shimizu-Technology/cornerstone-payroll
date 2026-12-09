# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# p2.10 (#978): Tax transmittal PDFs on the shared TransmittalPdfLayout, with
# no company, and a clear demo watermark and footer for demo organizations.
RSpec.describe TaxTransmittalPdfGenerator, :rls do
  let(:organization) { create(:organization, name: "Sample Tax Office") }

  def build_transmittal(org)
    TenantScope.with_tax_staff(org.id) do
      client = TaxClient.create!(organization: org, client_type: "individual", first_name: "Avery", last_name: "Sample")
      transmittal = TaxTransmittal.create_numbered!({ tax_client: client, notes: "Signed copies enclosed.",
        items: [ { kind: "tax_form", title: "Form 1040", quantity: 2 }, { kind: "payment", title: "Balance due", amount_cents: 7_500 } ] },
        organization: org, today: Date.new(2026, 4, 1))
      yield transmittal if block_given?
      [ transmittal, described_class.new(transmittal, organization: org) ]
    end
  end

  def text_of(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n")
  end

  it "renders the transmittal number, client, firm, grouped items, total and notes without a company" do
    transmittal, generator = build_transmittal(organization)
    bytes = TenantScope.with_tax_staff(organization.id) { generator.generate }

    expect(bytes).to start_with("%PDF")
    text = text_of(bytes)
    expect(text).to include("TRANSMITTAL", "TR-2026-0001", "Prepared by Sample Tax Office for Sample, Avery", "TAX FORMS",
      "Form 1040", "Quantity: 2", "PAYMENTS", "Balance due", "$75.00", "Total listed amount", "Signed copies enclosed.",
      "tax-transmittal-v1 · Page 1")
    expect(text).not_to include(DemoPdfFooter::TEXT, described_class::DEMO_TEXT)
    expect(PDF::Reader.new(StringIO.new(bytes)).pages.first.runs(merge: false).select { |run| run.font_size > 30 }).to be_empty
    expect(generator.filename).to eq("transmittal-TR-2026-0001.pdf")
    expect(transmittal.organization.demo?).to be(false)
  end

  it "marks every page of a demo organization's transmittal with a DEMO watermark and the demo footer" do
    demo = create(:organization, name: "Demo Practice", demo: true)
    _, generator = build_transmittal(demo)
    bytes = TenantScope.with_tax_staff(demo.id) { generator.generate }

    expect(generator.demo?).to be(true)
    pages = PDF::Reader.new(StringIO.new(bytes)).pages
    expect(pages).to all(satisfy { |page| page.text.include?(described_class::DEMO_TEXT) })
    # The watermark: large rotated glyphs spelling DEMO across the page.
    watermarks = pages.map { |page| page.runs(merge: false).select { |run| run.font_size > 30 }.map(&:text).join }
    expect(watermarks).to all(eq("DEMO"))
  end

  it "keeps a single-page transmittal on one page with the longest allowed footer text" do
    _, generator = build_transmittal(organization)
    settings = TenantScope.with_tax_staff(organization.id) do
      TaxPracticeSetting.for_organization(organization).sole.tap { |setting| setting.update!(pdf_footer_text: ("Footer " * 42) + "Footer") }
    end
    expect(settings.pdf_footer_text.length).to eq(TaxPracticeSetting::MAX_FOOTER_LENGTH)
    bytes = TenantScope.with_tax_staff(organization.id) do
      described_class.new(generator.transmittal, organization: organization, settings: settings).generate
    end

    expect(PDF::Reader.new(StringIO.new(bytes)).page_count).to eq(1)
  end

  it "keeps the file name free of path, quote and line-break characters" do
    _, generator = build_transmittal(organization)
    allow(generator.transmittal).to receive(:transmittal_number).and_return("../x\"\r\n.pdf")
    expect(generator.filename).to eq("transmittal-._x___.pdf.pdf")
    expect(generator.filename).not_to match(%r{[/\\"\r\n]})
  end
end
