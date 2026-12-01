# frozen_string_literal: true

class RemittanceEstimateReadiness
  KEY = "payroll.remittance_estimates"
  TERMS = %w[no_earlier_term earlier_term_applies].freeze
  BLOCKER = "Confirm a pay schedule with an automatic payday before enabling estimates."

  def initialize(company:)
    @company = company
  end

  def self.recipient_reviews(activation)
    activation.checks.find { |check| check["key"] == "earlier_terms" }&.fetch("recipients", {}) || {}
  end

  def status
    current = schedule
    groups = recipient_groups
    {
      schedule_id: current&.id,
      schedule_frequency: current&.frequency,
      pay_date_rule: current&.pay_date_rule,
      pay_date_offset_days: current&.pay_date_offset_days,
      activation_blocker: (BLOCKER unless confirmed_schedule?),
      statutory_cap_warning: confirmed_schedule? && later_than_cap?,
      recipients: groups.fetch(false, []),
      generic_order_recipients: groups.fetch(true, [])
    }
  end

  def record!(values)
    unless values.is_a?(Hash) && values.keys.to_set == ModuleSwitch::CHECKS.fetch(KEY).keys.to_set
      raise ModuleSwitch::Invalid, "Supply a result for each remittance estimate readiness check"
    end
    raise ModuleSwitch::Invalid, BLOCKER unless confirmed_schedule?
    raise ModuleSwitch::Conflict, "The pay schedule changed. Reload its status and try again." unless values["pay_schedule"] == schedule.id

    approval = values["counting_rule"]
    unless approval.is_a?(String) && approval.strip.present? && approval.length <= 500
      raise ModuleSwitch::Invalid, "Reference the approval for calendar-day counting"
    end

    reviews = values["earlier_terms"]
    unless reviews.is_a?(Hash) && reviews.keys.to_set == reviewable_recipients.to_set && reviews.values.all? { |term| TERMS.include?(term) }
      raise ModuleSwitch::Invalid, "Review earlier terms for every listed recipient. Reload modules if the list changed."
    end

    labels = ModuleSwitch::CHECKS.fetch(KEY)
    [
      { "key" => "pay_schedule", "label" => labels.fetch("pay_schedule"), "result" => "#{schedule.frequency.humanize} schedule ##{schedule.id}",
        "schedule_id" => schedule.id },
      { "key" => "counting_rule", "label" => labels.fetch("counting_rule"), "result" => approval.strip },
      { "key" => "earlier_terms", "label" => labels.fetch("earlier_terms"), "result" => "#{reviews.size} recipients reviewed", "recipients" => reviews }
    ]
  end

  private

  def schedule
    return @schedule if defined?(@schedule)

    @schedule = CompanyPaySchedule.for_date(@company.id, PayrollBusinessClock.today)
  end

  def confirmed_schedule?
    schedule&.confirmed? && schedule.scheduled_pay_date_for(PayrollBusinessClock.today).present?
  end

  def later_than_cap?
    schedule.pay_date_rule == "semimonthly_15th_and_month_end" || schedule.pay_date_offset_days.to_i > 7
  end

  def reviewable_recipients
    recipient_groups.fetch(false, [])
  end

  def recipient_groups
    today = PayrollBusinessClock.today
    periods = @company.pay_periods.reportable_committed.where(pay_date: (today - 90)..today)
    postings = PayrollLiabilityPosting.where(company: @company, pay_period_id: periods.select(:id))
    active = postings.source_postings.where.not(id: postings.reversals.select(:source_posting_id))
    @company.payroll_liability_entries.where(payroll_liability_posting_id: active.select(:id))
      .where(category: RemittanceEstimateProjection::WITHHELD)
      .distinct.order(:authority).pluck(:authority, :category)
      .group_by { |authority, category| RemittanceEstimateProjection.generic_order_recipient?(category, authority) }
      .transform_values { |pairs| pairs.map(&:first).uniq }
  end
end
