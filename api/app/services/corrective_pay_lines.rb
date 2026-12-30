# frozen_string_literal: true

# Saved extra-pay lines (taxable and non-taxable additions, as a payroll
# adjustment or a payroll field entry), added up across a paycheck and its
# corrections by the same identity CorrectivePayrollComponents uses for their
# deltas. The sum is what was really paid on each line, including lines that
# follow pay (a percentage of gross) and moved when a correction changed pay.
module CorrectivePayLines
  TREATMENTS = %w[taxable_addition non_taxable_addition].freeze

  module_function

  # { identity => BigDecimal } for the given saved paychecks.
  def totals(items)
    items.each_with_object(Hash.new(0.to_d)) do |item, totals|
      item.active_payroll_adjustments.each do |adjustment|
        next unless TREATMENTS.include?(adjustment["treatment"])

        totals[adjustment_identity(adjustment)] += BigDecimal(adjustment["amount"].to_s)
      end
      item.payroll_item_field_entries.each do |entry|
        next unless addition_entry?(entry)

        totals[field_identity(entry)] += entry.amount.to_d
      end
    end
  end

  def addition_entry?(entry)
    entry.active? && entry.kind == "addition" && TREATMENTS.include?(entry.tax_treatment)
  end

  def adjustment_identity(adjustment)
    [ "adjustment", adjustment.stringify_keys.slice("label", "treatment", "notes").sort ]
  end

  def field_identity(entry)
    [ "field", entry.payroll_field_definition_id ||
      entry.attributes.slice(*CorrectivePayrollComponents::FIELD_ATTRIBUTES.excluding("metadata", "notes", "active")) ]
  end

  # A field entry the calculator sets from a percentage of pay: it moves with
  # pay on every recalculation, as an hours correction already shows. A
  # correction replays the paycheck's saved field assignments
  # (PayrollCalculator#payroll_field_assignments_for_calculation), so the
  # saved assignment decides, not how the field is set up today.
  def follows_pay?(entry, assignments)
    return false if entry.source.in?(%w[manual import]) || entry.payroll_field_definition_id.nil?

    assignments.any? do |assignment|
      field = assignment.payroll_field_definition
      field&.id == entry.payroll_field_definition_id && field.active? && field.amount_type == "percentage"
    end
  end

  # Where a saved line came from, in the words the payroll register uses.
  def adjustment_origin(item)
    item.payroll_adjustments_default_snapshot? ? "recurring adjustment" : "pay-period adjustment"
  end

  def field_origin(entry)
    entry.source.in?(%w[manual import]) ? "pay-period entry" : "recurring field"
  end
end
