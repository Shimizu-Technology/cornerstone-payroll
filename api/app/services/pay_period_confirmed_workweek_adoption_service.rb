# frozen_string_literal: true

class PayPeriodConfirmedWorkweekAdoptionService
  class AdoptionError < StandardError; end

  def self.call!(pay_period:, actor:)
    new(pay_period: pay_period, actor: actor).call!
  end

  def self.candidate_for(pay_period)
    return unless pay_period.draft? && !pay_period.training_baseline?

    assigned_workweek = pay_period.company_workweek
    return unless assigned_workweek

    candidate = CompanyWorkweek.for_date(pay_period.company_id, pay_period.start_date)
    return unless candidate&.confirmed? && candidate != assigned_workweek && candidate.starts_at_minutes.zero?
    return unless candidate.same_boundary_as?(assigned_workweek)
    return unless CompanyWorkweek.for_date(pay_period.company_id, pay_period.end_date) == candidate
    return if source_evidence?(pay_period) || pay_period.aire_payroll_calendar_period&.publications&.exists?

    candidate
  end

  def self.source_evidence?(pay_period)
    pay_period.time_tracking_imports.exists? || pay_period.payroll_intake_sessions.exists? ||
      PayrollImportRecord.exists?(pay_period_id: pay_period.id)
  end

  def initialize(pay_period:, actor:)
    @pay_period = pay_period
    @actor = actor
  end

  def call!
    pay_period.with_lock do
      raise AdoptionError, "Client configuration access required" unless StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: pay_period.company)
      validate_draft!

      candidate = self.class.candidate_for(pay_period)
      unless candidate
        raise AdoptionError,
              "Confirm a workweek that covers this entire pay period and has the same weekday, start time, and timezone as the draft."
      end

      previous_workweek_id = pay_period.resolved_company_workweek&.id
      calculation_was_current = pay_period.calculated_at.present? || pay_period.payroll_review_packages.current.exists?
      pay_period.update!(company_workweek: candidate)
      pay_period.invalidate_calculation!(
        reason: "The pay period adopted the employer-confirmed legal workweek. Recalculate payroll before approval."
      ) if calculation_was_current
      record_audit!(previous_workweek_id, candidate, calculation_invalidated: calculation_was_current)
    end

    pay_period
  end

  private

  attr_reader :pay_period, :actor

  def validate_draft!
    unless pay_period.draft? && !pay_period.training_baseline?
      raise AdoptionError, "Only an editable draft pay period can adopt a confirmed workweek."
    end

    if self.class.source_evidence?(pay_period)
      raise AdoptionError,
            "This draft already contains imported source evidence. Create a clean draft so the confirmed workweek and source evidence stay aligned."
    end
    if pay_period.aire_payroll_calendar_period&.publications&.exists?
      raise AdoptionError, "This draft already has a published AIRE calendar. Keep its workweek aligned with that calendar."
    end
  end

  def record_audit!(previous_workweek_id, candidate, calculation_invalidated:)
    AuditLog.record!(
      user: actor,
      company_id: pay_period.company_id,
      action: "pay_periods#adopt_confirmed_workweek",
      record_type: "PayPeriod",
      record_id: pay_period.id,
      subject_name: pay_period.period_description,
      metadata: {
        previous_company_workweek_id: previous_workweek_id,
        confirmed_company_workweek_id: candidate.id,
        effective_on: candidate.effective_on.iso8601,
        pay_period_start: pay_period.start_date.iso8601,
        pay_period_end: pay_period.end_date.iso8601,
        starts_on_weekday: candidate.starts_on_weekday,
        starts_at_minutes: candidate.starts_at_minutes,
        timezone: candidate.timezone,
        confirmed_at: candidate.confirmed_at&.iso8601,
        calculation_invalidated: calculation_invalidated
      }
    )
  end
end
