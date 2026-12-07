# frozen_string_literal: true

module FulfillmentSteps
  # Read-only Payroll status for one committed run, shown beside its
  # fulfillment steps with links to the screens that own each record: tax
  # and FIT deposit checks, the Form 500 filing, paper paycheck printing and
  # delivery, and the close-out status hints (EFTPS and Guam withholding
  # payments). A signal only describes the records; it never completes a
  # step and never blocks one.
  class LiveSignals
    AUTO_CHECKS = {
      "eftps_recorded" => "EFTPS payment",
      "guam_withholding_recorded" => "Guam income tax withholding payment"
    }.freeze

    def initialize(pay_period)
      @pay_period = pay_period
    end

    def as_json(*)
      {
        tax_checks: tax_checks,
        form_500: form_500,
        payroll_checks: payroll_checks,
        auto_checks: auto_checks
      }
    end

    private

    attr_reader :pay_period

    def company_id
      pay_period.company_id
    end

    def checks_link
      "/companies/#{company_id}/pay-runs/#{pay_period.id}/checks"
    end

    def tax_checks
      checks = NonEmployeeCheck.active.where(company_id: company_id, pay_period_id: pay_period.id)
        .where("check_type IN (:types) OR auto_generated_type = :fit", types: Generator::TAX_CHECK_TYPES,
          fit: NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit))
        .order(:id).to_a
      {
        count: checks.size,
        printed_count: checks.count { |check| check.printed_at.present? },
        paid_count: checks.count { |check| check.paid_at.present? },
        items: checks.map do |check|
          {
            id: check.id,
            check_type: check.check_type,
            fit_deposit: check.auto_generated_type == NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit),
            payable_to: check.payable_to,
            amount: check.amount.to_s,
            check_number: check.check_number,
            status: tax_check_status(check),
            printed_at: check.printed_at&.iso8601,
            paid_at: check.paid_at&.iso8601
          }
        end,
        link: checks_link
      }
    end

    def tax_check_status(check)
      return "paid" if check.paid_at.present?
      return "printed" if check.printed_at.present?
      return "prepared" if check.prepared_at.present?

      "not_printed"
    end

    def form_500
      filing = Form500Filing.find_by(company_id: company_id, pay_period_id: pay_period.id)
      {
        status: filing&.status,
        payment_date: filing&.payment_date&.iso8601,
        receipt_attached: filing&.receipt_attached || false,
        link: "/pay-periods/#{pay_period.id}/form-500"
      }
    end

    def payroll_checks
      paper = PayrollItem.where(company_id: company_id, pay_period_id: pay_period.id)
        .financially_reportable.not_voided
        .where("net_pay > 0")
        .where("COALESCE(NULLIF(payment_delivery_method, ''), 'paper_check') = 'paper_check'")
      delivered = CheckEvent.deliveries.where(company_id: company_id, payroll_item_id: paper.select(:id))
        .where("check_events.check_number = (SELECT check_number FROM payroll_items WHERE payroll_items.id = check_events.payroll_item_id)")
        .distinct.count(:payroll_item_id)
      attestation = WageDeliveryAttestation.where(company_id: company_id, pay_period_id: pay_period.id, superseded_by_id: nil)
        .order(:id).last
      print_runs = CheckPrintRun.where(company_id: company_id, pay_period_id: pay_period.id).order(generated_at: :desc, id: :desc).limit(5)
      {
        paper_count: paper.count,
        printed_count: paper.where.not(check_printed_at: nil).count,
        delivered_count: delivered,
        wage_delivery_attested_on: attestation&.delivered_on&.iso8601,
        print_runs: print_runs.map do |run|
          { id: run.id, status: run.status, selected_count: run.selected_count, generated_at: run.generated_at.iso8601 }
        end,
        link: checks_link
      }
    end

    def auto_checks
      signals = CloseoutChecklists::AutoCheckSignals.new(pay_period)
      AUTO_CHECKS.map do |signal, label|
        { signal: signal, label: label, **signals.evaluate(signal).symbolize_keys }
      end
    end
  end
end
