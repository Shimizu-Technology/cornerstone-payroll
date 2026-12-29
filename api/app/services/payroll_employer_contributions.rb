# frozen_string_literal: true

# Expected obligations come from authoritative saved sources, independently of
# the report's display/suppression logic. Preserve source keys as well as money.
class PayrollEmployerContributions
  # employer_fields_only: settle only employer contribution fields' copies
  # (PayrollComponentMirrors.resolution's treatments), so a pre-tax or
  # post-tax field the history can't settle doesn't stop the employer total.
  # The same answer as the default whenever the default doesn't raise. The
  # annual summary uses it; posting, the receipt and the payday page keep the
  # default, which settles the whole paycheck.
  def self.sources(item, employer_fields_only: false)
    sources = {}
    %w[employer_retirement_match employer_roth_retirement_match].each do |field|
      amount = item.public_send(field).to_d.round(2)
      sources[field] = amount if amount.nonzero?
    end
    fields = item.payroll_item_field_entries.select { |entry| entry.active? && entry.employer_contribution? }
    fields.each do |entry|
      sources["payroll_field:#{entry.payroll_field_definition_id || 'snapshot'}:#{entry.id || "unsaved:#{entry.object_id}"}"] = entry.amount.to_d.round(2) if entry.amount.to_d.nonzero?
    end
    treatments = employer_fields_only ? %w[employer_contribution] : PayrollComponentMirrors::TREATMENTS.values
    mirror_ids = PayrollComponentMirrors.resolution(item, treatments: treatments).keys.to_set
    independent = PayrollComponentMirrors.independent_type_ids(item)
    item.payroll_item_deductions.each do |row|
      next unless row.employer_contribution? && row.amount.to_d.nonzero?
      # A saved independent assignment is authoritative even if report logic
      # were to mistake its label/value for a built-in or field mirror, unless
      # the calculation recorded this row as the match it generated.
      if independent.include?(row.deduction_type_id)
        next if PayrollRetirementTotals.recorded_employer_match_row?(item, row)
      else
        next if mirror_ids.include?(row.deduction_type_id)
        if PayrollRetirementTotals.built_in_employer_match_deduction?(item, row)
          identity = item.calculation_context_snapshot.to_h["built_in_employer_match_mirrors"].to_h
          field = PayrollRetirementTotals::BUILT_IN_EMPLOYER_MATCHES.fetch(row.label).first.to_s
          unless row.deduction_type&.company_id == item.company_id &&
              ((identity["version"] == 1 && identity.to_h.fetch("sources", {})[field] == row.deduction_type_id) ||
                PayrollLegacyEmployerComponents.built_in_mirror?(item, row, field))
            raise PayrollComponentMirrors::AmbiguousHistoryError, "Saved built-in employer match identity is ambiguous; arrange a reviewed component reconciliation before posting or issuing a correction"
          end
          next
        end
      end
      sources["deduction_type:#{row.deduction_type_id}:#{row.id || "unsaved:#{row.object_id}"}"] = row.amount.to_d.round(2)
    end
    sources
  end

  def self.total(item, employer_fields_only: false)
    sources(item, employer_fields_only: employer_fields_only).values.sum(0.to_d)
  end
end
