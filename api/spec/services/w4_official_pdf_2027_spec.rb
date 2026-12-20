# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe W4OfficialPdf do
  let(:entries) do
    {
      "first_name" => "Avery", "middle_initial" => "Q", "last_name" => "Sample",
      "address_line1" => "100 Example Way", "city" => "Hagåtña", "state" => "GU", "zip" => "96910",
      "ssn_last4" => "4321", "filing_status" => "married", "w4_step2_multiple_jobs" => true,
      "step3_children_credit" => "4600", "step3_other_dependents_credit" => "500", "w4_dependent_credit" => "5100",
      "w4_step4a_other_income" => "1200", "w4_step4b_deductions" => "3400", "additional_withholding" => "25"
    }
  end

  def runs_for(pdf)
    PDF::Reader.new(StringIO.new(pdf)).pages.first.runs(merge: true)
  end

  # Each drawn value must start inside its field: the text's origin falls within
  # the rectangle the 2027 form gives the field (x0, y0, x1, y1).
  def expect_inside(runs, text, rect)
    run = runs.find { |candidate| candidate.text.include?(text) }
    expect(run).to be_present, "#{text.inspect} was not drawn"
    x0, y0, x1, y1 = rect
    expect(run.x).to be_between(x0 - 1, x1), "#{text.inspect} x=#{run.x} outside #{rect}"
    expect(run.y).to be_between(y0 - 1, y1), "#{text.inspect} y=#{run.y} outside #{rect}"
  end

  it "fills the 2027 form's Step 1–4 boxes, signature and date where the 2027 form puts them" do
    fields = W4FormEdition::FIELDS_2027
    pdf = described_class.new(form_year: 2027, entries: entries, signed_on: Date.new(2027, 1, 4), typed_name: "Avery Q Sample").generate
    reader = PDF::Reader.new(StringIO.new(pdf))
    runs = runs_for(pdf)

    expect(reader.page_count).to eq(8)
    expect(reader.pages.map { |page| page.attributes[:Annots] }).to all(be_nil)
    expect(reader.pages.first.text).to include("Created 12/17/26", "by $2,300")
    expect_inside(runs, "Avery Q", fields[:first_names])
    expect_inside(runs, "Sample", fields[:last_name])
    expect_inside(runs, "100 Example Way", fields[:address])
    expect_inside(runs, "***-**-4321", fields[:ssn])
    expect_inside(runs, "4600.00", fields[:step3_children_credit])
    expect_inside(runs, "500.00", fields[:step3_other_dependents_credit])
    expect_inside(runs, "5100.00", fields[:w4_dependent_credit])
    expect_inside(runs, "1200.00", fields[:w4_step4a_other_income])
    expect_inside(runs, "3400.00", fields[:w4_step4b_deductions])
    expect_inside(runs, "25.00", fields[:additional_withholding])
    expect_inside(runs, "Avery Q Sample", fields[:signature])
    expect_inside(runs, "01/04/2027", fields[:signed_on])
  end

  it "moves the Step 2(c) and Step 3 boxes off their 2026 positions" do
    fields_2026 = W4FormEdition::FIELDS_2026
    fields_2027 = W4FormEdition::FIELDS_2027
    expect(fields_2027[:multiple_jobs]).not_to eq(fields_2026[:multiple_jobs])
    expect(fields_2027[:step3_children_credit][1]).to be > fields_2026[:step3_children_credit][1]
    expect(fields_2027.slice(:single, :married, :head_of_household, :exempt, :signature, :signed_on))
      .to eq(fields_2026.slice(:single, :married, :head_of_household, :exempt, :signature, :signed_on))
  end

  it "prints only the exempt mark and identity on a 2027 exempt claim" do
    exempt = entries.merge("withholding_exempt" => true)
    text = PDF::Reader.new(StringIO.new(
      described_class.new(form_year: 2027, entries: exempt, signed_on: Date.new(2027, 1, 4), typed_name: "Avery Q Sample").generate
    )).pages.first.text
    expect(text).to include("I claim exemption from withholding for 2027", "Avery Q Sample")
    expect(text).not_to include("5100.00", "1200.00")
  end
end
