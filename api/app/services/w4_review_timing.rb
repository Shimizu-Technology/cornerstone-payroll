# frozen_string_literal: true

class W4ReviewTiming
  def initialize(employee:, values:, request: nil)
    @employee = employee
    @values = values.symbolize_keys
    @request = request
  end

  def timing
    @timing ||= W4Timing.new(employee: employee, received_on: received_on, signed_on: values.fetch(:w4_signed_on),
      first_w4: request&.original_values&.fetch("first_w4", nil),
      form_year: values[:w4_form_version], exempt_deadline: renewal_deadline)
  end

  def due_on
    date = request&.original_values&.fetch("due_on", nil)
    date ? Date.iso8601(date) : timing.due_on
  end

  def received_on
    values.fetch(:received_on).to_date
  end

  def targets
    @targets ||= begin
      choices = approved_on_or_after_due.empty? ? timing.targets : []
      choices = [ late_target ] if choices.empty? && late_target
      edition = W4FormEdition.for(values[:exempt_tax_year])
      if edition
        choices = choices.select do |target|
          target.effective_on <= edition.exempt_renewal_deadline &&
            (target.pay_date.nil? || target.pay_date <= edition.exempt_renewal_deadline)
        end
      end
      choices
    end
  end

  def default_target
    targets.find(&:all_open_drafts?) || targets.first
  end

  def selected_target!(effective_on:, target_pay_date: nil)
    date = effective_on.present? ? Date.iso8601(effective_on.to_s) : default_target&.effective_on
    return default_target if default_target && effective_on.blank? && target_pay_date.nil? && request.nil?

    target = if target_pay_date.nil?
      targets.find { |choice| choice.effective_on == date }
    else
      pay_date = target_pay_date.present? ? Date.iso8601(target_pay_date.to_s) : nil
      targets.find { |choice| choice.pay_date == pay_date && choice.effective_on == date }
    end
    return target if target

    message = if conflict
      W4PaperEntryService.conflict_message(conflict)
    else
      "Choose an eligible payroll for this W-4"
    end
    raise W4PaperEntryService::Error.new(message, field: :w4_effective_on)
  rescue Date::Error
    raise W4PaperEntryService::Error.new("Choose an eligible payroll for this W-4", field: :w4_effective_on)
  end

  def append!(actor:, source:, target:)
    effective_on = target.effective_on
    reason = "Apply received Form W-4"
    reason += " after a committed payroll paid on or after the review deadline" if late_application?(effective_on)
    election_values = %w[employee_esign assisted_esign].include?(values.fetch(:receipt_method, nil)) ? electronic_election_values : values
    election = EmployeeW4ElectionChangeService.new(
      employee: employee, actor: actor, source: source, reason: reason, election_received: true, force_append: true,
      attributes: election_values.merge(w4_effective_on: effective_on, employee_change_request_id: request&.id,
        employee_w4_signature_id: request&.employee_w4_signature_id)
    ).call!
    AuditLog.record!(user: actor, company_id: employee.company_id, action: "employee_w4#applied",
      record_type: "EmployeeW4Election", record_id: election.id, subject_name: employee.full_name,
      event_category: "compliance", metadata: {
        employee_id: employee.id, change_request_id: request&.id, due_on: due_on.iso8601, effective_on: effective_on.iso8601,
        pay_date: target.pay_date&.iso8601,
        pay_period_ids: target.runs.filter_map { |run| run.pay_period&.id }, late_application: late_application?(effective_on)
      }.compact)
    election
  end

  def renewal_deadline
    if request&.original_values&.key?("exempt_renewal_deadline")
      return request.original_values["exempt_renewal_deadline"]&.to_date
    end

    W4PaperEntryService.exempt_renewal_deadline_for(employee: employee, received_on: received_on,
      withholding_exempt: values[:withholding_exempt] == true, exempt_tax_year: values[:exempt_tax_year])
  end

  def attention_needed?
    next_run = timing.runs.find { |run| !run.predicted? && !run.closed? && run.pay_date >= timing.today }
    timing.today >= due_on || (next_run && next_run.pay_date >= due_on) || timing.attention_needed? || (timing.today >= timing.attention_on && timing.next_run_due?)
  end

  def conflict
    return unless targets.empty?
    return W4Timing::Conflict.new(due_on: due_on, closed_runs: approved_on_or_after_due) if approved_on_or_after_due.present?

    timing.conflict unless late_target
  end

  def late_application?(effective_on)
    effective_on > closed_run_deadline && latest_committed_requiring_late_application.present?
  end

  private

  attr_reader :employee, :values, :request

  def electronic_election_values
    defaults = EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.slice(:filing_status, :additional_withholding,
      :w4_dependent_credit, :w4_step2_multiple_jobs, :w4_step4a_other_income, :w4_step4b_deductions)
    defaults.merge(values.compact).merge(values.except(*defaults.keys))
  end

  def closed_run_deadline
    timing.first_w4? ? [ due_on, employee.hire_date ].compact.max : due_on
  end

  def approved_on_or_after_due
    timing.runs.select { |run| run.status == "approved" && run.pay_date >= closed_run_deadline }
  end

  def latest_committed_requiring_late_application
    timing.runs.select { |run| run.status == "committed" && run.pay_date >= closed_run_deadline }.map(&:pay_date).max
  end

  def late_target
    latest_committed = latest_committed_requiring_late_application
    return unless latest_committed && approved_on_or_after_due.empty?
    return if timing.latest_closed_pay_date > latest_committed

    fixed_date = timing.fixed_effective_on if timing.fixed_effective_on?
    effective_on = [ timing.signed_on, received_on, closed_run_deadline, latest_committed.next_day, fixed_date ].compact.max
    next_payroll = timing.pay_dates.find { |target| target.pay_date >= effective_on }
    W4Timing::Target.new(pay_date: next_payroll&.pay_date, runs: next_payroll&.runs || [], effective_on: effective_on)
  end
end
