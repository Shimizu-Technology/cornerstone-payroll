# frozen_string_literal: true

namespace :payroll do
  desc "Preview or apply one paycheck reporting-label repair (requires APPLY=1 to save)"
  task repair_paycheck_label: :environment do
    abort "APPLY must be 0 or 1." if ENV.key?("APPLY") && !ENV["APPLY"].in?(%w[0 1])

    result = PaycheckLabelRepair.new(
      company_id: ENV["COMPANY_ID"], payroll_item_id: ENV["PAYROLL_ITEM_ID"], employee_id: ENV["EMPLOYEE_ID"],
      actor_id: ENV["ACTOR_ID"], reason: ENV["REASON"], repair: ENV["REPAIR"],
      expected: PaycheckLabelRepair::EXPECTED_FIELDS.index_with { |field| ENV["EXPECTED_#{field.upcase}"] },
      apply: ENV["APPLY"] == "1", line_label: ENV["LINE_LABEL"], line_amount: ENV["LINE_AMOUNT"],
      filed_quarter_ack: ENV["FILED_QUARTER_ACK"]
    ).call

    puts({ dry_run: "Dry run. No changes saved.", applied: "Repair saved.", already_applied: "This repair was already saved." }.fetch(result.status))
    result.notices.each { |notice| puts notice }
    puts [ "Figure", "Before", "After" ].join("\t")
    filing_labels = {
      line5a_ss_wages: "Line 5a Social Security wages", line5a_ss_combined_tax: "Line 5a Social Security tax",
      line5c_medicare_wages: "Line 5c Medicare wages", line5c_medicare_combined_tax: "Line 5c Medicare tax"
    }
    money_text = ->(value) { ActiveSupport::NumberHelper.number_to_rounded(value, precision: 2, delimiter: "") }
    result.before.each do |section, before|
      after = result.after.fetch(section)
      (before.keys | after.keys).each do |field|
        cells = [ before[field], after[field] ].map do |value|
          case value
          when Numeric then field.to_s.end_with?("employee_count") ? value.to_s : money_text.call(value)
          when NilClass then "—"
          when Array then value.map { |category, label, amount| [ category, label, money_text.call(amount) ] }.to_json
          when String then value.to_json
          else value.to_s
          end
        end
        puts [ "#{section} / #{filing_labels.fetch(field) { field.to_s.humanize }}", *cells ].join("\t")
      end
    end
  rescue PaycheckLabelRepair::Error => error
    abort error.message
  end
end
