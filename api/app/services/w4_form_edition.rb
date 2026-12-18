# frozen_string_literal: true

# Final IRS Form W-4 editions payroll accepts, one entry per form year. Adding
# a year is a reviewed change made with the annual tax update; draft IRS forms
# are never listed. The official template, its field map and the verbatim
# form text join each entry with the PDF renderer (digital W-4 slice W4-3).
class W4FormEdition
  FIELDS_2026 = {
    first_names: [ 94.6, 683.968, 272.85, 697.969 ],
    last_name: [ 274.6, 683.968, 474.45, 697.969 ],
    address: [ 94.6, 659.967, 474.45, 673.968 ],
    locality: [ 94.6, 635.966, 474.45, 649.967 ],
    ssn: [ 476.2, 683.968, 576, 697.969 ],
    single: [ 115.2, 625.97, 123.2, 633.97 ],
    married: [ 115.2, 613.968, 123.2, 621.968 ],
    head_of_household: [ 115.2, 602.219, 123.2, 610.219 ],
    multiple_jobs: [ 564, 379.968, 572, 387.968 ],
    step3_children_credit: [ 417.6, 299.97, 481.65, 311.969 ],
    step3_other_dependents_credit: [ 417.6, 287.968, 481.65, 299.967 ],
    w4_dependent_credit: [ 511.2, 263.97, 576, 275.969 ],
    w4_step4a_other_income: [ 511.2, 227.97, 576, 239.969 ],
    w4_step4b_deductions: [ 511.2, 191.97, 576, 203.969 ],
    additional_withholding: [ 511.2, 173.97, 576, 185.969 ],
    exempt: [ 564, 129.468, 572, 137.468 ],
    nra_notation: [ 420, 158, 576, 171 ],
    signature: [ 100, 93, 438, 106 ],
    signed_on: [ 460, 93, 575, 106 ],
    employer: [ 94.6, 35.968, 388.05, 65.969 ],
    hire_date: [ 389.8, 35.968, 467.25, 47.969 ],
    ein: [ 469, 35.968, 576, 47.969 ]
  }.transform_values(&:freeze).freeze

  # IRS widget rectangles are in PDF points. Step 5 uses the printed signature and date rules.
  FIELDS_2027 = {
    first_names: [ 94.6, 683.968, 272.85, 697.969 ],
    last_name: [ 274.6, 683.968, 474.45, 697.969 ],
    address: [ 94.6, 659.967, 474.45, 673.968 ],
    locality: [ 94.6, 635.966, 474.45, 649.967 ],
    ssn: [ 476.2, 683.968, 576, 697.969 ],
    single: [ 115.2, 625.97, 123.2, 633.97 ],
    married: [ 115.2, 613.968, 123.2, 621.968 ],
    head_of_household: [ 115.2, 602.219, 123.2, 610.219 ],
    multiple_jobs: [ 564, 379.968, 572, 387.968 ],
    step3_children_credit: [ 417.6, 299.97, 481.65, 311.969 ],
    step3_other_dependents_credit: [ 417.6, 287.968, 481.65, 299.967 ],
    w4_dependent_credit: [ 511.2, 263.97, 576, 275.969 ],
    w4_step4a_other_income: [ 511.2, 227.97, 576, 239.969 ],
    w4_step4b_deductions: [ 511.2, 191.97, 576, 203.969 ],
    additional_withholding: [ 511.2, 173.97, 576, 185.969 ],
    exempt: [ 564, 129.468, 572, 137.468 ],
    nra_notation: [ 420, 158, 576, 171 ],
    signature: [ 100.8, 92, 446.4, 106 ],
    signed_on: [ 460.8, 92, 576, 106 ],
    employer: [ 94.6, 35.968, 388.05, 65.969 ],
    hire_date: [ 389.8, 35.968, 467.25, 47.969 ],
    ein: [ 469, 35.968, 576, 47.969 ]
  }.transform_values(&:freeze).freeze

  Edition = Data.define(:year, :available_on, :paper_available_on, :exempt_renewal_deadline, :step3_child_amount,
    :page_count, :source_url, :template_sha256, :field_map, :jurat, :employee_text) do
    def initialize(year:, available_on:, exempt_renewal_deadline:, step3_child_amount:, page_count:, source_url:,
                   paper_available_on: available_on, template_sha256: nil, field_map: nil, jurat: nil, employee_text: nil)
      super
    end

    def template_path
      Rails.root.join("lib/assets/irs_form_w4_#{year}.pdf")
    end

    # An exempt claim on this edition covers wages paid through the deadline.
    def exemption_expired_on?(date)
      date.to_date > exempt_renewal_deadline
    end
  end

  # IRS draft posted July 7, 2026. The five-page template omits the draft cover sheet.
  # Register this entry only after replacing and verifying the PDF and employee text.
  EDITION_2027 = Edition.new(
    year: 2027,
    available_on: Date.new(2027, 1, 1),
    paper_available_on: Date.new(2026, 12, 1),
    exempt_renewal_deadline: Date.new(2028, 2, 15),
    step3_child_amount: BigDecimal("2300"), # Rev. Proc. 2026-35 § 3.05; the draft prints $X,XXX.
    page_count: 5,
    source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf",
    template_sha256: "653d38919734a4c76be3e061c6361abacb21ee2aade26948ab41ec089008e668",
    field_map: FIELDS_2027,
    employee_text: JSON.parse(File.read(Rails.root.join("lib/assets/irs_form_w4_2027_text.json")), freeze: true),
    jurat: "Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete."
  )

  EDITIONS = {
    # Form W-4 (2026): "claim exemption … for 2026 … by February 16, 2027"
    # (Feb 15, 2027 is Washington's Birthday). DRT confirms the Guam date.
    2026 => Edition.new(
      year: 2026,
      # Offered for the 2026 Guam year; earlier years aren't signed in the app.
      available_on: Date.new(2026, 1, 1),
      exempt_renewal_deadline: Date.new(2027, 2, 16),
      step3_child_amount: BigDecimal("2200"),
      page_count: 5,
      source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf",
      template_sha256: "92444d8856ce55d9e25dca8b6d1420634fc68b11e1ab1f760916ea29ddd312b2",
      field_map: FIELDS_2026,
      employee_text: JSON.parse(File.read(Rails.root.join("lib/assets/irs_form_w4_2026_text.json")), freeze: true),
      jurat: "Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete."
    )
    # Add 2027 => EDITION_2027 after the final IRS form is verified.
  }.freeze

  def self.for(year)
    EDITIONS[year.to_i]
  end

  def self.fetch(year)
    self.for(year) || raise(KeyError, "No final Form W-4 edition is recorded for #{year}")
  end

  def self.years
    EDITIONS.keys.sort
  end

  # The editions an employee may sign on a date: the current Guam year's
  # form, and next year's once its final edition is recorded and available.
  def self.offered_on(date = PayrollBusinessClock.today)
    date = date.to_date
    EDITIONS.values.select { |edition| edition.year.in?([ date.year, date.year + 1 ]) && edition.available_on <= date }
      .sort_by(&:year)
  end
end
