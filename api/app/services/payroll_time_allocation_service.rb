# frozen_string_literal: true

class PayrollTimeAllocationService
  class Error < StandardError; end

  WEEKLY_OVERTIME_THRESHOLD = 40.to_d

  def self.call!(payroll_item:, ledger_key: "authoritative", generated_source: "schedule", hours_write: nil, prefer_saved_hours: false)
    new(payroll_item:, ledger_key:, generated_source:, hours_write:, prefer_saved_hours:).call!
  end

  def initialize(payroll_item:, ledger_key: "authoritative", generated_source: "schedule", hours_write: nil, prefer_saved_hours: false)
    @payroll_item = payroll_item
    @employee = payroll_item.employee
    @pay_period = payroll_item.pay_period
    @basis = @employee.payroll_compensation_on(@pay_period.end_date)
    @ledger_key = ledger_key
    @generated_source = generated_source
    @hours_write = hours_write
    @prefer_saved_hours = prefer_saved_hours
  end

  def call!
    ApplicationRecord.transaction do
      prepare!
      apply!
    end
  end

  # Resolve the source choice against the persisted paycheck before a caller
  # saves any of its pending inputs. Both steps run under the financial lock.
  def prepare!
    @profile = @employee.work_profile_on(@pay_period.end_date)
    return preserve_existing_hours!(@profile) unless allocatable_profile?(@profile)
    @legal_workweek = legal_workweek!

    if profiles_for_full_workweeks.many?
      raise Error,
            "More than one salary work profile overlaps the legal workweeks for this payroll; " \
            "review the effective date or split the payroll before calculating"
    end

    @allocation_attempted = true
    ensure_scheduled_records!(@profile) if @profile.timekeeping_mode == "schedule_with_exceptions"
    records = current_records_for_period
    return preserve_existing_hours!(@profile) if records.empty?

    allocations = build_allocations(records, @profile)
    unresolved_overtime = allocations.sum { |row| row[:overtime_hours] }
    @regular = allocations.sum { |row| row[:regular_hours] }
    @overtime = @profile.nonexempt? ? unresolved_overtime : 0
    saved_source = HoursSources::Write.source_for(@payroll_item)
    # Applied Payroll time (p2.11) is never replaced by a schedule, even when the
    # schedule happens to give the same hours: the choice runs either way.
    holds_payroll_time = saved_source == Timekeeping::NativePayApply::SOURCE_KEY
    if holds_payroll_time || HoursSources::Write.manual_change?(@payroll_item, regular: @regular, overtime: @overtime)
      if @prefer_saved_hours && saved_source.present?
        HoursSources::Write.keep_for_schedule!(@payroll_item, saved_source)
        return
      end
      return if @hours_write && !@hours_write.accept?(@payroll_item, source: "schedule_allocation", remember_keep: true)
      if holds_payroll_time && @hours_write.nil?
        raise Error, "#{@employee.full_name}'s hours come from Payroll time, but they are now paid as salary. " \
          "Switch them back to hourly pay, or remove them from this run, then calculate payroll again."
      end
    end

    if @profile.overtime_status == "needs_review" && unresolved_overtime.positive?
      @profile.errors.add(:overtime_status, "must be confirmed before paying salary hours above 40 in a legal workweek")
      raise ActiveRecord::RecordInvalid.new(@profile)
    end
    @payroll_item.hours_source_key ||= saved_source || "schedule_allocation"
    @allocations = allocations
    @timekeeping_source = source_for(records)
  end

  def apply!
    @payroll_item.save! if @allocation_attempted && @payroll_item.new_record?
    return @payroll_item unless @allocations

    @payroll_item.payroll_time_allocations.where(ledger_key: @ledger_key).delete_all
    @allocations.each do |attributes|
      @payroll_item.payroll_time_allocations.create!(
        attributes.except(:salary_covered_overtime_hours, :salary_uncovered_overtime_hours)
      )
    end

    @payroll_item.scheduled_hours = @allocations.sum { |row| row[:scheduled_hours] }
    @payroll_item.hours_worked = @regular
    @payroll_item.overtime_hours = @overtime
    @payroll_item.pto_hours = @allocations.sum { |row| row[:pto_hours] }
    @payroll_item.holiday_hours = @allocations.sum { |row| row[:holiday_hours] }
    @payroll_item.timekeeping_source = @timekeeping_source
    @payroll_item.timekeeping_context_snapshot = profile_snapshot(@profile, allocations: @allocations)
    @payroll_item.save!
    @payroll_item
  end

  private

  def allocatable_profile?(profile)
    timekeeping_run = @pay_period.regular_run? || @pay_period.correction_run?
    @basis.employment_type == "salary" && profile&.confirmed? && profile.pay_basis == "salary" &&
      timekeeping_run && @pay_period.includes_base_salary?
  end

  def preserve_existing_hours!(profile)
    # Applied Payroll time (p2.11) keeps the manifest evidence it was written
    # with; calculating payroll must not replace it with a work-profile snapshot.
    return @payroll_item if @payroll_item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY ||
      @payroll_item.timekeeping_source == Timekeeping::NativePayApply::TIMEKEEPING_SOURCE

    if profile
      @payroll_item.timekeeping_context_snapshot = profile_snapshot(profile)
      @payroll_item.timekeeping_source ||= "manual" if @payroll_item.hours_worked.to_d.positive?
    end
    @payroll_item
  end

  def ensure_scheduled_records!(profile)
    full_range.each do |date|
      next unless eligible_work_date?(date)
      next if date < profile.effective_on || (profile.ends_on.present? && date > profile.ends_on)

      DailyTimeRecord.current.find_or_create_by!(employee: @employee, work_date: date, ledger_key: @ledger_key) do |record|
        record.company = @employee.company
        record.employee_work_profile = profile
        record.workweek_started_on = workweek_start(date)
        record.scheduled_hours = profile.scheduled_hours_for(date)
        record.source = @generated_source
      end
    end
  end

  def current_records_for_period
    DailyTimeRecord.current
      .where(employee: @employee, ledger_key: @ledger_key, work_date: @pay_period.start_date..@pay_period.end_date)
      .order(:work_date)
      .to_a
  end

  def profiles_for_full_workweeks
    @employee.employee_work_profiles
      .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", full_range.end, full_range.begin)
      .order(:effective_on)
      .to_a
  end

  def build_allocations(period_records, profile)
    week_starts = period_records.map(&:workweek_started_on).uniq
    all_records = DailyTimeRecord.current.where(
      employee: @employee,
      ledger_key: @ledger_key,
      workweek_started_on: week_starts
    ).order(:work_date).group_by(&:workweek_started_on)

    overtime_by_id = {}
    salary_overtime_by_id = {}
    salary_covered_hours = profile.salary_covers_weekly_hours || 0.to_d
    salary_covered_overtime_limit = [ salary_covered_hours - WEEKLY_OVERTIME_THRESHOLD, 0.to_d ].max
    all_records.each_value do |records|
      cumulative = 0.to_d
      cumulative_overtime = 0.to_d
      records.each do |record|
        worked = worked_hours(record)
        regular = [ [ WEEKLY_OVERTIME_THRESHOLD - cumulative, 0.to_d ].max, worked ].min
        overtime = [ worked - regular, 0.to_d ].max
        overtime_by_id[record.id] = overtime
        covered_overtime = if profile.nonexempt?
          [ [ salary_covered_overtime_limit - cumulative_overtime, 0.to_d ].max, overtime ].min
        else
          0.to_d
        end
        salary_overtime_by_id[record.id] = {
          covered: covered_overtime,
          uncovered: overtime - covered_overtime
        }
        cumulative += worked
        cumulative_overtime += overtime
      end
    end

    period_records.map do |record|
      worked = worked_hours(record)
      overtime = overtime_by_id.fetch(record.id, 0.to_d)
      salary_overtime = salary_overtime_by_id.fetch(record.id, { covered: 0.to_d, uncovered: overtime })
      {
        company: @employee.company,
        employee: @employee,
        daily_time_record: record,
        work_date: record.work_date,
        scheduled_hours: record.scheduled_hours,
        regular_hours: worked - overtime,
        overtime_hours: overtime,
        salary_covered_overtime_hours: salary_overtime[:covered],
        salary_uncovered_overtime_hours: salary_overtime[:uncovered],
        pto_hours: record.pto_hours,
        holiday_hours: record.holiday_hours,
        source: record.source,
        ledger_key: @ledger_key
      }
    end
  end

  def worked_hours(record)
    record.worked_hours
  end

  def full_range
    workweek_start(@pay_period.start_date)..(workweek_start(@pay_period.end_date) + 6.days)
  end

  def workweek_start(date)
    start_weekday = @legal_workweek.starts_on_weekday
    date = date.to_date
    date - ((date.wday - start_weekday) % 7).days
  end

  def legal_workweek!
    workweek = @pay_period.resolved_company_workweek
    unless workweek&.confirmed?
      raise Error, "Confirm the legal overtime workweek before calculating salary time"
    end
    if workweek.starts_at_minutes.to_i != 0
      raise Error,
            "Salary time allocation currently requires a legal workweek that starts at midnight; " \
            "timestamp-based boundaries are not supported yet"
    end

    workweek
  end

  def eligible_work_date?(date)
    # The W-4 is checked on the pay date, like readiness and the calculator.
    @employee.eligible_on?(date, w4_on: @pay_period.pay_date)
  end

  def source_for(records)
    sources = records.map(&:source).uniq
    sources.one? ? sources.first : "manual"
  end

  def profile_snapshot(profile, allocations: nil)
    snapshot = {
      "employee_work_profile_id" => profile.id,
      "effective_on" => profile.effective_on.iso8601,
      "pay_basis" => profile.pay_basis,
      "salary_type" => @basis.salary_type,
      "pay_frequency" => @basis.pay_frequency,
      "overtime_status" => profile.overtime_status,
      "exemption_category" => profile.exemption_category,
      "standard_weekly_hours" => profile.standard_weekly_hours&.to_f,
      "salary_covers_weekly_hours" => profile.salary_covers_weekly_hours&.to_f,
      "salary_coverage_reason" => profile.salary_coverage_reason,
      "timekeeping_mode" => profile.timekeeping_mode,
      "daily_schedule" => profile.daily_schedule,
      "company_workweek_id" => @legal_workweek&.id || @pay_period.resolved_company_workweek&.id,
      "ledger_key" => @ledger_key
    }
    snapshot["salary_covered_overtime_hours"] = (allocations&.sum { |row| row[:salary_covered_overtime_hours] } || 0).to_f
    snapshot["salary_uncovered_overtime_hours"] = (allocations&.sum { |row| row[:salary_uncovered_overtime_hours] } || 0).to_f
    snapshot
  end
end
