# frozen_string_literal: true

# An approval preview and the edits to pass to the compensation writer.
class EmployeeRaisePlan
  class JobConflict < EmployeeCompensationChangeService::ConflictError; end

  attr_reader :employee, :effective_on, :today

  def initialize(employee:, pay_rate:, effective_on:, today: PayrollBusinessClock.today)
    @employee = employee
    @pay_rate = pay_rate
    @effective_on = effective_on
    @today = today
  end

  def main
    @main ||= {
      id: main_today&.id,
      label: main_today&.label || (hourly? ? "Hourly rate" : "Pay"),
      from_cents: cents(employee.default_payroll_rate_on(effective_on)),
      current_cents: cents(employee.default_payroll_rate_on(today)),
      to_cents: cents(@pay_rate),
      start_id: main_at_start&.id
    }
  end

  def jobs
    @jobs ||= if main_today
      employee.wage_rates_on(today).reject { |rate| rate.id == main_today.id }.map { |rate| job(rate) }
    else
      []
    end
  end

  def locking_periods
    EmployeeCompensationChangeService.locking_periods(employee).where("pay_periods.end_date >= ?", effective_on)
  end

  def revision
    Digest::SHA256.hexdigest([ employee.id, effective_on, main, jobs ].to_json)
  end

  def review_payload
    { revision: revision, main: main.slice(:label, :from_cents, :to_cents), jobs: jobs.map { |job| job.except(:current_cents) } }
  end

  def valid_selection?(ids)
    ids.nil? || (ids.is_a?(Array) && ids.all? { |id| selectable_jobs.any? { |job| job[:id].to_s == id.to_s } })
  end

  def wage_rate_edits(selected_ids: nil)
    moving = if selected_ids.nil?
      jobs.select { |job| job[:moves] }
    else
      ids = selected_ids.map(&:to_s)
      selectable_jobs.select { |job| ids.include?(job[:id].to_s) }
    end
    if (blocked = moving.find { |job| job[:refusal] })
      raise JobConflict, blocked.fetch(:refusal)
    end

    [ main[:id], *moving.pluck(:id) ].compact.map { |id| { id: id, rate: @pay_rate } }
  end

  private

  def cents(rate) = (rate.to_d * 100).round

  def hourly? = employee.payroll_compensation_on(today).hourly_pay_basis?

  def main_today
    return @main_today if defined?(@main_today)

    @main_today = employee.primary_wage_rate_on(today) if hourly?
  end

  def main_at_start
    return @main_at_start if defined?(@main_at_start)

    @main_at_start = employee.primary_wage_rate_on(effective_on) if employee.payroll_compensation_on(effective_on).hourly_pay_basis?
  end

  def rates_at_start
    @rates_at_start ||= employee.wage_rates_on(effective_on).index_by(&:id)
  end

  def conflict_dates
    @conflict_dates ||= EmployeeCompensationChangeService.scheduled_wage_rate_conflicts(employee, effective_on, today: today)
      .group(:employee_wage_rate_id).maximum(:effective_on)
  end

  def selectable_jobs = jobs.select { |job| job[:selectable] }

  def job(rate)
    at_start = rates_at_start[rate.id]
    selectable = at_start.present? && main_at_start.present? && at_start.id != main_at_start.id
    current_cents = cents(rate.rate)
    from_cents = cents((at_start || rate).rate)
    moves = selectable && current_cents == main[:current_cents] && from_cents == main[:from_cents]
    {
      id: rate.id, label: rate.label, from_cents: from_cents, current_cents: current_cents,
      moves: moves, selectable: selectable,
      note: unavailable_note(at_start, selectable),
      refusal: (conflict_message(rate, conflict_dates[rate.id]) if selectable && conflict_dates[rate.id])
    }
  end

  def unavailable_note(at_start, selectable)
    return if selectable
    return "This job wasn't active on #{day(effective_on)}." unless at_start
    return "Their pay wasn't based on jobs on #{day(effective_on)}." unless main_at_start

    "This was the main rate on #{day(effective_on)}."
  end

  def conflict_message(rate, date)
    if date > today
      "#{rate.label} already has a pay change scheduled for #{day(date)}. Review or cancel it, or leave this job's rate as it is."
    else
      "#{rate.label} already has a pay change on #{day(date)}. Choose a later Raise starts date or leave this job's rate as it is."
    end
  end

  def day(date) = date.strftime("%b %-d, %Y")
end
