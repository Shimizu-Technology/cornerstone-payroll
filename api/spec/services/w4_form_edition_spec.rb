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

    pdf_form = PdfText.text(pages.first).sub(/^Exempt from +/, "").sub(/^withholding$\n/, "").sub(/^Claim +/, "").squish
    pdf_form = pdf_form.sub("Step 3: married filing jointly", "married filing jointly")
    copy = edition.employee_text
    expect(pdf_form).to include(*copy.fetch("filing").fetch("options").values, edition.jurat, copy.fetch("exempt"))
    expect(pdf_form).to include(copy.fetch("jobs").fetch("b"), copy.fetch("credits").fetch("intro"))
    expect(PdfText.text(pages[2]).squish).to include(copy.fetch("jobs_worksheet").fetch("title"))
    expect(PdfText.text(pages[3]).squish).to include(copy.fetch("deductions_worksheet").fetch("title"))
    expect(copy.fetch("tables").map { |table| table.fetch("rows").length }).to eq([ 15, 14, 14 ])
  end

  it "matches every Deductions Worksheet line to the PDF without amount-column markers or leaders" do
    edition = described_class.fetch(2026)
    pdf = PdfText.text(PDF::Reader.new(edition.template_path.to_s).pages[3]).split("Privacy Act and Paperwork Reduction Act Notice.").first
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

  it "offers the final 2027 edition on paper from the IRS release date and electronically from January 1" do
    expect(described_class.years).to eq([ 2026, 2027 ])
    expect(described_class.for(2028)).to be_nil
    expect { described_class.fetch(2028) }.to raise_error(KeyError)

    expect(W4PaperEntryService.editions_payload(as_of: Date.new(2026, 12, 18)).pluck(:year)).to eq([ 2026 ])
    december_editions = W4PaperEntryService.editions_payload(as_of: Date.new(2026, 12, 19))
    expect(december_editions.pluck(:year)).to eq([ 2026, 2027 ])
    expect(december_editions.last).to include(available_on: "2026-12-19", step3_child_amount: 2_300)

    expect(described_class.offered_on(Date.new(2026, 12, 19)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2026, 12, 31)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 1)).map(&:year)).to eq([ 2027 ])
    expect(described_class.offered_on(Date.new(2027, 12, 31)).map(&:year)).to eq([ 2027 ])
    expect(described_class.offered_on(Date.new(2028, 1, 3))).to be_empty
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
        expect(PdfText.text(page)).not_to match(/USE ONLY DRAFT|DO NOT FILE/)
        expect(PdfText.text(page)).not_to match(/\$X[X,]*/)
      end
      expect(edition.employee_text.to_json).not_to match(/\$X[X,]*/)
      # Step 3(a) in the form's own text must match the amount the app validates against.
      child_amount = "$#{edition.step3_child_amount.to_i.to_fs(:delimited)}"
      expect(edition.employee_text.dig("credits", "step3_children_credit")).to end_with(child_amount)
      expect(PdfText.text(pdf.pages.first).squish).to include(child_amount)
      expect(edition.employee_text.fetch("tables").flat_map { |table| table.fetch("rows") }
        .flat_map { |row| row.fetch("values") }).to all(be_a(Integer))
    end
  end

  describe "2027 edition" do
    let(:edition) { described_class.fetch(2027) }
    let(:pages) { PDF::Reader.new(edition.template_path.to_s).pages }

    # The 2027 form prints in columns, so text is read column by column, line by
    # line, then unwrapped. Leader dots and the amount-column markers ("3(a) $",
    # "1a $", "16 $") are print-only and are dropped, as in the electronic copy,
    # as are the caution glyphs and page 1's short left-margin step labels.
    def reading_text(page, columns: [ 0..612 ], above: nil, below: nil, margin_labels: false)
      runs = PdfText.runs(page).select { |run| (above.nil? || run.y > above) && (below.nil? || run.y < below) }
        .reject { |run| run.text.in?(%w[! ▲ CAUTION]) || (margin_labels && run.x < 90 && run.text.length < 20) }
      lines = columns.flat_map do |range|
        runs.select { |run| range.cover?(run.x) }.group_by { |run| run.y.round }.sort_by { |y, _| -y }
          .map { |_, row| row.sort_by(&:x).map(&:text).join(" ").squish }
      end
      lines.filter_map do |line|
        line = line.gsub(/(?: \.){2,}/, " ¶").sub(/ +¶(?: +(?:\d+[a-m]?|\d\([a-c]\)))?(?: +\$)*\z/, "")
          .sub(/ +(?:\d+[a-m]?|\d\([a-c]\))(?: +\$)+\z/, "").delete("¶").squish
        line unless line.match?(/\A(?:\d+[a-m]?|\d\([a-c]\))?(?: *\$)*\z|\A[{}]\z/)
      end.reduce("") { |text, line| text.end_with?("-") ? text + line : "#{text} #{line}" }.squish
    end

    def y_of(page, text)
      PdfText.runs(page).find { |run| run.text.include?(text) }.y
    end

    it "records the final form: Feb 15, 2028 exempt renewal, $2,300 per child, eight pages" do
      expect(edition).to have_attributes(
        available_on: Date.new(2027, 1, 1), paper_available_on: Date.new(2026, 12, 19), exempt_renewal_deadline: Date.new(2028, 2, 15),
        step3_child_amount: 2_300, page_count: 8, source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf",
        template_sha256: "46313fcddfb5c3f0d842c79f9a511e1aa61f5c561f02f7f29ed8e55aa43c269f",
        field_map: described_class::FIELDS_2027, jurat: described_class.fetch(2026).jurat)
      expect(edition.exempt_renewal_deadline).to be_tuesday
      expect(edition.exemption_expired_on?(Date.new(2028, 2, 15))).to be(false)
      expect(edition.exemption_expired_on?(Date.new(2028, 2, 16))).to be(true)
    end

    it "is the registered final PDF, not a draft" do
      expect(Digest::SHA256.file(edition.template_path).hexdigest).to eq(edition.template_sha256)
      expect(pages.size).to eq(edition.page_count)
      first = PdfText.text(pages.first).squish
      expect(first).to include("Form W-4 (2027) Created 12/17/26", "Cat. No. 10220Q", "OMB No. 1545-0074")
      expect(first).not_to match(/draft/i)
      expect(PdfText.text(pages[1]).squish).to eq("This page has been intentionally left blank.")
      expect(PdfText.text(pages[2])).to include("You will need to\nsubmit a new Form W-4 by February 15, 2028.").or include("submit a new Form W-4 by February 15, 2028.")
    end

    it "matches the field map to the form's own widget rectangles" do
      reader = PDF::Reader.new(edition.template_path.to_s)
      rects = Array(reader.objects.deref(reader.pages.first.attributes[:Annots])).filter_map do |ref|
        widget = reader.objects.deref(ref)
        reader.objects.deref(widget[:Rect]).map { |value| value.round(3) } if widget[:Subtype] == :Widget
      end
      fields = described_class::FIELDS_2027.except(:signature, :signed_on, :nra_notation)
      expect(rects).to match_array(fields.values.map { |rect| rect.map { |value| value.to_f.round(3) } })
    end

    it "binds every first-page string verbatim to the PDF, with the 2027 Step 3 and 4(a) wording" do
      copy = edition.employee_text
      expect(copy.keys).to eq(described_class.fetch(2026).employee_text.keys.insert(-4, "credits_worksheet"))
      pdf_form = reading_text(pages.first, margin_labels: true)
      strings = [ *copy.fetch("filing").fetch("options").values, copy.dig("filing", "caution"), copy.dig("filing", "tip"),
        copy.dig("filing", "skip"), *copy.fetch("jobs").values_at("intro", "a", "b", "end"), *copy.fetch("credits").values,
        *copy.fetch("adjustments").values, copy.fetch("exempt"), edition.jurat ]
      strings.each { |text| expect(pdf_form).to include(text) }
      expect(copy.dig("credits", "step3_children_credit")).to eq("(a) Multiply the number of qualifying children under age 17 by $2,300")
      expect(copy.dig("credits", "w4_dependent_credit")).to eq(
        "If you do not expect to claim any other credits, add the amounts from Steps 3(a) and 3(b) and enter the total here. " \
        "Otherwise, use the Credits Worksheet on pages 5 and 6")
      expect(copy.dig("adjustments", "w4_step4a_other_income")).to include(
        "enter the total expected amount of other income here. This may include self-employment, interest, dividends, and retirement income")
      expect(copy.dig("adjustments", "w4_step4b_deductions")).to include("Deductions Worksheet on page 7")
      expect(copy.fetch("exempt")).to eq(
        "I claim exemption from withholding for 2027, and I certify that I meet both of the conditions for exemption for 2027. " \
        "See Exemption from withholding on page 3. I understand I will need to submit a new Form W-4 for 2028")
    end

    it "keeps instructions, worksheets, privacy and tables verbatim on their pages" do
      copy = edition.employee_text
      split = 300
      title_y = y_of(pages[3], "Multiple Jobs Worksheet (Keep")
      instructions = [ reading_text(pages[2], columns: [ 0...split, split..612 ], below: y_of(pages[2], "Keep for your records") - 1),
        reading_text(pages[3], columns: [ 0...split, split..612 ], above: title_y, below: y_of(pages[3], "Form W-4 (2027)") - 1) ]
        .join(" ").sub("Specific Instructions (continued) ", "")
      (copy.fetch("instructions") - [ "CAUTION" ]).each { |paragraph| expect(instructions).to include(paragraph) }
      expect(copy.fetch("instructions")).to include(a_string_ending_with("submit a new Form W-4 by February 15, 2028."),
        a_string_including("use the Credits Worksheet on pages 5 and 6. Enter in Step 3 the amount from the Credits Worksheet, line 16."))

      privacy_y = y_of(pages[6], "Privacy Act and Paperwork")
      { "jobs_worksheet" => [ [ pages[3], { below: title_y + 1 } ] ],
        "credits_worksheet" => [ [ pages[4], {} ], [ pages[5], {} ] ],
        "deductions_worksheet" => [ [ pages[6], { above: privacy_y + 1 } ] ] }.each do |key, parts|
        worksheet = copy.fetch(key)
        prose = parts.map { |page, bounds| reading_text(page, **bounds) }.join(" ")
        expect(prose).to include(worksheet.fetch("title"), *worksheet.fetch("instructions"))
        worksheet.fetch("lines").each do |line|
          line.fetch("text").split("\n").each do |part|
            expect(prose).to include(part), "#{key} line #{line['line']} differs from the PDF: #{part.inspect}"
          end
        end
      end
      expect(copy.dig("credits_worksheet", "lines").pluck("line").last).to eq("16")
      expect(copy.dig("deductions_worksheet", "lines").find { |line| line["line"] == "9" }.fetch("text").count("•")).to eq(4)
      expect(copy.dig("jobs_worksheet", "lines").first.fetch("text")).to include("table on page 8")

      privacy = reading_text(pages[6], columns: [ 0...306, 306..612 ], below: privacy_y + 1)
      copy.fetch("privacy").each { |paragraph| expect(privacy).to include(paragraph) }
      expect(copy.fetch("privacy").size).to eq(4)
      expect(copy.fetch("tables").map { |table| table.fetch("rows").length }).to eq([ 15, 14, 14 ])
      expect(copy.dig("tables", 0, "rows", 0)).to eq("range" => "$0 - 9,999", "values" => [ 0, 0, 380, 850, 850, 1010, 1020, 1020, 1020, 1020, 1020, 1020 ])
    end
  end

  it "prints 2027 entries inside the measured first-page fields and retains the IRS instructions" do
    edition = W4FormEdition.fetch(2027)
    source = PDF::Reader.new(edition.template_path.to_s)
    source_page = source.pages.first
    widget_rects = source_page.objects.deref(source_page.attributes.fetch(:Annots)).filter_map do |ref|
      widget = source_page.objects.deref(ref)
      widget.fetch(:Rect) if widget[:Subtype] == :Widget
    end
    widget_fields = %i[first_names last_name address locality ssn single married head_of_household multiple_jobs
      step3_children_credit step3_other_dependents_credit w4_dependent_credit w4_step4a_other_income
      w4_step4b_deductions additional_withholding exempt employer hire_date ein]
    expect(edition.field_map.values_at(*widget_fields).map { |rect| rect.map { |value| value.to_f.round(3) } })
      .to eq(widget_rects.map { |rect| rect.map { |value| value.round(3) } })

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

    expect(pdf.page_count).to eq(8)
    expect(pdf.pages.map { |page| page.attributes[:Annots] }).to all(be_nil)
    expect(PdfText.text(pdf.pages.first)).to match(/Form\s*W-4\s+\(2027\)/)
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
