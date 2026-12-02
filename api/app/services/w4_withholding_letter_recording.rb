# frozen_string_literal: true

class W4WithholdingLetterRecording
  class Invalid < StandardError; end

  def initialize(employee:, actor:, attributes:)
    @employee = employee
    @actor = actor
    @input = attributes.to_h.symbolize_keys
  end

  # The API holds the company and worker locks and the switch activation.
  def call!(activation:)
    Current.prevent_view_as_side_effects!
    raise Invalid, "Withholding letters are for W-2 employees" if @employee.contractor?

    letter = build_letter
    existing = replay_of(letter)
    return existing if existing

    if letter.corrects_letter_id && @employee.employee_withholding_letters.exists?(corrects_letter_id: letter.corrects_letter_id)
      raise Invalid, "This letter has already been corrected"
    end
    if letter.letter_type != "lock_in" && !letter.corrects_letter_id &&
        !W4WithholdingLetterTimeline.new(@employee).active_on(letter.effective_on)
      raise Invalid, "Record the initial lock-in before recording a modification or release"
    end

    compare_current_w4(letter) if letter.letter_type == "lock_in"
    letter.save!
    append_election!(letter) if letter.outcome == "election_appended"
    W4HrTasks.seed_copy!(letter, activation, owner: @input[:copy_owner].presence)
    AuditLog.record!(user: @actor, company_id: letter.company_id, action: "employee_w4#agency_letter_recorded",
      record_type: letter.class.name, record_id: letter.id, event_category: "compliance",
      metadata: { employee_id: letter.employee_id, letter_type: letter.letter_type, outcome: letter.outcome,
        corrects_letter_id: letter.corrects_letter_id }.compact)
    letter
  end

  private

  def build_letter
    kind = @input[:letter_type]
    raise Invalid, "Choose a letter type" unless EmployeeWithholdingLetter::TYPES.include?(kind)

    letter_date = date!(:letter_date)
    receipt = date!(:received_on)
    begin_on = date!(:begin_on, optional: kind == "modification")
    raise Invalid, "Date received must be on or after the letter date and no later than today" if receipt < letter_date || receipt > PayrollBusinessClock.today
    raise Invalid, "Begin date cannot be before the letter date" if begin_on && begin_on < letter_date

    corrects = correction!(kind)
    effective_on = begin_on || next_pay_date(receipt)

    @employee.employee_withholding_letters.build(
      company: @employee.company, recorded_by: @actor, agency: @input[:agency], letter_type: kind,
      letter_date: letter_date, received_on: receipt, begin_on: begin_on, effective_on: effective_on,
      filing_status: (@input[:filing_status] unless kind == "release"),
      adjustments: (adjustments! unless kind == "release"), reference: @input[:reference].to_s.strip,
      outcome: "election_appended", corrects_letter: corrects)
  end

  def correction!(kind)
    return if @input[:corrects_letter_id].blank?

    rows = @employee.employee_withholding_letters
    corrects = rows.find_by(id: @input[:corrects_letter_id])
    unless corrects && corrects.letter_type == kind
      raise Invalid, "Choose an uncorrected letter of the same type for this employee"
    end
    corrects
  end

  def replay_of(letter)
    identity = letter.slice(:agency, :letter_type, :letter_date, :received_on, :begin_on, :filing_status,
      :adjustments, :reference, :corrects_letter_id)
    @employee.employee_withholding_letters.find_by(identity)
  end

  def date!(name, optional: false)
    raw = @input[name]
    return if optional && raw.blank?

    raise Date::Error unless raw.to_s.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/)

    Date.iso8601(raw.to_s)
  rescue Date::Error
    raise Invalid, "Enter a valid #{name.to_s.humanize.downcase}"
  end

  def adjustments!
    values = @input.fetch(:adjustments, {}).to_h.symbolize_keys
    step2 = values[:w4_step2_multiple_jobs]
    unless [ true, false, nil ].include?(step2)
      raise Invalid, "Choose whether the Step 2 checkbox is marked"
    end

    EmployeeWithholdingLetter::MONEY_FIELDS.index_with do |field|
      value = values[field].presence || "0"
      unless value.to_s.match?(/\A[0-9]{1,8}(?:\.[0-9]{1,2})?\z/)
        raise Invalid, "Enter nonnegative adjustment amounts with up to two decimal places"
      end
      value.to_d.to_s("F")
    end.merge(w4_step2_multiple_jobs: step2 == true)
  end

  def next_pay_date(receipt)
    timing = W4Timing.new(employee: @employee, received_on: receipt, signed_on: receipt, first_w4: false)
    # When a manual schedule has no known pay date, the first paycheck after
    # receipt still uses the modification, regardless of when it is scheduled.
    timing.runs.find { |run| run.pay_date > receipt }&.pay_date || receipt.next_day
  end

  def compare_current_w4(letter)
    # During a data-entry correction the original evidence remains visible
    # in the ledger, but cannot be its own comparison baseline.
    current = @employee.w4_election_on(letter.effective_on, excluding_letter_id: letter.corrects_letter_id)
    return unless current && !current.withholding_exempt && !current.source.in?(%w[default_withholding system_exempt_lapse])

    grid = W4WithholdingComparison.new(employee: @employee, as_of: letter.received_on)
      .call(current.profile_attributes.merge(current.election_only_attributes), letter.election_values)
    if grid["result"] == "more" && current.employee_withholding_letter_id.nil?
      letter.outcome = "current_w4_kept"
      grid["retained_election_id"] = current.id
    end
    letter.comparison_grid = grid
  end

  def append_election!(letter)
    EmployeeW4ElectionChangeService.new(employee: @employee, actor: @actor,
      source: letter.release? ? "agency_release" : "agency_lock_in", reason: "Withholding agency letter",
      force_append: true, attributes: letter.election_values.merge(
        w4_effective_on: letter.effective_on, employee_withholding_letter_id: letter.id,
        receipt_method: "agency_letter", received_on: letter.received_on
      )).call!
  end
end
