# frozen_string_literal: true

# Says which record already uses a check number, in words staff can act on,
# with a link to it. Every conflict stays blocked, including numbers from
# voided and replaced checks: the unique index, conflict detection and
# number identity (03145 is 3145) all depend on one number naming one paper
# instrument. A live conflict links to the check that holds the number; a
# retired one explains why the number can't be used again.
class CheckNumberConflict
  # Raised by a save the conflict blocks. An ArgumentError, so existing
  # callers that render an ArgumentError as a 422 keep working.
  class Error < ArgumentError
    attr_reader :conflict

    def initialize(conflict)
      @conflict = conflict
      super(conflict.message)
    end

    def payload
      { code: "check_number_conflict", error: message, conflict: conflict.to_h }
    end
  end

  TYPE_LABELS = {
    "contractor" => "Contractor", "tax_deposit" => "Tax deposit", "grt" => "GRT",
    "estimated_tax" => "Estimated tax", "w1_balance" => "W-1 balance", "swica" => "SWICA",
    "child_support" => "Child support", "garnishment" => "Garnishment", "vendor" => "Vendor",
    "reimbursement" => "Reimbursement", "other" => "Other"
  }.freeze

  attr_reader :number, :kind, :description, :source_type, :source_id, :pay_period_id, :link_path, :link_label

  # The conflict that blocks giving number to a check of company, or nil when
  # the number is free. Checks being renumbered are excluded.
  def self.find(company:, number:, excluding_payroll_item_ids: [], excluding_non_employee_check_ids: [])
    number = number.to_s.strip
    reason = company.check_number_conflicts([ number ], excluding_payroll_item_ids:, excluding_non_employee_check_ids:)[number]
    return unless reason

    case reason
    when :retired then retired(company, number)
    when :payroll then payroll(company, number, excluding_payroll_item_ids)
    else standalone(company, number, excluding_non_employee_check_ids)
    end || new(number:, kind: "unknown", description: "another check")
  end

  def self.find!(**options)
    conflict = find(**options)
    raise Error, conflict if conflict
  end

  # "GRT check for November 2026", "Tax deposit check for pay run PPE
  # 11/30/2026", or "Vendor check to Island Supply".
  def self.payment_label(check)
    type = TYPE_LABELS.fetch(check.check_type.to_s, check.check_type.to_s.humanize)
    period = period_label(check)
    period ? "#{type} check for #{period}" : "#{type} check to #{check.payable_to}"
  end

  def self.period_label(check)
    case check.payment_period_type
    when "month" then "#{Date::MONTHNAMES[check.tax_month]} #{check.tax_year}" if check.tax_month && check.tax_year
    when "quarter" then "Q#{check.tax_quarter} #{check.tax_year}" if check.tax_quarter && check.tax_year
    when "year" then check.tax_year&.to_s
    when "pay_period" then "pay run PPE #{check.pay_period.end_date.strftime('%m/%d/%Y')}" if check.pay_period
    end
  end

  # Where a payment opens: its row on the Payments tab, expanded, wherever
  # the list's filters or pages would put it.
  def self.payment_path(check)
    "/checks-payments?tab=payments&payment=#{check.id}"
  end

  def self.pay_run_path(pay_period_id)
    "/pay-periods/#{pay_period_id}"
  end

  def self.short_date(time_or_date)
    date = time_or_date.is_a?(Date) ? time_or_date : PayrollBusinessClock.date_for(time_or_date)
    date.strftime("%b %-d, %Y")
  end

  def self.paycheck_label(item)
    "paycheck for #{item.employee&.full_name || 'an employee'} in pay run PPE #{item.pay_period.end_date.strftime('%m/%d/%Y')}"
  end

  def self.retired(company, number)
    voided = CheckNumberIdentity.matching(CheckEvent.where(company_id: company.id, event_type: "voided"), :check_number, [ number ])
      .includes(payroll_item: [ :employee, :pay_period ]).order(created_at: :desc).first
    if voided
      item = voided.payroll_item
      return new(number:, kind: "voided_paycheck", live: false,
        description: "voided check ##{voided.check_number} (#{paycheck_label(item)}, voided #{short_date(voided.effective_on || voided.created_at)})",
        source_type: "payroll_item", source_id: item.id, pay_period_id: item.pay_period_id,
        link_path: pay_run_path(item.pay_period_id), link_label: "Open the pay run")
    end

    %i[reprint_of_check_number replaced_check_number].each do |column|
      item = CheckNumberIdentity.matching(PayrollItem.where(company_id: company.id), column, [ number ])
        .includes(:employee, :pay_period).order(updated_at: :desc).first
      next unless item

      return new(number:, kind: "replaced_paycheck", live: false,
        description: "replaced check ##{item.public_send(column)} (#{paycheck_label(item)}, replaced by ##{item.check_number})",
        source_type: "payroll_item", source_id: item.id, pay_period_id: item.pay_period_id,
        link_path: pay_run_path(item.pay_period_id), link_label: "Open the pay run")
    end
    nil
  end

  def self.payroll(company, number, excluding_ids)
    item = CheckNumberIdentity.matching(PayrollItem.where(company_id: company.id).where.not(id: excluding_ids), :check_number, [ number ])
      .includes(:employee, :pay_period).order(:id).first
    return unless item

    voided = item.voided? || item.pay_period.voided?
    new(number:, kind: voided ? "voided_paycheck" : "paycheck", live: !voided,
      description: voided ? "voided check ##{item.check_number} (#{paycheck_label(item)})" : "the #{paycheck_label(item)} (##{item.check_number})",
      source_type: "payroll_item", source_id: item.id, pay_period_id: item.pay_period_id,
      link_path: pay_run_path(item.pay_period_id), link_label: "Open the pay run")
  end

  def self.standalone(company, number, excluding_ids)
    check = CheckNumberIdentity.matching(NonEmployeeCheck.where(company_id: company.id).where.not(id: excluding_ids), :check_number, [ number ])
      .includes(:pay_period, :non_employee_check_supersession).order(:id).first
    return unless check

    common = { number:, source_type: "non_employee_check", source_id: check.id, pay_period_id: check.pay_period_id,
               link_path: payment_path(check) }
    if check.voided?
      voided_on = check.voided_at ? ", voided #{short_date(check.voided_at)}" : ""
      new(**common, kind: "voided_payment", live: false, link_label: "View the voided check",
        description: "voided check ##{check.check_number} (#{payment_label(check)}#{voided_on})")
    elsif check.non_employee_check_supersession
      new(**common, kind: "superseded_payment", live: false, link_label: "View that record",
        description: "check ##{check.check_number} (#{payment_label(check)}), kept as a linked duplicate of a payroll check")
    else
      new(**common, kind: "payment", live: true, link_label: "Open that check",
        description: "the #{payment_label(check)} (##{check.check_number})")
    end
  end
  private_class_method :retired, :payroll, :standalone

  def initialize(number:, kind:, description:, live: true, source_type: nil, source_id: nil, pay_period_id: nil, link_path: nil, link_label: nil)
    @number = number
    @kind = kind
    @description = description
    @live = live
    @source_type = source_type
    @source_id = source_id
    @pay_period_id = pay_period_id
    @link_path = link_path
    @link_label = link_label
  end

  def live?
    @live
  end

  def message
    if live?
      "Check number #{number} is already used by #{description}. Use a different number."
    else
      "Check number #{number} belongs to #{description}. A voided or replaced check's number can't be used again, " \
        "because the bank and the check register already know it as that check. Use a new number."
    end
  end

  def to_h
    {
      number:, kind:, live: live?, description:, message:,
      source_type:, source_id:, pay_period_id:,
      link: link_path && { path: link_path, label: link_label }
    }
  end
end
