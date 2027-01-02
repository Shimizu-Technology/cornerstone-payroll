# frozen_string_literal: true

class CheckPrintQueueService
  def initialize(pay_period:, actor: nil)
    @pay_period = pay_period
    @actor = actor
  end

  def call
    raise ArgumentError, "Checks are only available for committed pay periods" unless pay_period.committed?

    employee_items = pay_period.payroll_items
      .includes(:employee)
      .where.not(check_number: [ nil, "" ])
      .to_a
      .map { |item| queue_item_for_payroll_item(item) }

    external_ids = RemittanceSettlementApplication.joins(:settlement).where(company_id: pay_period.company_id)
      .where(remittance_settlements: { payer: %w[client other] }).select(:non_employee_check_id)
    # Only paper checks print. An electronic payment (ACH, EFTPS, wire...)
    # is never in a print package, even one that has a number from before.
    non_employee_items = pay_period.non_employee_checks.without_catch_ups.where(payment_method: "check").where.not(id: external_ids)
      .to_a
      .map { |check| queue_item_for_non_employee_check(check) }

    items = (employee_items + non_employee_items).sort_by { |item| check_number_sort_key(item.fetch(:check_number), item.fetch(:key)) }

    {
      items: items,
      meta: {
        total: items.size,
        eligible: items.count { |item| item.fetch(:eligible) },
        unprinted: items.count { |item| item.fetch(:eligible) && item.fetch(:status) == "unprinted" },
        prepared: items.count { |item| item.fetch(:eligible) && item.fetch(:status) == "prepared" },
        printed: items.count { |item| item.fetch(:eligible) && item.fetch(:status) == "printed" },
        voided: items.count { |item| item.fetch(:status) == "voided" },
        check_stock_type: pay_period.company.check_stock_type,
        # Saving a number at or past this moves it forward, once confirmed.
        next_check_number: pay_period.company.next_check_number,
        slot_count: pay_period.company.first_hawaiian_4up_checks? ? FirstHawaiianFourUpCheckGenerator::SLOT_COUNT : 1,
        printer_profile: selected_profile_payload,
        # Only with the payment hold rule on, like the paychecks list.
        **(PayrollSourceFreshness.rule_on? ? { hold_rule: "on" } : {})
      }
    }
  end

  private

  attr_reader :pay_period, :actor

  def selected_profile_payload
    return unless actor

    settings = CheckRenderSettings.resolve(company: pay_period.company, actor: actor)
    profile = settings.printer_profile
    return unless profile

    {
      id: profile.id,
      name: profile.name,
      check_stock_type: profile.check_stock_type,
      lock_version: profile.lock_version,
      updated_at: profile.updated_at
    }
  end

  def queue_item_for_payroll_item(item)
    if !item.voided? && item.net_pay.to_d.positive?
      connected = TimeTracking::FinancialCorrectionService.payment_blocker(item)
      blocker = connected || source_freshness_blocker
      hold_code = source_freshness_hold&.fetch(:code) unless connected
    end
    eligible = !item.voided? && item.net_pay.to_d.positive? && blocker.nil?
    {
      key: "payroll_item:#{item.id}",
      source_type: "payroll_item",
      source_id: item.id,
      check_number: item.check_number.to_s,
      payee: item.employee.legal_name,
      amount: item.net_pay.to_d.to_f,
      kind: "employee",
      kind_label: "Employee check",
      status: item.check_status,
      print_count: item.check_print_count.to_i,
      printed_at: item.check_printed_at&.iso8601,
      prepared_at: item.check_prepared_at&.iso8601,
      eligible: eligible,
      disabled_reason: payroll_item_disabled_reason(item, blocker),
      # Why the run's native-time hold applies (W-F 4), next to its sentence;
      # nil when this paycheck isn't held by it.
      hold_code: (hold_code unless item.voided?)
    }
  end

  def queue_item_for_non_employee_check(check)
    disabled_reason = non_employee_check_disabled_reason(check)
    {
      key: "non_employee_check:#{check.id}",
      source_type: "non_employee_check",
      source_id: check.id,
      check_number: check.check_number.to_s,
      payee: check.payable_to,
      amount: check.amount.to_d.to_f,
      kind: "non_employee",
      kind_label: "Non-employee check",
      status: check.check_status,
      print_count: check.print_count.to_i,
      printed_at: check.printed_at&.iso8601,
      prepared_at: check.prepared_at&.iso8601,
      eligible: disabled_reason.nil?,
      disabled_reason: disabled_reason,
      hold_code: (source_freshness_hold&.fetch(:code) unless check.voided?),
      # The saved version the worksheet shows it at, sent back with a
      # check-number save (ReviewedCheckState).
      version: check.review_version
    }
  end

  # Native time that changed after commit holds every paycheck on the run
  # until an approved plan covers it, as package generation enforces (p2.10).
  def source_freshness_blocker
    source_freshness_hold&.fetch(:message)
  end

  def source_freshness_hold
    return @source_freshness_hold if defined?(@source_freshness_hold)

    @source_freshness_hold = PayrollSourceFreshness.release_hold(pay_period)
  end

  def non_employee_check_disabled_reason(check)
    return "Voided checks cannot be printed" if check.voided?
    return source_freshness_blocker if source_freshness_blocker
    return "Assign a check number before printing" if check.check_number.blank?

    nil
  end

  def payroll_item_disabled_reason(item, blocker)
    return "Voided checks cannot be printed" if item.voided?
    return "Checks with no net pay cannot be printed" unless item.net_pay.to_d.positive?

    blocker
  end

  def check_number_sort_key(check_number, fallback)
    value = check_number.to_s
    if value.match?(/\A\d+\z/)
      [ 0, value.to_i, value, fallback ]
    else
      [ 1, 0, value.downcase, fallback ]
    end
  end
end
