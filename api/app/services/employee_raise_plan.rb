# frozen_string_literal: true

# An approval preview and the dated edits to pass to the compensation writer.
class EmployeeRaisePlan
  class JobConflict < EmployeeCompensationChangeService::ConflictError; end

  CLIENT_APPROVAL_REASON = /\AApproved client employee change request #(\d+)\z/

  attr_reader :employee, :effective_on, :today

  def initialize(employee:, pay_rate:, effective_on:, today: PayrollBusinessClock.today, original_main: nil)
    @employee = employee
    @pay_rate = pay_rate
    @effective_on = effective_on
    @today = today
    @original_main = original_main
  end

  def main
    @main ||= {
      id: main_today&.id,
      label: main_today&.label || (hourly? ? "Hourly rate" : "Pay"),
      from_cents: cents(employee.default_payroll_rate_on(effective_on)),
      current_cents: cents(employee.default_payroll_rate_on(today)),
      to_cents: cents(@pay_rate),
      start_id: primary_on(effective_on)&.id,
      refusal: main_identity_refusal || main_pay_conflict ||
        ("#{employee.first_name}'s main rate didn't exist yet on #{day(effective_on)}. Choose a later date in Raise starts." if main_today && !primary_on(effective_on))
    }
  end

  def jobs
    @jobs ||= if hourly?
      planned_job_rates
        .reject { |rate| rate.id == main_today&.id }.map { |rate| job(rate) }.sort_by { |row| row[:label] }
    else
      []
    end
  end

  def locking_periods
    EmployeeCompensationChangeService.locking_periods(employee).where("pay_periods.end_date >= ?", effective_on)
  end

  def open_periods
    @open_periods ||= PayrollCompensationImpact.open_periods(employee).select { |period| period.end_date >= effective_on }
  end

  def revision
    Digest::SHA256.hexdigest([ employee.id, effective_on, main, jobs ].to_json)
  end

  def review_payload
    { revision: revision, main: main.except(:id, :start_id), jobs: jobs }
  end

  def valid_selection?(ids)
    ids.nil? || (ids.is_a?(Array) && (ids.map(&:to_s) - selectable_jobs.pluck(:id).map(&:to_s)).empty?)
  end

  def wage_rate_edits(selected_ids: nil)
    moving = selected_jobs(selected_ids)
    if (blocked = moving.find { |job| job[:refusal] })
      raise JobConflict, blocked.fetch(:refusal)
    end

    rows = moving.map { |job| { id: job[:id], rate: @pay_rate, starts_on: Date.iso8601(job[:starts_on]) } }
    rows.unshift({ id: main[:id], rate: @pay_rate }) if main[:id]
    rows
  end

  def applied_jobs(selected_ids:)
    [ (main.merge(starts_on: effective_on.iso8601) if main[:id]), *selected_jobs(selected_ids) ].compact.filter_map do |job|
      next if job[:from_cents] == main[:to_cents]

      job.slice(:id, :label, :from_cents, :starts_on).merge(to_cents: main[:to_cents])
    end
  end

  # Uses the same conditions for review and approval as the request's original
  # main-rate check, including raises made before any wage rates were set up.
  def main_identity_refusal
    return unless hourly?

    asked = @original_main ? @original_main[:id] : main_today&.id
    name = employee.full_name
    if @original_main && (main_today&.id != asked || (asked && main_today&.rate.to_d != @original_main[:rate]))
      return "#{name}'s main pay rate was added or changed after the client asked for this raise, " \
        "so approving it might not change what payroll pays them. " \
        "Refuse this request with a note and ask the client to send a new one."
    end

    other = other_main_rate_on(asked)
    return unless other

    if other > today
      "#{name}'s main pay rate is already set to change on #{day(other)}, " \
        "so payroll would stop paying this raise that day. Review or cancel that change on their pay history first, " \
        "then approve this request, or refuse it with a note."
    else
      "On #{day(other)}, #{name}'s main pay rate was a different one from the rate " \
        "the client asked to raise, so payroll wouldn't pay the raise from that day. " \
        "Choose a later date in Raise starts, or refuse this request with a note."
    end
  end

  def main_pay_conflict
    dates = main_conflict_dates
    if (scheduled = dates.select { |date| date > today }.min)
      "#{employee.full_name} already has a pay change scheduled for #{day(scheduled)}. " \
        "Review or cancel that one on their pay history first, then approve this request. A later Raise starts date won't help."
    elsif (later = dates.max)
      "#{employee.full_name} already has a pay change on #{day(later)}. Choose a Raise starts date after it, or refuse this request."
    end
  end

  private

  def cents(rate) = (rate.to_d * 100).round

  def hourly? = employee.payroll_compensation_on(today).hourly_pay_basis?

  def main_today = primary_on(today)

  def primary_on(date)
    @primary_by_date ||= {}
    return @primary_by_date[date] if @primary_by_date.key?(date)

    @primary_by_date[date] = employee.payroll_compensation_on(date).hourly_pay_basis? ? rates_on(date).values.first : nil
  end

  def rates_on(date)
    @rates_by_date ||= {}
    @rates_by_date[date] ||= employee.wage_rates_on(date).index_by(&:id)
  end

  def job_timelines
    @job_timelines ||= employee.employee_wage_rate_versions.to_a.sort_by(&:effective_on).group_by(&:employee_wage_rate_id)
  end

  def boundaries
    @boundaries ||= job_timelines.values.flatten.flat_map { |version| [ version.effective_on, version.ends_on&.next_day ] }.compact.uniq.sort
  end

  def job_dates
    @job_dates ||= [ today, effective_on, *boundaries.select { |date| date >= effective_on } ].uniq.sort
  end

  def planned_job_rates
    rates = job_dates.flat_map { |date| rates_on(date).values }.uniq(&:id)
    # An ended job matters only if it was active on a past part of an open payroll.
    earlier_ids = job_timelines.filter_map { |id, versions| id if versions.any?(&:active?) } - rates.map(&:id)
    return rates if earlier_ids.empty?

    covered = boundaries.select do |date|
      date < effective_on && open_periods.any? { |period| date.between?(period.start_date, period.end_date) }
    end
    dates = (open_periods.map(&:start_date) + covered).uniq.sort
    rates + dates.flat_map { |date| rates_on(date).values_at(*earlier_ids).compact }.uniq(&:id)
  end

  def other_main_rate_on(asked)
    different = ->(date) { primary_on(date)&.id != asked }
    if different.call(effective_on) && (effective_on > today || primary_on(effective_on))
      return boundaries.select { |date| date > today && date <= effective_on }.reverse.take_while(&different).last || effective_on
    end
    boundaries.find { |date| date > effective_on && different.call(date) }
  end

  def main_conflict_dates
    @main_conflict_dates ||= begin
      compensation = employee.employee_compensation_changes.to_a.reject { |row| row.source.in?(%w[backfill employee_creation client_portal]) }
      rate = job_timelines.fetch(main_today&.id, []).reject { |row| row.source.in?(%w[backfill wage_rate_created]) }
      (compensation + rate).map(&:effective_on).select { |date| date >= effective_on || date > today }
    end
  end

  def selectable_jobs = jobs.select { |job| job[:selectable] }

  def selected_jobs(ids)
    return jobs.select { |job| job[:moves] } if ids.nil?

    requested = ids.map(&:to_s)
    selectable_jobs.select { |job| requested.include?(job[:id].to_s) }
  end

  def job(rate)
    starts_on = job_dates.find { |date| date >= effective_on && rates_on(date).key?(rate.id) }
    at_start = rates_on(starts_on)[rate.id] if starts_on
    current = rates_on(today)[rate.id]
    selectable = !!(at_start && primary_on(starts_on) && primary_on(starts_on).id != rate.id)
    from_cents = cents((at_start || current || rate).rate)
    current_cents = cents(current.rate) if current
    matching_now = current.nil? || current_cents == main[:current_cents]
    moves = selectable && matching_now && from_cents == cents(primary_on(starts_on).rate)
    {
      id: rate.id, label: (at_start || current || rate).label, from_cents: from_cents, current_cents: current_cents,
      starts_on: starts_on&.iso8601, moves: moves, selectable: selectable,
      note: job_note(rate, starts_on, selectable),
      refusal: (job_conflict(rate, starts_on) if selectable)
    }
  end

  def job_note(rate, starts_on, selectable)
    return "This job was already closed when the raise starts. Check its pay on any open payroll." unless starts_on
    return "This job can't be changed here because it was the main rate or pay wasn't based on jobs on #{day(starts_on)}." unless selectable

    versions = job_timelines.fetch(rate.id, [])
    if last_active_before_reopening(versions, starts_on)
      "This job is back from #{day(starts_on)}. Its raise starts that day."
    elsif starts_on > effective_on || versions.first&.effective_on == starts_on
      "This job was added on #{day(starts_on)}. Its raise starts that day."
    end
  end

  def last_active_before_reopening(versions, date)
    index = versions.index { |version| version.effective_on == date }
    return unless index&.positive?

    previous = versions[index - 1]
    return if previous.active? && (previous.ends_on.nil? || previous.ends_on.next_day >= date)

    versions.take(index).reverse_each.find(&:active?)
  end

  def job_conflict(rate, starts_on)
    versions = job_timelines.fetch(rate.id, [])
    imported = versions.find { |version| !version.historical_correction? }
    refusal = imported_job_conflict(rate, imported, starts_on)
    return refusal if refusal

    previous_active = last_active_before_reopening(versions, starts_on)
    conflict = versions.reverse_each.find do |version|
      next unless version.active? && !version.source.in?(%w[backfill wage_rate_created]) &&
        (version.effective_on >= starts_on || version.effective_on > today)
      next if previous_active && version.effective_on == starts_on && cents(version.rate) == cents(previous_active.rate)

      version != versions.first || (version.source == "client_approved" && !created_by_client_approval?(version))
    end
    return unless conflict

    date = conflict.effective_on
    if date > today
      "#{rate.label} already has a pay change scheduled for #{day(date)}. Review or cancel it, or leave this job's rate as it is."
    else
      "#{rate.label} already has a pay change on #{day(date)}. Choose a later Raise starts date or leave this job's rate as it is."
    end
  end

  def imported_job_conflict(rate, imported, starts_on)
    return unless imported&.source == "backfill" && imported.active? && cents(imported.rate) != cents(@pay_rate)

    if starts_on < imported.effective_on
      "Imported pay for #{rate.label} starts on #{day(imported.effective_on)}. Choose a later Raise starts date or leave this job's rate as it is."
    elsif starts_on == imported.effective_on && employee.employee_compensation_changes.any? { |change| !change.historical_correction? && change.effective_on < starts_on }
      "Starting on #{day(starts_on)} would remove earlier imported pay for #{rate.label}. Choose a later Raise starts date or leave this job's rate as it is."
    end
  end

  def created_by_client_approval?(version)
    id = version.reason.to_s[CLIENT_APPROVAL_REASON, 1]
    return false unless id

    request = client_job_approvals[id.to_i]
    return false unless request && !request.raise_request?

    Array(request.proposed_changes["wage_rates"]).grep(Hash).any? do |row|
      row["id"].blank? && row["label"].to_s.strip.casecmp?(version.label)
    end
  end

  def client_job_approvals
    @client_job_approvals ||= begin
      ids = job_timelines.values.filter_map do |versions|
        first = versions.first
        first.reason.to_s[CLIENT_APPROVAL_REASON, 1] if first.source == "client_approved"
      end
      EmployeeChangeRequest.where(id: ids, employee_id: employee.id, company_id: employee.company_id, status: "approved").index_by(&:id)
    end
  end

  def day(date) = date.strftime("%b %-d, %Y")
end
