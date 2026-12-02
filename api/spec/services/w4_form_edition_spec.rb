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
    expect(copy.fetch("tables").map { |table| table.fetch("rows").length }).to eq([ 15, 14, 14 ])
  end

  it "matches every Deductions Worksheet line to the PDF without amount-column markers or leaders" do
    edition = described_class.fetch(2026)
    pdf = PDF::Reader.new(edition.template_path.to_s).pages[3].text.split("Privacy Act and Paperwork Reduction Act Notice.").first
    prose = pdf.gsub(/(?: +\.)+ +(?=\d+[a-e]? +\$)/, " ").gsub(/\b\d+[a-e]? +\$(?!\d)/, "").squish
    expected_lines = %w[1 1a 1b 1c 2 3 3a 3b 4 5 6 6a 6b 6c 6d 6e 7 8 8a 8b 9 10 11 12 13 14 15]
    lines = edition.employee_text.fetch("deductions_worksheet").fetch("lines")
    expect(lines.pluck("line")).to eq(expected_lines)
    lines.each do |line|
      label, copy = line.values_at("line", "text")
      expect(copy).not_to match(/\b\d+[a-e]?\s+\$(?!\d)| \.\z/), "Line #{label} contains a print-only marker: #{copy.inspect}"
      if %w[9 11].include?(label)
        from, to = label == "9" ? [ "Skip line 9", "If line 9 is greater" ] : [ "Standard deduction.", "Cash gifts to charities." ]
        pdf_bullets = pdf.split(from, 2).last.split(to, 2).first.lines.filter_map do |row|
          row.split(/ {2,}/).find { |column| column.start_with?("• ") }&.strip
        end
        heading = label == "9" ? "Enter:" : "Standard deduction.\nEnter:"
        expect(pdf_bullets.size).to eq(3)
        expect(copy).to eq(([ heading ] + pdf_bullets).join("\n"))
      else
        expect(prose).to include(copy.squish), "Line #{label} differs from the PDF: #{copy.inspect}"
      end
    end
    expect(lines.find { |line| line["line"] == "9" }.fetch("text")).to include("$768,700")
  end

  it "keeps instructions and privacy paragraphs intact" do
    copy = described_class.fetch(2026).employee_text
    expect(copy.fetch("instructions")).to include(
      a_string_including("and 5. Do not complete any other steps."),
      a_string_starting_with("Step 2. Use this step"),
      a_string_including("enter the total amount in Step 3. Including these credits"),
      a_string_including("Multiple Jobs Worksheet, line 4. Entering an amount"))
    expect(copy.fetch("instructions").join("\n")).to include("\nCAUTION\nMultiple jobs.")
    expect(copy.fetch("privacy")).to include(
      a_string_including("District of Columbia, and U.S. commonwealths and territories for use in administering their tax laws"),
      a_string_including("will vary depending on individual circumstances."))
  end

  it "lists only final editions and offers next year's only once it's recorded" do
    expect(described_class.for(2027)).to be_nil
    expect { described_class.fetch(2027) }.to raise_error(KeyError)
    expect(described_class.offered_on(Date.new(2026, 12, 2)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 4))).to be_empty
  end
end
