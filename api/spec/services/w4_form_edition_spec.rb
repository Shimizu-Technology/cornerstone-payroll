# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe W4FormEdition do
  it "records the 2026 final form with its Feb 16, 2027 exempt renewal deadline" do
    edition = described_class.fetch(2026)

    expect(edition).to have_attributes(exempt_renewal_deadline: Date.new(2027, 2, 16), step3_child_amount: 2_200, page_count: 5)
    expect(edition.exemption_expired_on?(Date.new(2027, 2, 16))).to be(false)
    expect(edition.exemption_expired_on?(Date.new(2027, 2, 17))).to be(true)
  end

  it "binds the electronic wording and worksheets to the registered final PDF" do
    edition = described_class.fetch(2026)
    pages = PDF::Reader.new(edition.template_path.to_s).pages
    expect(Digest::SHA256.file(edition.template_path).hexdigest).to eq(edition.template_sha256)
    expect(edition.employee_text).to be_frozen

    pdf_form = pages.first.text.sub(/^Exempt from +/, "").sub(/^withholding$\n/, "").sub(/^Claim +/, "").squish
    pdf_form = pdf_form.sub("Step 3: married filing jointly", "married filing jointly")
    copy = edition.employee_text
    expect(pdf_form).to include(*copy.fetch("filing").fetch("options").values, edition.jurat, copy.fetch("exempt"))
    expect(pdf_form).to include(copy.fetch("jobs").fetch("b"), copy.fetch("credits").fetch("intro"))
    expect(pages[2].text.squish).to include(copy.fetch("jobs_worksheet").fetch("title"))
    expect(pages[3].text.squish).to include(copy.fetch("deductions_worksheet").fetch("title"))
    expect(copy.fetch("deductions_worksheet").fetch("lines").pluck("line")).to include(*("1".."15").to_a)
    expect(copy.fetch("tables").map { |table| table.fetch("rows").length }).to eq([ 15, 14, 14 ])
  end

  it "lists only final editions and offers next year's only once it's recorded" do
    expect(described_class.for(2027)).to be_nil
    expect { described_class.fetch(2027) }.to raise_error(KeyError)
    expect(described_class.offered_on(Date.new(2026, 12, 2)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 4))).to be_empty
  end
end
