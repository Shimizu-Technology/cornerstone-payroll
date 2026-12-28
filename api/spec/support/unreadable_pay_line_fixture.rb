# frozen_string_literal: true

# A real pay line whose details the client pay run page can't show: its
# employer health field matches two saved employer rows, so which one the
# field wrote can't be told (PayrollComponentMirrors raises), and the client's
# approval is refused until staff sort the history out.
module UnreadablePayLineFixture
  def unreadable_pay_line!(period, employee: create(:employee, company: period.company))
    company = period.company
    item = create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 1000, net_pay: 800)
    field = create(:payroll_field_definition, company: company, name: "Employer health #{SecureRandom.hex(2)}",
      kind: "employer_contribution", tax_treatment: "employer_contribution", category: "benefit")
    item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name, kind: field.kind,
      tax_treatment: field.tax_treatment, category: field.category, amount: 25, active: true, metadata: {})
    %w[A B].each do |suffix|
      type = company.deduction_types.create!(name: "#{field.name} #{suffix}", category: "employer_contribution", sub_category: "benefit")
      item.payroll_item_deductions.create!(deduction_type: type, label: field.name, category: "employer_contribution", amount: 25)
    end
    item
  end
end
