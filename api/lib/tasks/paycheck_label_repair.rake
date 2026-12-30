# frozen_string_literal: true

namespace :payroll do
  desc "Preview or apply one paycheck reporting-label repair (requires APPLY=1 to save)"
  task repair_paycheck_label: :environment do
    abort "APPLY must be 0 or 1." if ENV.key?("APPLY") && !ENV["APPLY"].in?(%w[0 1])

    result = PaycheckLabelRepair.new(
      company_id: ENV["COMPANY_ID"], payroll_item_id: ENV["PAYROLL_ITEM_ID"],
      actor_id: ENV["ACTOR_ID"], reason: ENV["REASON"], repair: ENV["REPAIR"],
      expected: PaycheckLabelRepair::EXPECTED_FIELDS.index_with { |field| ENV["EXPECTED_#{field.upcase}"] },
      apply: ENV["APPLY"] == "1", line_label: ENV["LINE_LABEL"], line_amount: ENV["LINE_AMOUNT"]
    ).call

    puts({ dry_run: "Dry run. No changes saved.", applied: "Repair saved.", already_applied: "This repair was already saved." }.fetch(result.status))
    puts [ "Figure", "Before", "After" ].join("\t")
    result.before.each do |section, before|
      after = result.after.fetch(section)
      (before.keys | after.keys).each do |field|
        cells = [ before[field], after[field] ].map do |value|
          case value
          when BigDecimal then format("%.2f", value)
          when NilClass then "—"
          when Array, String then value.to_json
          else value.to_s
          end
        end
        puts [ "#{section} / #{field.to_s.humanize}", *cells ].join("\t")
      end
    end
  rescue PaycheckLabelRepair::Error => error
    abort error.message
  end
end
