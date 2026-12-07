# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe GeneralTransmittalPdfGenerator do
  let(:transmittal) { create(:general_transmittal, :with_item, title: "Q2 Returns") }

  subject(:generator) { described_class.new(transmittal) }

  it "returns a valid PDF" do
    pdf = generator.generate

    expect(pdf).to start_with("%PDF")
    expect(pdf.bytesize).to be > 1_000
  end

  it "renders transmittal item details" do
    text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

    expect(text).to include("Q2 Returns")
    expect(text).to include("Quarterly return check")
    expect(text).to include("Guam DRT")
    expect(text).to include("5001")
  end

  it "excludes unchecked rows and labels calculated obligations as calculations, not payments" do
    transmittal.items.first.update!(included: false)
    transmittal.items.create!(
      item_type: "tax_obligation",
      title: "Guam income tax withholding",
      amount: 75.00,
      position: 1,
      included: true
    )

    text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

    expect(text).not_to include("Quarterly return check")
    expect(text).to include("Guam income tax withholding")
    expect(text).to include("Calculated obligation")
    expect(text).to include("not payment evidence")
  end

  # #978 moved the layout into the shared TransmittalPdfLayout; Payroll's
  # page keeps its own footer, demo line and no watermark.
  it "keeps the Payroll footer and the company demo line on the shared layout, without a watermark" do
    text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")
    expect(text).to include("Prepared by Cornerstone Tax Services for #{transmittal.company.name}",
      "Cornerstone Payroll · unified-transmittal-v1 · Page 1", "Total listed amount", "$250.00")
    expect(text).not_to include(DemoPdfFooter::TEXT)

    allow(transmittal.company).to receive(:demo?).and_return(true)
    pages = PDF::Reader.new(StringIO.new(described_class.new(transmittal).generate)).pages
    expect(pages.map(&:text)).to all(include(DemoPdfFooter::TEXT))
    expect(pages.flat_map { |page| page.runs(merge: false) }.select { |run| run.font_size > 30 }).to be_empty
  end
end
