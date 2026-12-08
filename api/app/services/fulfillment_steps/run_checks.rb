# frozen_string_literal: true

module FulfillmentSteps
  # The checks a committed run's fulfillment steps are about. Generator uses
  # them to decide which steps apply and LiveSignals to report their status,
  # so the two can never disagree about which checks count.
  module RunChecks
    TAX_CHECK_TYPES = %w[tax_deposit grt w1_balance swica].freeze

    module_function

    # Positive, non-voided paper paychecks. A committed item with no recorded
    # delivery method is paid by paper check.
    def paper_paychecks(pay_period)
      PayrollItem.where(company_id: pay_period.company_id, pay_period_id: pay_period.id)
        .financially_reportable.not_voided
        .where("net_pay > 0")
        .where("COALESCE(NULLIF(payment_delivery_method, ''), 'paper_check') = 'paper_check'")
    end

    # Live tax and FIT deposit checks linked to the run.
    def tax_checks(pay_period)
      NonEmployeeCheck.active.where(company_id: pay_period.company_id, pay_period_id: pay_period.id)
        .where("check_type IN (:types) OR auto_generated_type = :fit", types: TAX_CHECK_TYPES,
          fit: NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit))
    end
  end
end
