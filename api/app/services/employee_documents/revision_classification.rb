# frozen_string_literal: true

module EmployeeDocuments
  module RevisionClassification
    module_function

    # reordered: the predecessor has the same facts with rows in another order
    # (PayStubGenerator#matches_employee_payroll_facts_in_any_order?), which
    # changes no money or YTD figure.
    def compare(figures:, previous_figures:, predecessor:, same_item:, prior_label:, reordered: false)
      return { money_changed: false, ytd_changed: false, correction_label: false } unless predecessor

      money_changed = (figures.current != previous_figures.current) if figures && previous_figures
      money_changed = false if reordered
      structural = !same_item || predecessor.withdrawn? || predecessor.withdrawal_reason.present?
      {
        money_changed: money_changed,
        ytd_changed: same_item && money_changed == false && !reordered && figures.full != previous_figures.full,
        correction_label: structural || prior_label || money_changed != false
      }
    end
  end
end
