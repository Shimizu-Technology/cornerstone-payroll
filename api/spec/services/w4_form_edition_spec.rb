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

  it "keeps the draft candidate out of the runtime registry and paper edition options" do
    expect(described_class.for(2027)).to be_nil
    expect { described_class.fetch(2027) }.to raise_error(KeyError)
    expect(described_class.offered_on(Date.new(2026, 12, 2)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 4))).to be_empty
    expect(W4PaperEntryService.editions_payload(as_of: Date.new(2027, 1, 4)).pluck(:year)).to eq([ 2026 ])
  end

  it "offers the registered 2027 edition on paper in December and electronically from January 1" do
    register_2027_w4_edition!
    expect(W4PaperEntryService.editions_payload(as_of: Date.new(2026, 11, 30)).pluck(:year)).to eq([ 2026 ])
    december_editions = W4PaperEntryService.editions_payload(as_of: Date.new(2026, 12, 1))
    expect(december_editions.pluck(:year)).to eq([ 2026, 2027 ])
    expect(december_editions.last).to include(available_on: "2026-12-01", step3_child_amount: 2_300)
    expect(described_class.offered_on(Date.new(2026, 12, 31)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 1)).map(&:year)).to eq([ 2027 ])
    editions = W4PaperEntryService.editions_payload(as_of: Date.new(2027, 1, 1))
    expect(editions.pluck(:year)).to eq([ 2026, 2027 ])
    expect(editions.last).to include(step3_child_amount: 2_300, exempt_renewal_deadline: "2028-02-15")
  end

  it "keeps draft PDF marks and unresolved amounts out of every registered edition" do
    described_class.years.each do |year|
      edition = described_class.fetch(year)
      pdf = PDF::Reader.new(edition.template_path.to_s)
      pdf.pages.each do |page|
        # Final IRS forms also carry a "Created" date stamp, so it doesn't mark a draft.
        expect(page.text).not_to match(/USE ONLY DRAFT|DO NOT FILE/)
        expect(page.text).not_to match(/\$X[X,]*/)
      end
      expect(edition.employee_text.to_json).not_to match(/\$X[X,]*/)
      # Step 3(a) in the form's own text must match the amount the app validates against.
      child_amount = "$#{edition.step3_child_amount.to_i.to_fs(:delimited)}"
      expect(edition.employee_text.dig("credits", "step3_children_credit")).to end_with(child_amount)
      expect(pdf.pages.first.text.squish).to include(child_amount)
      expect(edition.employee_text.fetch("tables").flat_map { |table| table.fetch("rows") }
        .flat_map { |row| row.fetch("values") }).to all(be_a(Integer))
    end
  end

  it "binds the 2027 employee text and metadata to the measured PDF" do
    edition = register_2027_w4_edition!
    pages = PDF::Reader.new(edition.template_path.to_s).pages
    expect(edition).to have_attributes(year: 2027, available_on: Date.new(2027, 1, 1),
      exempt_renewal_deadline: Date.new(2028, 2, 15), step3_child_amount: 2_300, page_count: pages.size)
    expect(Digest::SHA256.file(edition.template_path).hexdigest).to eq(edition.template_sha256)
    expect(edition.employee_text).to be_frozen

    copy = edition.employee_text
    expect(text_in_box(pages.first, [ 94, 110, 576, 125 ])).to eq(edition.jurat)
    expect(text_in_box(pages.first, [ 100, 128, 560, 145 ]).squish).to include(copy.fetch("exempt"))
    left_instructions = text_in_box(pages[1], [ 35, 31, 305, 746 ]).squish
    right_instructions = text_in_box(pages[1], [ 315, 31, 576, 746 ]).squish
    exemption = copy.fetch("instructions").find { |paragraph| paragraph.start_with?("Exemption from withholding.") }
    step3 = copy.fetch("instructions").find { |paragraph| paragraph.start_with?("Step 3.") }
    expect(left_instructions).to include(exemption)
    expect(right_instructions).to include(step3)
    expect(exemption).to include("February 15, 2028")
    expect(text_in_box(pages.first, [ 120, 299, 395, 330 ]).gsub(/(?: \.)+/, "").squish)
      .to include(copy.fetch("credits").fetch("step3_children_credit"))
    expect(pages[2].text.squish).to include(copy.fetch("jobs_worksheet").fetch("title"))
    expect(pages[3].text.squish).to include(copy.fetch("deductions_worksheet").fetch("title"))
    state_and_local_taxes = copy.fetch("deductions_worksheet").fetch("lines").find { |line| line.fetch("line") == "6b" }
    expect(pdf_rows(pages[3]).join(" ").squish).to include(state_and_local_taxes.fetch("text"))
    expect(copy.fetch("tables").map { |table| table.fetch("rows").length }).to eq([ 15, 14, 14 ])
  end

  it "prints 2027 entries inside the measured first-page fields and retains the IRS instructions" do
    edition = register_2027_w4_edition!
    source = PDF::Reader.new(edition.template_path.to_s)
    source_page = source.pages.first
    widget_rects = source_page.objects.deref(source_page.attributes.fetch(:Annots)).filter_map do |ref|
      widget = source_page.objects.deref(ref)
      widget.fetch(:Rect) if widget[:Subtype] == :Widget
    end
    widget_fields = %i[first_names last_name address locality ssn single married head_of_household multiple_jobs
      step3_children_credit step3_other_dependents_credit w4_dependent_credit w4_step4a_other_income
      w4_step4b_deductions additional_withholding exempt employer hire_date ein]
    expect(edition.field_map.values_at(*widget_fields)).to eq(widget_rects)

    entries = {
      first_name: "Avery", middle_initial: "J", last_name: "Sample", address_line1: "46 Example Lane",
      city: "Dededo", state: "GU", zip: "96929", ssn_last4: "0717",
      filing_status: "single", w4_step2_multiple_jobs: true, step3_children_credit: "2300",
      step3_other_dependents_credit: "500", w4_dependent_credit: "2800", w4_step4a_other_income: "321",
      w4_step4b_deductions: "432", additional_withholding: "54", nonresident_alien: true, nra_notation: true
    }
    bytes = W4OfficialPdf.new(form_year: edition.year, entries: entries, signed_on: Date.new(2027, 1, 1),
      typed_name: "Avery J Sample").generate
    pdf = PDF::Reader.new(StringIO.new(bytes))

    expect(pdf.page_count).to eq(5)
    expect(pdf.pages.map { |page| page.attributes[:Annots] }).to all(be_nil)
    expect(pdf.pages.first.text).to match(/Form\s*W-4\s+\(2027\)/)
    expect(pdf.pages.drop(1).map(&:text)).to eq(source.pages.drop(1).map(&:text))
    {
      first_names: "Avery J", last_name: "Sample", address: "46 Example Lane", locality: "Dededo, GU 96929",
      ssn: "***-**-0717", single: "X", multiple_jobs: "X", step3_children_credit: "2300.00",
      step3_other_dependents_credit: "500.00", w4_dependent_credit: "2800.00", w4_step4a_other_income: "321.00",
      w4_step4b_deductions: "432.00", additional_withholding: "54.00", nra_notation: "Nonresident Alien",
      signature: "Avery J Sample", signed_on: "01/01/2027"
    }.each do |field, expected|
      expect(text_in_box(pdf.pages.first, edition.field_map.fetch(field)).squish).to eq(expected), "Incorrect PDF entry for #{field}"
    end
  end
end
