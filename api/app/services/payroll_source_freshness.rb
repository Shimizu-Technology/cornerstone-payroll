# frozen_string_literal: true

require "digest"

# Binds staff approval, client approval, commit and payment release to the
# exact payable revision and the native time evidence behind it (p2.10).
#
# The evidence covers every workweek that touches the pay period, from the
# first day of the workweek holding the period's start date through the
# period's end date. Weekly overtime is allocated in date order, so time on
# the trailing days of the last workweek cannot change a single-rate worker's
# pay. Those days belong to the next run's evidence, whose leading spanning
# days include them. A verified weighted-average mixed-rate worker
# (29 CFR 778.115) is different: when they already have overtime by the
# period end at a rate that may vary (Timekeeping::LaterWorkweekDays, the same
# decision the native hours preview makes), the whole workweek's hours set its
# regular rate, so that worker's evidence then runs through spanning_ended_on
# (material_ended_on), while every other worker's still ends with the period.
#
# Regular runs cover every active, non-excluded worker with a clock subject,
# not only the workers who had pay at approval, so a first shift recorded
# after approval still counts.
#
# Material evidence: shift clock instants, dates, worked and break seconds,
# breaks, applied shift corrections, manager review decisions, meal-waiver
# and split-shift attestations, the company workweek and overtime thresholds,
# and the native worksheet day revisions. Notes and metadata are not material.
#
# Lock order (callers already hold the earlier locks):
#   Organization (FOR KEY SHARE) -> Company (FOR UPDATE) -> module switches
#   -> PayPeriod (FOR UPDATE) -> acting User (FOR SHARE, late-correction plans only)
#   -> TimekeepingClockSubject (FOR SHARE, ascending id)
# Native writers take Organization and Company FOR SHARE, then lock the clock
# subject FOR UPDATE before changing a shift, break, correction, review
# decision or worksheet day. The guarded action's Company FOR UPDATE and its
# subject FOR SHARE locks each make an edit either commit before the seal
# reads it or wait until the guarded action ends. A writer must never lock the
# subject before Company: its row inserts need a key-share lock on Company.
#
# Companies without native clock subjects for the run's employees skip all of
# this: no seals and no new checks. Every real client stays there while native
# timekeeping is switched off. With PAYROLL_SOURCE_HOLD_RULE=on, the release
# fence of a company that has ever had Phone clock on (an activation row, open
# or closed, or any clock subject) takes its locks before deciding; every other
# company still takes none.
#
# Payment hold rule (W-F, docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md).
# PAYROLL_SOURCE_HOLD_RULE is off (default, and any unknown value), shadow
# (same as off; the payroll_source:hold_rule_shadow_report task compares both
# decisions) or on. With it on, a committed run with no commit seal is held
# only when native time exists in its evidence window (#missing_seal_hold_code):
# release uses #release_gate? and the wider #release_scope instead of applies?.
# Approval, commit and sealing keep applies? and subjects_scope.
class PayrollSourceFreshness
  class Error < StandardError; end
  class InvalidDisposition < Error; end

  # A refused time confirmation (W-F 3.4): `status` is the HTTP answer.
  class ConfirmationError < Error
    attr_reader :code, :status

    def initialize(code, message, status: :unprocessable_entity)
      @code = code
      @status = status
      super(message)
    end
  end

  CONFIRMATION_DECISIONS = %w[already_paid still_owed].freeze

  HOLD_RULE_ENV = "PAYROLL_SOURCE_HOLD_RULE"
  HOLD_RULE_MODES = %w[off shadow on].freeze
  # A person's statement after the fact that a committed run's native time was
  # already paid or is still owed (W-F PR 2 writes it). Never a commit seal.
  CONFIRMATION_STAGE = "release_confirmation"
  ORIGINAL_STAGES = %w[staff_approval client_approval commit].freeze
  # Runs that can pay no hours (design 2.3). Regular, final and correction runs never do.
  NO_HOURS_PURPOSES = %w[bonus commission off_cycle_tips adjustment].freeze
  NO_HOURS_BUCKET_KEYS = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze

  class StaleError < Error
    attr_reader :code, :details

    def initialize(code, message, details = {})
      @code = code
      @details = details
      super(message)
    end
  end

  STAGE_LABELS = {
    "staff_approval" => "Cornerstone approval",
    "client_approval" => "client approval",
    "commit" => "commit",
    CONFIRMATION_STAGE => "time confirmation"
  }.freeze
  KIND_LABELS = {
    "shift" => "Clock times",
    "break" => "Break",
    "correction" => "Applied time correction",
    "review" => "Manager time review",
    "daily_record" => "Hours worksheet day",
    "exception" => "Meal or split-shift attestation",
    "workweek" => "Workweek overtime setting",
    "work_choice" => "Shift site and work category",
    "category_switch" => "Work category change",
    "old_clock_hours" => "Hours from the old clock"
  }.freeze
  # Evidence version 2 (#1324) adds each shift's work choice and category
  # switches, which decide the rate that pays it. A seal or Payroll time
  # application recorded before them is compared without those kinds, so
  # the deploy alone never turns an approved or committed run stale; any
  # other change still does.
  #
  # Evidence version 3 counts time after the period end only for a worker
  # whose pay it can change (Timekeeping::LaterWorkweekDays). Version 2
  # counted every worker's time through material_ended_on once any worker on
  # the run had a verified weighted profile, so a next period's shift could
  # turn this run stale. A seal or application recorded before version 3 is
  # compared with the version 2 evidence (`legacy`), rows and watermark alike.
  #
  # Evidence version 4 (W-F design 2.5 item 4) records whether a seal's
  # evidence leaves out converted AIRE history, in
  # evidence["exclude_converted_history"], and its digest includes that value.
  # When true, the evidence leaves out unedited converted shifts and the
  # worksheet days projected only from them (ConvertedHistory), including
  # where those days decide whether later days count. The value is decided
  # once, when the seal is made (#exclusion_for_seal), and every comparison
  # uses the stored value (#view). Versions 1-3 always counted converted rows.
  EVIDENCE_VERSION = 4
  EXCLUSION_KEY = "exclude_converted_history"
  VERSION_2_KINDS = %w[work_choice category_switch].freeze
  CHANGE_LABELS = { "added" => "added", "changed" => "changed", "removed" => "removed" }.freeze

  STALE_SOURCE_MESSAGE = "Time changed after %<stage>s. Recalculate payroll and approve it again, " \
    "or record an approved late-correction plan that pays the change through one later payroll."
  STALE_RELEASE_MESSAGE = "Time changed after this payroll was committed. Record an approved late-correction plan " \
    "that pays the change through one later payroll before releasing payment."
  STALE_REVISION_MESSAGE = "Payroll changed after %<stage>s. Recalculate payroll and approve it again."
  UNSEALED_MESSAGE = "Native time for this payroll has no approval record. Unapprove, recalculate and approve payroll again."
  # Under the new rule, an approved run with no approval seal whose native
  # time blocks client approval or commit (design 2.7) has its own code, so
  # the commit dialog can show the 4 text. With the rule off the code and
  # message stay payroll_source_unsealed / UNSEALED_MESSAGE.
  APPROVAL_TIME_CODE = "payroll_source_time_after_approval"
  APPROVAL_TIME_MESSAGE = "Time was recorded for this payroll after it was approved. Unapprove it, recalculate, " \
    "and approve it again."
  UNSEALED_RELEASE_MESSAGE = "This payroll was committed without a time record for its native hours. " \
    "Review the native hours with an admin before releasing payment."
  APPLIED_TIME_STALE_MESSAGE = "Time changed after Payroll time was applied to this payroll. Apply Payroll time again, " \
    "recalculate payroll, then approve and commit it."
  APPLIED_TIME_UNAUTHORIZED_MESSAGE = "Payroll time is no longer authorized to pay this payroll. Restore the authorization, " \
    "apply Payroll time again, recalculate payroll, then approve and commit it."
  APPLIED_TIME_REAUTHORIZED_MESSAGE = "Payroll time was authorized again after it was applied to this payroll. " \
    "Apply Payroll time again, recalculate payroll, then approve and commit it."
  APPLIED_TIME_PAY_CHANGED_MESSAGE = "Pay setup changed after Payroll time was applied to this payroll, so the reviewed " \
    "pay rate no longer matches. Review the hours and apply Payroll time again, recalculate payroll, then approve and " \
    "commit it."
  PLAN_ALREADY_RECORDED_MESSAGE = "Another late-correction plan was just recorded for this change. Reload and review it."
  UNCONFIRMED_RELEASE_MESSAGE = "Time clock hours were recorded for dates this payroll covers, but they weren't part " \
    "of it when it was committed. An Organization Admin needs to check whether those hours were already paid " \
    "before payment is released."
  MISSING_SEAL_RELEASE_MESSAGE = "This payroll was paid from time clock hours, but its saved time record is missing. " \
    "Contact support with this pay run's pay date. Admins can't clear this one."
  # The confirm window offers one button that does what comes next, so these
  # say what happened and never ask the person to reload.
  ALREADY_CONFIRMED_MESSAGE = "Someone already confirmed the time for this payroll, so your answers weren't saved."
  VOIDED_CONFIRMATION_MESSAGE = "This payroll was voided, so there is no time to confirm. Nothing was saved."
  NO_HOURS_MESSAGE = "This payroll pays no hours, so time changes don't affect it."
  NO_TIME_MESSAGE = "No time was recorded for this payroll."
  HOLD_MESSAGES = {
    "payroll_source_unconfirmed" => UNCONFIRMED_RELEASE_MESSAGE,
    "payroll_source_missing_seal" => MISSING_SEAL_RELEASE_MESSAGE
  }.freeze

  RELEASE_VERIFIED_KEY = :payroll_source_release_verified

  Evidence = Struct.new(
    :payable_revision_digest, :source_digest, :native_manifest_digest, :source_watermark_at,
    :spanning_started_on, :spanning_ended_on, :material_ended_on, :entries, :version_1_source_digest, :legacy,
    :version, :exclude_converted_history, :variants,
    keyword_init: true
  ) do
    # This evidence as a record of `version` saw it. From version 4 on, the
    # record's stored exclude_converted_history picks the variant; anything
    # but true or false (a version 4 record without the field) gets a digest
    # no record has, so it reads as changed.
    def as_of(version, exclude_converted_history: false)
      if version.to_i >= 4 && self.version.to_i >= 4
        flag = [ true, false ].include?(exclude_converted_history) ? exclude_converted_history : nil
        return variants ? variants.fetch(flag) : self
      end
      return self if version.to_i >= self.version.to_i
      return legacy.as_of(version) if legacy

      dup.tap do |copy|
        copy.entries = entries.reject { |row| VERSION_2_KINDS.include?(row.fetch("kind")) }
        copy.source_digest = version_1_source_digest
      end
    end
  end

  # Clock subjects whose time this run's pay depends on.
  def self.subjects_scope(pay_period)
    scope = TimekeepingClockSubject.where(company_id: pay_period.company_id)
    on_run = scope.where(employee_id: PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id))
    return on_run unless pay_period.regular_cycle? && pay_period.regular_run?

    active = Employee.active.where(company_id: pay_period.company_id)
      .where.not(id: PayPeriodExcludedEmployee.where(pay_period_id: pay_period.id).select(:employee_id))
    on_run.or(scope.where(employee_id: active.select(:id)))
  end

  # Clock subjects whose native time can hold a committed run that has no
  # commit seal, or that a release confirmation compares (design 2.2). For a
  # regular run: every clock subject in the company, whatever the worker's
  # status today, except workers explicitly excluded from the run who have no
  # paycheck on it. Other runs: subjects_scope (workers paid on the run).
  def self.release_scope(pay_period)
    return subjects_scope(pay_period) unless pay_period.regular_cycle? && pay_period.regular_run?

    on_run = PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id)
    excluded = PayPeriodExcludedEmployee.where(pay_period_id: pay_period.id).where.not(employee_id: on_run)
    TimekeepingClockSubject.where(company_id: pay_period.company_id).where.not(employee_id: excluded.select(:employee_id))
  end

  # The payment hold rule setting. Unknown values read as off.
  def self.hold_rule
    value = ENV.fetch(HOLD_RULE_ENV, "off").to_s.strip.downcase
    HOLD_RULE_MODES.include?(value) ? value : "off"
  end

  def self.rule_on?
    hold_rule == "on"
  end

  # Whether the company has ever had Phone clock on, or has any clock subject.
  # Under the new rule, a company with neither keeps the fence's early return.
  def self.release_fence_locks?(company_id)
    CompanyModuleSwitch.where(company_id: company_id, key: ModuleSwitch::PHONE_CLOCK_KEY).exists? ||
      TimekeepingClockSubject.where(company_id: company_id).exists?
  end

  # Whether a committed run needs a release check at all.
  def self.release_gate?(pay_period)
    return false unless pay_period&.persisted?

    new(pay_period).release_gate?
  end

  # Shifts dated in the range, shifts whose raw or corrected clock interval
  # overlaps it (an overnight shift that began the day before), and shifts a
  # correction moves into it. `subject_ids` may be an array or a subquery.
  # `with_work_only` leaves out a shift whose only tie to the range is a raw or
  # corrected clock-out date: one that ends at the opening midnight pays nothing in it.
  def self.shifts_touching_dates(company_id, subject_ids, starts_on, ends_on, with_work_only: false)
    window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(starts_on)
    _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(ends_on)
    shifts = TimekeepingShift.where(company_id: company_id, clock_subject_id: subject_ids)
    overlapping = shifts.overlapping_raw_or_effective_interval(window_start, window_end).pluck("timekeeping_shifts.id")
    corrected_out_clause = with_work_only ? "" : " OR corrected_clock_out_work_date BETWEEN :from AND :to"
    corrected = TimekeepingShiftCorrection.where(company_id: company_id, clock_subject_id: subject_ids)
      .where("corrected_clock_in_work_date BETWEEN :from AND :to#{corrected_out_clause}", from: starts_on, to: ends_on)
      .select(:shift_id)
    clock_out_clause = with_work_only ? "" : "OR clock_out_work_date BETWEEN :from AND :to "
    shifts.where("clock_in_work_date BETWEEN :from AND :to #{clock_out_clause}OR id IN (:corrected) " \
      "OR id IN (:overlapping)", from: starts_on, to: ends_on, corrected: corrected, overlapping: overlapping.presence || [ 0 ])
  end

  # A seal's source digest as a record of `version` would have computed it,
  # so a seal from before evidence version 2 or 3 compares with one from after.
  # A version 3 seal records its earlier versions' digests.
  def self.source_digest_as_of(seal, version)
    return seal.source_digest if seal.evidence.to_h["version"].to_i <= version.to_i

    recorded = seal.evidence["version_#{version.to_i}_source_digest"]
    return recorded if recorded

    rows = seal.entries.reject { |row| VERSION_2_KINDS.include?(row["kind"]) }
    Digest::SHA256.hexdigest(JSON.generate([ "native_time_v1", seal.company_id, seal.spanning_started_on.iso8601,
      seal.material_ended_on.iso8601, rows.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] } ]))
  end

  # True when this code leaves converted AIRE history out of holds and out of
  # version 4 seals that exclude it (design 2.5). Timekeeping::GoLiveGuard
  # keeps Phone clock off for AIRE companies until this returns true; the
  # evidence version alone does not lift that block.
  def self.excludes_converted_history?
    EVIDENCE_VERSION >= 4 && ConvertedHistory::FINGERPRINT_KINDS.key?(ConvertedHistory::FINGERPRINT_VERSION)
  end

  # The exclude_converted_history value a seal was made with: its stored
  # value from version 4 on (anything else, including a missing field, is
  # returned as is so the comparison fails closed), false before version 4.
  def self.stored_exclusion(seal)
    evidence = seal.evidence.to_h
    return false if evidence["version"].to_i < 4

    evidence.key?(EXCLUSION_KEY) ? evidence[EXCLUSION_KEY] : :missing
  end

  # Evidence rows for the given shifts (used by ConvertedHistory fingerprints).
  def self.shift_evidence_rows(company_id, shifts, employee_by_subject, owners = {})
    new(PayPeriod.new(company_id: company_id)).send(:shift_entries, shifts, employee_by_subject, {}, owners)
  end

  def self.applies?(pay_period)
    return false unless pay_period&.persisted?

    subjects_scope(pay_period).exists?
  end

  # Read-only check used by every payment-release action through
  # PayrollItem#ensure_financial_source_payment_ready!. Inside a
  # fence_release! block the fenced verification already covers it.
  def self.require_release_ready!(pay_period)
    return unless pay_period&.committed?
    return if release_verified?(pay_period)

    freshness = new(pay_period)
    return unless freshness.release_gate?

    freshness.verify_for_release!
  end

  # The plain reason payment release is on hold, for queues and lists.
  def self.release_blocker(pay_period)
    release_hold(pay_period)&.fetch(:message)
  end

  # The same decision with its code: { message:, code: } or nil. The code is
  # the StaleError's (payroll_source_unconfirmed, payroll_source_changed,
  # payroll_source_missing_seal, payroll_source_unsealed), nil for any other
  # refusal. The message is exactly release_blocker's.
  def self.release_hold(pay_period)
    require_release_ready!(pay_period)
    nil
  rescue Error => e
    { message: e.message, code: (e.code if e.respond_to?(:code)) }
  end

  # Opens the release fence at the start of a payment-release transaction,
  # before any paycheck row lock, then verifies under that fence once. With a
  # block, every paycheck check inside it reuses that one verification.
  def self.fence_release!(pay_period, &block)
    raise Error, "Payment release must run inside a transaction" unless ApplicationRecord.connection.transaction_open?
    unless pay_period&.committed? && !release_verified?(pay_period, fenced: true)
      return block&.call
    end

    if rule_on?
      fence_locked_first!(pay_period)
    elsif release_gate?(pay_period)
      company = Company.find(pay_period.company_id)
      OrganizationLock.acquire!(company.organization_id, mode: "FOR KEY SHARE")
      Company.lock.find(pay_period.company_id)
      locked_period = PayPeriod.lock.find(pay_period.id)
      new(locked_period).verify_for_release!(lock: true)
    end
    with_release_verified(pay_period, :fenced, &block) if block
  end

  # The new rule decides from time that may have been recorded a moment ago,
  # so it locks first (Organization, Company, PayPeriod through
  # CheckWriteLock, which also refuses a company moved to another
  # organization) and then decides, reading uncached. Phone clock, kiosk and
  # assignment writers take the Company row before inserting a subject or
  # shift, so the print either sees the shift or the shift waits for it.
  def self.fence_locked_first!(pay_period)
    return unless release_fence_locks?(pay_period.company_id)

    CheckWriteLock.lock!(company_id: pay_period.company_id, pay_period_ids: [ pay_period.id ])
    ApplicationRecord.uncached do
      freshness = new(PayPeriod.find(pay_period.id))
      freshness.verify_for_release!(lock: true) if freshness.release_gate?
    end
  end
  private_class_method :fence_locked_first!

  # Unlocked read-only verification, once for the block, for checks made
  # before a fenced step (for example, before rendering a check package).
  def self.check_release!(pay_period, &block)
    return block&.call if !pay_period&.committed? || release_verified?(pay_period)

    freshness = new(pay_period)
    freshness.verify_for_release! if freshness.release_gate?
    with_release_verified(pay_period, :checked, &block) if block
  end

  def self.release_verified?(pay_period, fenced: false)
    level = Thread.current[RELEASE_VERIFIED_KEY]&.[](pay_period.id)
    fenced ? level == :fenced : level.present?
  end

  def self.with_release_verified(pay_period, level)
    verified = (Thread.current[RELEASE_VERIFIED_KEY] ||= {})
    previous = verified[pay_period.id]
    verified[pay_period.id] = level unless previous == :fenced
    begin
      yield
    ensure
      previous ? verified[pay_period.id] = previous : verified.delete(pay_period.id)
    end
  end
  private_class_method :with_release_verified

  # `hold_rule` overrides the setting, for the shadow report only.
  def initialize(pay_period, hold_rule: nil)
    @pay_period = pay_period
    @hold_rule = hold_rule.nil? ? self.class.hold_rule : hold_rule.to_s
  end

  attr_reader :pay_period, :hold_rule

  def rule_on?
    hold_rule == "on"
  end

  def applies?
    return @applies if defined?(@applies)

    @applies = self.class.applies?(pay_period)
  end

  # Whether a committed run needs a release check (design 2.1). A commit seal
  # keeps applies?. A confirmation is always checked, whatever the setting, so
  # a run confirmed while the rule was on is never held with no way out. With
  # the rule off and no confirmation, this is applies?, as before W-F.
  def release_gate?
    return applies? if commit_seal
    return true if release_confirmation_seal

    rule_on? ? release_scope.exists? : applies?
  end

  # Status and plans also serve approved runs, which keep applies?.
  def source_gate?
    pay_period.committed? ? release_gate? : applies?
  end

  # The subjects a seal is compared over. The wide scope only for a
  # confirmation, or for an unsealed committed run under the new rule.
  # Approval and commit seals keep the scope they were made with.
  def scope_for(seal)
    return release_scope if seal&.stage == CONFIRMATION_STAGE
    return release_scope if seal.nil? && pay_period.committed? && rule_on?

    subjects_scope
  end

  def release_scope
    self.class.release_scope(pay_period)
  end

  # Why the new rule holds a committed run that has no commit seal or
  # confirmation, or nil when it doesn't (design 2.1, rules 2-5).
  def missing_seal_hold_code
    return "payroll_source_missing_seal" if paid_from_native_time?
    return if pays_no_hours?

    "payroll_source_unconfirmed" if native_time_in_window?(release_scope)
  end

  # Paid from native time (design 2.1 rule 2), the same test as
  # Timekeeping::Cutover::LastLegacyCloseVerifier.
  def paid_from_native_time?
    items = PayrollItem.where(pay_period_id: pay_period.id)
    items.where(hours_source_key: Timekeeping::NativePayApply::SOURCE_KEY)
      .or(items.where(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)).exists? ||
      NativeTimePayApplication.where(pay_period_id: pay_period.id).exists? ||
      PayrollTimeAllocation.native_clock.where(payroll_item_id: items.select(:id)).exists?
  end

  # A bonus, commission, tips or adjustment run that pays no hours at all
  # (design 2.3). Unreadable or malformed hours count as hours.
  def pays_no_hours?
    return false unless NO_HOURS_PURPOSES.include?(pay_period.run_purpose)
    return false if paid_from_native_time?

    items = PayrollItem.where(pay_period_id: pay_period.id)
    rows = items.pluck(:hours_worked, :overtime_hours, :holiday_hours, :pto_hours, :custom_columns_data)
    return false unless rows.all? do |row|
      row.first(4).all? { |hours| hours.nil? || hours.to_d.zero? } && no_bucket_hours?(row.last)
    end

    !CertifiedPayrollTimeEntry.where(pay_period_id: pay_period.id).exists? &&
      !PayrollTimeAllocation.where(payroll_item_id: items.select(:id)).exists?
  end

  # Counted native time in the evidence window, from its first workweek day
  # through the period end (design 2.2): a shift that is not undone or
  # withdrawn (open and denied shifts count), or a current native worksheet
  # day with hours. Days after the period end never start a hold here (2.8).
  # Unedited converted shifts, and days projected only from them, don't count.
  def native_time_in_window?(scope)
    subject_ids = scope.pluck(:id)
    return false if subject_ids.empty?

    span_start = workweek_start(pay_period.start_date)
    shifts = self.class.shifts_touching_dates(pay_period.company_id, subject_ids, span_start, pay_period.end_date)
    counted_ids = shifts.where.not(status: TimekeepingShift::UNCOUNTED_STATUSES).pluck(:id)
    # Unedited converted AIRE history is time AIRE already paid (2.5 item 1).
    converted = ConvertedHistory.unedited_shift_ids(pay_period.company_id, counted_ids)
    return true if counted_ids.any? { |id| !converted.include?(id) }

    employee_ids = TimekeepingClockSubject.where(id: subject_ids).where.not(employee_id: nil).select(:employee_id)
    records = DailyTimeRecord.current.native_clock
      .where(company_id: pay_period.company_id, employee_id: employee_ids, work_date: span_start..pay_period.end_date)
      .where("actual_worked_hours > 0").to_a
    return false if records.empty?

    converted_days = ConvertedHistory.converted_daily_record_ids(pay_period.company_id, records)
    records.any? { |record| !converted_days.include?(record.id) }
  end

  # The confirmation that clears a committed run with no commit seal, if any.
  # PR 2 adds the stage to the table; until then none can exist.
  def release_confirmation_seal
    PayrollSourceSeal.where(company_id: pay_period.company_id, pay_period_id: pay_period.id, stage: CONFIRMATION_STAGE)
      .order(id: :desc).first
  end

  # The current evidence at EVIDENCE_VERSION, counting converted history.
  # Use #view (or Evidence#as_of with a record's stored value) to compare it
  # with a seal.
  # An old_clock_hours entry's fingerprint for these facts.
  def self.old_clock_fingerprint(facts) = Digest::SHA256.hexdigest(JSON.generate(facts))[0, 32]

  def evidence(lock: false, subjects: nil)
    subjects = (subjects || subjects_scope).order(:id)
    subjects = subjects.lock("FOR SHARE") if lock
    subjects = subjects.to_a
    employee_by_subject = subjects.to_h { |subject| [ subject.id, subject.employee_id ] }
    employee_ids = employee_by_subject.values.compact.uniq
    period_end = pay_period.end_date
    span_start = workweek_start(pay_period.start_date)
    span_end = workweek_start(period_end) + 6.days
    # Version 2 counted every worker's time after the period end once any
    # worker on the run had a verified weighted profile.
    legacy_material_end = weighted_mixed_rate_employee_ids(employee_ids, span_start, span_end).any? ? span_end : period_end
    # Worksheet days in the last workweek through the period end that are
    # converted history (version 4 with the exclusion leaves them out).
    converted_record_ids = converted_trailing_record_ids(employee_ids, span_end)
    material_ids = trailing_material_employee_ids(employee_ids, span_end)
    excluded_material_ids = if converted_record_ids.empty?
      material_ids
    else
      trailing_material_employee_ids(employee_ids, span_end, skip_record_ids: converted_record_ids)
    end
    material_end = material_ids.any? ? span_end : period_end
    excluded_material_end = excluded_material_ids.any? ? span_end : period_end

    fetched_end = [ legacy_material_end, material_end, excluded_material_end ].max
    shifts = shifts_for(subjects.map(&:id), span_start, fetched_end)
    trailing_ids = fetched_end > period_end ? trailing_shift_ids(subjects, shifts, span_start) : Set.new
    stamps = {}
    owners = {}
    rows = shift_entries(shifts.reject { |shift| trailing_ids.include?(shift.id) }, employee_by_subject, stamps, owners)
    trailing_rows = shift_entries(shifts.select { |shift| trailing_ids.include?(shift.id) }, employee_by_subject, stamps, owners)

    # The workweek start and overtime thresholds decide how hours split into
    # regular and overtime pay. A later setting that ends after the span is the
    # same setting for this run.
    CompanyWorkweek.where(company_id: pay_period.company_id)
      .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", span_end, span_start).order(:id).each do |row|
        rows << entry("workweek", row.id, nil, row.effective_on, [
          row.effective_on.iso8601, (row.ends_on.iso8601 if row.ends_on && row.ends_on < span_end),
          row.starts_on_weekday, row.starts_at_minutes, row.timezone,
          row.weekly_overtime_threshold_hours&.to_d&.to_s("F"), row.daily_overtime_threshold_hours&.to_d&.to_s("F")
        ])
        stamps[rows.last.fetch("key")] = row.updated_at
      end

    old_clock_entries(employee_ids, stamps).each { |row| rows << row }

    native_rows = []
    native_records = {}
    if employee_ids.any?
      DailyTimeRecord.current.native_clock
        .where(company_id: pay_period.company_id, employee_id: employee_ids,
          work_date: span_start..fetched_end)
        .order(:employee_id, :work_date, :id).each do |row|
          native_rows << entry("daily_record", row.id, row.employee_id, row.work_date, [
            row.revision, row.supersedes_id, row.projection_fingerprint, row.actual_worked_hours&.to_d&.to_s("F")
          ])
          native_records[native_rows.last.fetch("key")] = row
          stamps[native_rows.last.fetch("key")] = row.updated_at
          (row.work_date > period_end ? trailing_rows : rows) << native_rows.last
        end
    end

    build = lambda do |included, ends_on, version, digest_value|
      included = included.sort_by { |row| row.fetch("key") }
      keys = included.to_set { |row| row.fetch("key") }
      native = native_rows.select { |row| keys.include?(row.fetch("key")) }
      Evidence.new(
        version: version,
        payable_revision_digest: payable_revision_digest,
        source_digest: digest_value.call(included, ends_on),
        version_1_source_digest: source_digest_for(included.reject { |row| VERSION_2_KINDS.include?(row.fetch("kind")) },
          span_start, ends_on),
        native_manifest_digest: (digest(native.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] }) if native.any?),
        source_watermark_at: included.filter_map { |row| stamps[row.fetch("key")] }.max,
        spanning_started_on: span_start,
        spanning_ended_on: span_end,
        material_ended_on: ends_on,
        entries: included
      )
    end
    v1_digest = ->(included, ends_on) { source_digest_for(included, span_start, ends_on) }
    legacy = build.call(legacy_material_end > period_end ? rows + trailing_rows : rows, legacy_material_end, 2, v1_digest)
    # Version 3 runs past the period end only as far as counted rows do, so a
    # worker starting to count with no time after the period end yet (a later
    # rate change, say) changes nothing until such time is recorded.
    counted = trailing_rows.select { |row| material_ids.include?(row["employee_id"]) }
    version_3 = build.call(rows + counted, counted.any? ? material_end : period_end, 3, v1_digest).tap do |current|
      current.version_1_source_digest = legacy.version_1_source_digest
      current.legacy = legacy
    end

    # Version 4: the same rows with converted history counted (false, and the
    # fail-closed nil), or left out (true).
    converted_keys = converted_evidence_keys(shifts, owners, native_records)
    kept = ->(row) { !converted_keys.include?(row.fetch("key")) }
    excluded_counted = trailing_rows.select { |row| excluded_material_ids.include?(row["employee_id"]) && kept.call(row) }
    variants = {}
    variants[false] = build.call(rows + counted, version_3.material_ended_on, 4,
      ->(included, ends_on) { source_digest_v4(included, span_start, ends_on, false) })
    variants[nil] = build.call(rows + counted, version_3.material_ended_on, 4,
      ->(included, ends_on) { source_digest_v4(included, span_start, ends_on, nil) })
    variants[true] = build.call(rows.select(&kept) + excluded_counted, excluded_counted.any? ? excluded_material_end : period_end, 4,
      ->(included, ends_on) { source_digest_v4(included, span_start, ends_on, true) })
    variants.each do |flag, variant|
      variant.exclude_converted_history = flag
      variant.version_1_source_digest = legacy.version_1_source_digest
      variant.legacy = version_3
      variant.variants = variants
    end
    variants.fetch(false)
  end

  # The current evidence as `seal` compares it: at the seal's version, with
  # its stored exclude_converted_history. With no seal, as a new record made
  # now would see it (a confirmation, or the status of an unsealed run).
  def view(current, seal)
    return current.as_of(EVIDENCE_VERSION, exclude_converted_history: decided_exclusion) unless seal

    current.as_of(seal_version(seal), exclude_converted_history: self.class.stored_exclusion(seal))
  end

  # Whether a new record made now leaves converted history out (design 2.5
  # item 4): yes, unless the run is paid from native time or its period is
  # native-owned (the ownership fence enforces from a date on or before the
  # run's start).
  def decided_exclusion
    return @decided_exclusion if defined?(@decided_exclusion)

    @decided_exclusion = !paid_from_native_time? && !native_owned_period?
  end

  def native_owned_period?
    fence = TimekeepingPeriodOwnershipFence.find_by(company_id: pay_period.company_id)
    fence.present? && fence.enforcing? && pay_period.start_date >= fence.native_effective_on
  end

  def seal_predecessor(stage)
    case stage
    when "client_approval" then staff_seal
    when "commit" then approval_seal || staff_seal
    end
  end

  # A client approval or commit seal takes the value of the approval seal it
  # follows, so their digests compare. Seals before version 4 count converted
  # history. A new value is chosen only when there is no earlier seal.
  def exclusion_for_seal(stage, previous: seal_predecessor(stage))
    return decided_exclusion unless previous

    value = self.class.stored_exclusion(previous)
    [ true, false ].include?(value) ? value : false
  end

  # Called inside the locked approval or commit transaction.
  def seal!(stage:, actor:, at: Time.current, review_package: nil)
    return unless applies?

    previous = seal_predecessor(stage)
    # Finish an approval already in progress using its evidence version.
    # Promoting it would write a v4 legacy seal that counts converted time
    # and fails Last Legacy Close. A new staff approval starts a v4 lineage.
    version = previous && seal_version(previous).in?(1..3) ? seal_version(previous) : EVIDENCE_VERSION
    flag = exclusion_for_seal(stage, previous: previous)
    readings = evidence(lock: true)
    current = readings.as_of(version, exclude_converted_history: flag)
    payload = { "version" => version, "entries" => current.entries, "version_1_source_digest" => current.version_1_source_digest }
    payload["version_2_source_digest"] = readings.as_of(2).source_digest if version >= 3
    if version >= 4
      payload[EXCLUSION_KEY] = flag
      payload["version_3_source_digest"] = readings.as_of(3).source_digest
    end
    PayrollSourceSeal.create!(
      company_id: pay_period.company_id,
      pay_period_id: pay_period.id,
      payroll_review_package: review_package,
      stage: stage,
      payable_revision_digest: current.payable_revision_digest,
      source_digest: current.source_digest,
      native_manifest_digest: current.native_manifest_digest,
      source_watermark_at: current.source_watermark_at,
      spanning_started_on: current.spanning_started_on,
      spanning_ended_on: current.spanning_ended_on,
      material_ended_on: current.material_ended_on,
      evidence: payload,
      sealed_by: actor&.persisted? ? actor : nil,
      sealed_at: at
    )
  end

  # A run holding Payroll time hours (p2.11) must still match the native time
  # those hours were applied from, still be priced at the reviewed rate, and
  # the authorization the application recorded must still be active. Approval
  # seals whatever evidence exists at that moment, so without this check, time
  # edited after the apply would be sealed as fresh while the paycheck still
  # held the old hours.
  def verify_applied_payroll_time!
    code, message, current = applied_time_problem(lock: true)
    return unless code

    details = current ? state_details(nil, current) : { pay_period_id: pay_period.id }
    raise StaleError.new(code, message, details)
  end

  # The same decision without raising, for the status shown before commit.
  # Returns [code, message, evidence] or nil when the applied time is current.
  def applied_time_problem(lock: false, current: nil)
    items = PayrollItem.where(pay_period_id: pay_period.id, hours_source_key: Timekeeping::NativePayApply::SOURCE_KEY)
    return unless items.exists?

    application = NativeTimePayApplication.where(pay_period_id: pay_period.id).order(:id).last
    return [ "payroll_time_stale", APPLIED_TIME_STALE_MESSAGE, nil ] unless application

    recorded = NativeTimePayAuthorization.find_by(id: application.native_time_pay_authorization_id)
    if (problem = authorization_problem(Company.find(pay_period.company_id), recorded))
      return problem
    end

    if pay_changed_since_apply?(items, application)
      return [ "payroll_time_stale", APPLIED_TIME_PAY_CHANGED_MESSAGE, nil ]
    end

    superseded = PayrollTimeAllocation.native_clock.joins(:daily_time_record)
      .where(payroll_item_id: items.select(:id)).where.not(daily_time_records: { superseded_at: nil }).exists?
    current = (current || evidence(lock: lock)).as_of(application.evidence["source_evidence_version"] || 1)
    return unless superseded || application.source_digest != current.source_digest

    [ "payroll_time_stale", APPLIED_TIME_STALE_MESSAGE, current ]
  end

  # The authorization an application recorded must still cover this run, for
  # the same companies Payroll time may apply for (a demo, or an opted-in real
  # company: Timekeeping::NativePayApply.company_eligible?). Nil when it does.
  def authorization_problem(company, recorded)
    eligible = Timekeeping::NativePayApply.company_eligible?(company)
    return if eligible && recorded&.covers?(pay_period.start_date, pay_period.end_date)

    reauthorized = eligible && NativeTimePayAuthorization.covering(company.id, pay_period.start_date, pay_period.end_date)
    return [ "payroll_time_not_authorized", APPLIED_TIME_UNAUTHORIZED_MESSAGE, nil ] unless reauthorized

    [ "payroll_time_stale", APPLIED_TIME_REAUTHORIZED_MESSAGE, nil ]
  end

  # Calculate Payroll prices an hourly (or hourly contractor) paycheck from
  # today's pay setup. The hours were reviewed at the rate and pay basis the
  # application recorded, so a changed rate or pay basis (on the paycheck or
  # the worker's period-end compensation) needs a new review and apply.
  # A multi-rate paycheck must also still hold each rate bucket the
  # application recorded: the same rate, hours and exact pay, so hours moved
  # between rates (same totals) still need a new review.
  def pay_changed_since_apply?(items, application)
    lines = application.lines.select { |line| line["outcome"].in?(%w[applied unchanged]) }.index_by { |line| line["employee_id"] }
    employees = Employee.where(company_id: pay_period.company_id, id: items.select(:employee_id))
      .preload(:employee_compensation_changes).index_by(&:id)
    items.any? do |item|
      line = lines[item.employee_id]
      # Applications before contractor support recorded no pay basis: hourly.
      recorded_basis = line&.fetch("employment_type", "hourly")
      # The calculator follows the worker's period-end pay basis, which can
      # change without the paycheck's own employment_type moving with it. A
      # contractor is paid from the applied hours only while paid by the hour.
      current = employees[item.employee_id]&.payroll_compensation_on(pay_period.end_date)
      line.nil? || item.employment_type != recorded_basis || current&.employment_type != recorded_basis ||
        (recorded_basis == "contractor" && current.contractor_pay_type != "hourly") ||
        item.pay_rate.to_d != line["pay_rate"].to_d ||
        Timekeeping::NativePayApply.saved_buckets(item.wage_rate_hours) !=
          Timekeeping::NativePayApply.saved_buckets(line["wage_rate_hours"])
    end
  end

  def verify_for_client_approval!
    return unless applies?

    verify_against!(staff_seal, stage: "staff_approval", allow_disposition: true)
  end

  # The StaleError a client approval would hit right now, read without row
  # locks, or nil when it would pass. For the run board and reminders
  # (PayrollReview::ClientDecisionStage), never to guard a write.
  def client_approval_problem
    return unless applies?

    verify_against!(staff_seal, stage: "staff_approval", allow_disposition: true, lock: false)
    nil
  rescue StaleError => e
    e
  end

  def verify_for_commit!
    return unless applies?

    verify_against!(approval_seal, stage: approval_stage, allow_disposition: true)
  end

  def verify_for_release!(lock: false)
    seal = release_seal
    unless seal
      raise StaleError.new("payroll_source_unsealed", UNSEALED_RELEASE_MESSAGE, state_details(nil, nil)) unless rule_on?

      return verify_missing_release_seal!(lock: lock)
    end
    return seal if rule_on? && pays_no_hours?

    current = view(evidence(lock: lock, subjects: scope_for(seal)), seal)
    return seal if covered?(seal, current.source_digest)

    raise StaleError.new("payroll_source_changed", STALE_RELEASE_MESSAGE, state_details(seal, current))
  end

  # The seal the current state is checked against. While a required client
  # approval is still pending, Cornerstone's approval seal is the reference,
  # so a change after staff approval is visible and can get a plan.
  def reference_seal
    return release_seal if pay_period.committed?
    return unless pay_period.approved?
    return staff_seal unless client_approval_required?

    current_review_package&.approved? ? client_seal : staff_seal
  end

  def status_payload
    awaiting = awaiting_delivery
    awaiting_fields = { "accepted_corrections_awaiting_delivery" => awaiting, "awaiting_delivery_count" => awaiting.size }
    # Which setting decided this payload, so the UI can tell the modes apart.
    awaiting_fields["hold_rule"] = hold_rule
    not_applicable = { "applies" => false, "state" => "not_applicable" }.merge(awaiting_fields)
    return not_applicable unless source_gate?

    seal = reference_seal
    # The new rule: a committed run with no seal that it would not hold
    # (no native time in its window, or no hours paid) reads as before
    # time tracking.
    hold_code = (missing_seal_hold_code if seal.nil? && pay_period.committed? && rule_on?)
    return not_applicable if seal.nil? && pay_period.committed? && rule_on? && hold_code.nil?

    current = evidence(subjects: scope_for(seal))
    stage = seal&.stage || (pay_period.committed? ? "commit" : approval_stage)
    applied_current = current
    current = view(current, seal)
    state, code, message = status_for(seal, current, stage, hold_code: hold_code)
    deadline = plan_deadline(seal)
    # Payroll time that lost its authorization, or no longer matches what was
    # applied, blocks commit with the same decision the locked commit makes.
    applied_problem = (applied_time_problem(current: applied_current) if pay_period.approved? && !pay_period.committed?)
    state, code, message = [ "stale", applied_problem[0], applied_problem[1] ] if applied_problem
    payable_items = confirmation_payable_items(current) if code == "payroll_source_unconfirmed"
    {
      "applies" => true,
      "state" => state,
      "code" => code,
      "message" => message,
      "stage" => stage,
      "stage_label" => STAGE_LABELS[stage],
      "commit_allowed" => !pay_period.committed? && pay_period.approved? && state.in?(%w[fresh covered]) && applied_problem.nil?,
      "release_allowed" => pay_period.committed? && state.in?(%w[fresh covered confirmed]),
      "disposition_allowed" => seal.present? && state == "stale" && code == "payroll_source_changed",
      "confirm_allowed" => code == "payroll_source_unconfirmed" && !pay_period.voided?,
      "sealed_at" => seal&.sealed_at&.iso8601,
      "sealed_by_name" => seal&.sealed_by&.name,
      "sealed_watermark_at" => seal&.source_watermark_at&.iso8601(6),
      "current_watermark_at" => current.source_watermark_at&.iso8601(6),
      "spanning_started_on" => current.spanning_started_on.iso8601,
      "spanning_ended_on" => current.spanning_ended_on.iso8601,
      "material_ended_on" => current.material_ended_on.iso8601,
      "expected_source_digest" => payable_items ? confirmation_digest(current, payable_items) : current.source_digest,
      "today" => PayrollBusinessClock.today.iso8601,
      "latest_deliver_by" => deadline.latest.iso8601,
      "original_payday_passed" => deadline.original_payday_passed?,
      "paying_paths" => PayrollLateCorrectionDisposition::PAYING_PATHS.map do |path|
        { "key" => path, "label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(path) }
      end,
      "eligible_target_pay_periods" => eligible_target_pay_periods(current).map { |target| present_target(target) },
      "changes" => seal ? present_changes(uncovered_changes(seal, current)) : [],
      "dispositions" => dispositions.map { |row| present_disposition(row) },
      "confirmation_workers" => payable_items ? confirmation_workers(current, payable_items) : [],
      "confirmation" => (present_confirmation(seal) if seal&.stage == CONFIRMATION_STAGE)
    }.merge(awaiting_fields)
  end

  # Records an approved, timely plan to pay a late change through one later
  # payroll. Runs under the same fence as commit and payment release.
  def record_disposition!(actor:, expected_source_digest:, paying_path:, deliver_by:, reason:, target_pay_period_id: nil)
    raise InvalidDisposition, "Exit Sign in as before approving a late-correction plan." if Current.view_as_grant
    disposition = nil
    ModuleSwitch.with_open_locks(pay_period.company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS) do
      pay_period.lock!
      reset_memos!
      raise InvalidDisposition, "This payroll has no native time to plan for." unless source_gate?
      validate_disposition_actor!(actor, "approve a late-correction plan")

      seal = reference_seal
      unless seal
        raise InvalidDisposition, "Approve this payroll first. Before approval, recalculate to include the change."
      end

      current = view(evidence(lock: true, subjects: scope_for(seal)), seal)
      unless ActiveSupport::SecurityUtils.secure_compare(current.source_digest, expected_source_digest.to_s)
        raise StaleError.new("payroll_source_changed_again",
          "Time changed again while you were reviewing. Reload the changes and review them again.",
          state_details(seal, current))
      end
      base = chain_end(seal)
      raise StaleError.new("payroll_source_changed_again", PLAN_ALREADY_RECORDED_MESSAGE, state_details(seal, current)) if base == current.source_digest

      path = paying_path.to_s
      unless PayrollLateCorrectionDisposition::PAYING_PATHS.include?(path)
        raise InvalidDisposition, "Choose which payroll pays this change."
      end
      due = parse_date!(deliver_by)
      latest = plan_deadline(seal).latest
      if due < PayrollBusinessClock.today || due > latest
        raise InvalidDisposition,
          "Pay the change by the next regular payday (#{latest.strftime('%b %-d, %Y')}) or sooner. A later date is not timely."
      end
      changes = uncovered_changes(seal, current)
      raise InvalidDisposition, "No time changes need a plan." if changes.empty?
      target = resolve_target!(target_pay_period_id, path, due, employee_ids: changes.filter_map { |row| row["employee_id"] },
        observed_watermark_at: current.source_watermark_at)

      disposition = PayrollLateCorrectionDisposition.create!(
        company_id: pay_period.company_id,
        pay_period: pay_period,
        payroll_source_seal: seal,
        base_source_digest: base,
        observed_source_digest: current.source_digest,
        observed_watermark_at: current.source_watermark_at,
        paying_path: path,
        deliver_by: due,
        target_pay_period: target,
        changes_summary: changes,
        reason: reason.to_s.strip,
        approved_by: actor,
        approved_at: Time.current
      )
      AuditLog.record!(user: actor, company_id: pay_period.company_id,
        action: "payroll_source.late_correction_disposition", event_category: "payroll",
        record_type: "PayrollLateCorrectionDisposition", record_id: disposition.id,
        metadata: { pay_period_id: pay_period.id, seal_id: seal.id, seal_stage: seal.stage, paying_path: path,
          deliver_by: due.iso8601, target_pay_period_id: target&.id, change_count: changes.size,
          base_source_digest: base, observed_source_digest: current.source_digest })
    end
    disposition
  rescue ActiveRecord::RecordNotUnique
    raise StaleError.new("payroll_source_changed_again", PLAN_ALREADY_RECORDED_MESSAGE, {})
  rescue ActiveRecord::RecordInvalid => e
    raise InvalidDisposition, e.record.errors.full_messages.join(", ")
  end

  # An Organization Admin's statement, for a committed run held with
  # payroll_source_unconfirmed, of which workers' native time on its dates
  # this payroll already paid and which is still owed (W-F 3.2-3.5). The
  # baseline holds the "already paid" workers' evidence rows and the company
  # workweek rows, so "still owed" rows read as added and the existing
  # late-correction plan assigns them a payer. Append-only, no undo.
  #
  # Lock order (class header): Organization, Company, module switches,
  # PayPeriod, acting User, clock subjects. Everything is recomputed under
  # those locks before the insert.
  def confirm_release!(actor:, expected_source_digest:, decisions:, reason:, idempotency_key:)
    unless rule_on?
      raise ConfirmationError.new("not_found", "Not found.", status: :not_found)
    end
    raise ConfirmationError.new("impersonated", "Exit Sign in as before confirming payroll time.", status: :forbidden) if Current.view_as_grant

    key = idempotency_key.to_s
    unless PayrollSourceSeal::IDEMPOTENCY_KEY_PATTERN.match?(key)
      raise ConfirmationError.new("invalid_idempotency_key", "Your answers couldn't be sent, so nothing was saved. Try again.")
    end
    text = reason.to_s.strip
    unless text.length.between?(10, 1000)
      raise ConfirmationError.new("invalid_reason", "Explain the decision in 10 to 1,000 characters.")
    end
    chosen = normalize_decisions!(decisions)
    expected = expected_source_digest.to_s
    fingerprint = digest([ "payroll_source_confirmation_v1", pay_period.id, expected, chosen.sort.to_a, text ])

    seal = nil
    replayed = false
    ModuleSwitch.with_open_locks(pay_period.company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS) do
      pay_period.lock!
      reset_memos!
      validate_confirmation_actor!(actor)

      existing = PayrollSourceSeal.find_by(company_id: pay_period.company_id, idempotency_key: key)
      if existing
        unless existing.pay_period_id == pay_period.id &&
            ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint.to_s, fingerprint)
          raise ConfirmationError.new("idempotency_key_reused",
            "These answers changed after they were first sent, so nothing new was saved.", status: :conflict)
        end
        seal = existing
        replayed = true
        next
      end

      if release_confirmation_seal
        raise ConfirmationError.new("payroll_time_already_confirmed",
          ALREADY_CONFIRMED_MESSAGE, status: :conflict)
      end
      unless pay_period.committed?
        raise ConfirmationError.new("confirmation_not_allowed", "Only a committed payroll's time can be confirmed.")
      end
      # Voided since the hours were shown. Checked here, not through the
      # digest: the digest covers the listed workers' paychecks, and someone
      # left off this payroll has none to change.
      if pay_period.voided?
        raise ConfirmationError.new("payroll_voided", VOIDED_CONFIRMATION_MESSAGE, status: :conflict)
      end
      if commit_seal
        raise ConfirmationError.new("confirmation_not_allowed",
          "This payroll has a time record from commit. Use a late-correction plan for any change.")
      end
      case missing_seal_hold_code
      when "payroll_source_missing_seal"
        raise ConfirmationError.new("payroll_source_missing_seal", MISSING_SEAL_RELEASE_MESSAGE)
      when nil
        raise ConfirmationError.new("nothing_to_confirm", "This payroll has no time to confirm.")
      end

      current = view(evidence(lock: true, subjects: release_scope), nil)
      payable_items = confirmation_payable_items(current, lock: true)
      unless ActiveSupport::SecurityUtils.secure_compare(confirmation_digest(current, payable_items), expected)
        raise StaleError.new("payroll_source_changed_again",
          "Time or a paycheck changed while you were reviewing, so nothing was saved.",
          state_details(nil, current))
      end
      listed = confirmation_worker_ids(current)
      missing = listed - chosen.keys
      unknown = chosen.keys - listed
      if missing.any? || unknown.any?
        raise ConfirmationError.new("decisions_mismatch",
          "Choose already paid or still owed for each listed worker, and only for them.")
      end

      seal = record_confirmation!(actor: actor, current: current, chosen: chosen, reason: text, key: key,
        fingerprint: fingerprint)
    end
    reset_memos!
    [ seal, replayed ]
  rescue ActiveRecord::RecordNotUnique
    raise ConfirmationError.new("payroll_time_already_confirmed",
      ALREADY_CONFIRMED_MESSAGE, status: :conflict)
  end

  # Links the payroll that pays an approved plan, when it did not exist yet at
  # approval. Append-only: the latest link is the plan's paying payroll.
  def link_delivery!(actor:, disposition_id:, target_pay_period_id:)
    raise InvalidDisposition, "Exit Sign in as before linking the paying payroll." if Current.view_as_grant
    delivery = nil
    ModuleSwitch.with_open_locks(pay_period.company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS) do
      pay_period.lock!
      reset_memos!
      validate_disposition_actor!(actor, "link the paying payroll")

      disposition = dispositions.find { |row| row.id.to_s == disposition_id.to_s }
      raise InvalidDisposition, "That late-correction plan was not found for this payroll." unless disposition
      unless lineage?(disposition)
        raise InvalidDisposition, "This plan was replaced when payroll was approved again. It does not need a paying payroll."
      end
      raise InvalidDisposition, "A committed payroll already pays this plan." if disposition.delivered?
      raise InvalidDisposition, "Choose the payroll that pays this change." if target_pay_period_id.blank?

      target = resolve_target!(target_pay_period_id, disposition.paying_path, disposition.deliver_by,
        employee_ids: Array(disposition.changes_summary).filter_map { |row| row["employee_id"] }, allow_late: disposition.overdue?,
        observed_watermark_at: disposition.observed_watermark_at, except_disposition: disposition)
      previous_target_id = disposition.effective_target_pay_period&.id
      raise InvalidDisposition, "This plan is already linked to that payroll." if previous_target_id == target.id

      delivery = PayrollLateCorrectionDelivery.create!(
        company_id: pay_period.company_id,
        pay_period: pay_period,
        payroll_late_correction_disposition: disposition,
        target_pay_period: target,
        linked_by: actor,
        linked_at: Time.current
      )
      AuditLog.record!(user: actor, company_id: pay_period.company_id,
        action: "payroll_source.late_correction_delivery", event_category: "payroll",
        record_type: "PayrollLateCorrectionDelivery", record_id: delivery.id,
        metadata: { pay_period_id: pay_period.id, disposition_id: disposition.id, paying_path: disposition.paying_path,
          deliver_by: disposition.deliver_by.iso8601, target_pay_period_id: target.id,
          previous_target_pay_period_id: previous_target_id, overdue: disposition.overdue? })
    end
    delivery
  rescue ActiveRecord::RecordInvalid => e
    raise InvalidDisposition, e.record.errors.full_messages.join(", ")
  end

  private

  def normalize_decisions!(decisions)
    invalid = ConfirmationError.new("invalid_decisions", "Choose already paid or still owed once for each worker.")
    decisions = decisions.to_unsafe_h if decisions.respond_to?(:to_unsafe_h)
    # A list of rows, or form-style rows keyed by index ("0" => {...}).
    rows = case decisions
    when Array then decisions
    when Hash then decisions.values
    else raise invalid
    end
    chosen = {}
    rows.each do |row|
      row = row.to_unsafe_h if row.respond_to?(:to_unsafe_h)
      raise invalid unless row.is_a?(Hash)

      row = row.stringify_keys
      employee_id = Integer(row["employee_id"].to_s, 10, exception: false)
      decision = row["decision"].to_s
      raise invalid unless employee_id && CONFIRMATION_DECISIONS.include?(decision) && !chosen.key?(employee_id)

      chosen[employee_id] = decision
    end
    raise ConfirmationError.new("invalid_decisions", "Choose already paid or still owed for each worker.") if chosen.empty?

    chosen
  end

  # Workers whose native time is in the evidence the admin reviewed.
  def confirmation_worker_ids(current)
    current.entries.filter_map { |row| row["employee_id"] unless row["kind"] == "workweek" }.uniq.sort
  end

  def record_confirmation!(actor:, current:, chosen:, reason:, key:, fingerprint:)
    baseline = current.entries.select do |row|
      row["kind"] == "workweek" || row["employee_id"].nil? || chosen[row["employee_id"]] == "already_paid"
    end
    native = baseline.select { |row| row["kind"] == "daily_record" }
    decisions = chosen.sort.map do |employee_id, decision|
      { "employee_id" => employee_id, "decision" => decision,
        "entry_keys" => current.entries.select { |row| row["employee_id"] == employee_id }.map { |row| row["key"] } }
    end
    now = Time.current
    seal = PayrollSourceSeal.create!(
      company_id: pay_period.company_id,
      pay_period_id: pay_period.id,
      stage: CONFIRMATION_STAGE,
      payable_revision_digest: current.payable_revision_digest,
      source_digest: source_digest_v4(baseline, current.spanning_started_on, current.material_ended_on,
        current.exclude_converted_history),
      native_manifest_digest: (digest(native.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] }) if native.any?),
      source_watermark_at: current.source_watermark_at,
      spanning_started_on: current.spanning_started_on,
      spanning_ended_on: current.spanning_ended_on,
      material_ended_on: current.material_ended_on,
      evidence: { "version" => EVIDENCE_VERSION, "scope" => "release", "entries" => baseline,
        EXCLUSION_KEY => current.exclude_converted_history,
        "worker_decisions" => decisions, "reviewed_source_digest" => current.source_digest },
      sealed_by: actor,
      sealed_at: now,
      confirmation_reason: reason,
      idempotency_key: key,
      request_fingerprint: fingerprint
    )
    owed = chosen.count { |_, decision| decision == "still_owed" }
    AuditLog.record!(user: actor, company_id: pay_period.company_id,
      action: "payroll_source.release_confirmed", event_category: "payroll",
      record_type: "PayrollSourceSeal", record_id: seal.id,
      metadata: { pay_period_id: pay_period.id, seal_id: seal.id, reviewed_source_digest: current.source_digest,
        baseline_source_digest: seal.source_digest, worker_count: chosen.size, already_paid_count: chosen.size - owed,
        still_owed_count: owed, entry_count: current.entries.size, baseline_entry_count: baseline.size,
        reason: reason })
    seal
  end

  def validate_confirmation_actor!(actor)
    fresh = User.lock("FOR SHARE").find_by(id: actor&.id)
    unless fresh&.active? && fresh.payroll_access_allowed? && fresh.can_access_company?(pay_period.company_id) &&
        StaffRolePolicy.allowed?(fresh, :confirm_payroll_time_source)
      raise ConfirmationError.new("forbidden", "Organization Admin access is required to confirm payroll time.",
        status: :forbidden)
    end
  end

  # Read the same payable rows for the displayed paid hours and the token the
  # administrator submits. An instrument-only void retains the payroll.
  def confirmation_payable_items(current, lock: false)
    items = pay_period.payroll_items.financially_reportable.where(employee_id: confirmation_worker_ids(current)).order(:id)
    items = items.lock("FOR SHARE") if lock
    items.select(:id, :employee_id, :hours_worked, :overtime_hours, :holiday_hours, :pto_hours,
      :custom_columns_data, :gross_pay, :net_pay, :check_number, :voided, :payment_delivery_method, :updated_at).to_a
  end

  def confirmation_digest(current, payable_items)
    rows = payable_items.map { |item| item.attributes.merge("updated_at" => iso(item.updated_at)) }
    digest([ "payroll_time_review_v1", current.source_digest, rows ])
  end

  # One row per worker with native time in the evidence the confirm screen
  # shows: dates, clocked hours, review state, and the hours this payroll
  # paid them.
  def confirmation_workers(current, payable_items)
    ids = confirmation_worker_ids(current)
    return [] if ids.empty?

    shift_ids = current.entries.filter_map { |row| row["key"].delete_prefix("shift:").to_i if row["kind"] == "shift" }
    shifts = confirmation_shift_rows(shift_ids)
    paid = payable_items.group_by(&:employee_id)
    ids.map do |employee_id|
      rows = current.entries.select { |row| row["employee_id"] == employee_id }
      own = shifts.select { |row| row[:employee_id] == employee_id }
      counted = own.reject { |row| TimekeepingShift::UNCOUNTED_STATUSES.include?(row[:status]) }
      {
        "employee_id" => employee_id,
        "employee_name" => employee_names[employee_id],
        "work_dates" => rows.filter_map { |row| row["work_date"] }.uniq.sort,
        "clocked_hours" => (counted.sum { |row| row[:worked_seconds].to_i } / 3600r).round(2).to_d.to_s("F"),
        "shift_statuses" => counted.map { |row| row[:review_status] }.tally.sort.to_h,
        "on_this_payroll" => paid.key?(employee_id),
        "paid_hours" => paid.fetch(employee_id, []).sum(BigDecimal("0")) { |item| paid_item_hours(item) }.to_s("F"),
        "entry_count" => rows.size
      }
    end
  end

  # Each shift's employee, status, worked seconds after its latest applied
  # correction, and review status from its latest decision. As
  # Timekeeping::WorkSummary#shift_status reads it, a decision made before the
  # latest correction is out of date, so the shift reads as pending, as it
  # does with no decision.
  def confirmation_shift_rows(shift_ids)
    company_id = pay_period.company_id
    shifts = TimekeepingShift.where(company_id: company_id, id: shift_ids)
      .joins(:clock_subject).pluck(:id, "timekeeping_clock_subjects.employee_id", :worked_seconds, :status)
    corrections = TimekeepingShiftCorrection.where(company_id: company_id, shift_id: shift_ids)
      .order(:shift_id, :revision_number, :id).pluck(:shift_id, :id, :revision_number, :corrected_worked_seconds)
      .to_h { |shift_id, *rest| [ shift_id, rest ] }
    decisions = TimekeepingShiftReviewDecision.where(company_id: company_id, shift_id: shift_ids)
      .order(:shift_id, :decision_number, :id).pluck(:shift_id, :review_status, :target_source_revision, :shift_correction_id)
      .to_h { |shift_id, *rest| [ shift_id, rest ] }
    shifts.map do |id, employee_id, worked_seconds, status|
      correction_id, revision, corrected_seconds = corrections[id]
      review_status, target_revision, decision_correction_id = decisions[id]
      current = review_status && target_revision == (revision || 0) && decision_correction_id == correction_id
      { employee_id: employee_id, status: status, worked_seconds: correction_id ? corrected_seconds : worked_seconds,
        review_status: current ? review_status : "pending" }
    end
  end

  # A paycheck's hours: its regular, overtime, holiday and PTO totals, or its
  # rate buckets' hours when those are larger (2.3). The buckets normally
  # repeat the totals, so taking the larger never counts hours twice.
  def paid_item_hours(item)
    totals = [ item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours ].sum(BigDecimal("0"), &:to_d)
    data = item.custom_columns_data.is_a?(Hash) ? item.custom_columns_data : {}
    buckets = Array(data["wage_rate_hours"]).sum(BigDecimal("0")) do |bucket|
      next BigDecimal("0") unless bucket.is_a?(Hash)

      NO_HOURS_BUCKET_KEYS.sum(BigDecimal("0")) do |key|
        BigDecimal(bucket[key].presence&.to_s || "0", exception: false) || BigDecimal("0")
      end
    end
    [ totals, buckets ].max
  end

  def present_confirmation(seal)
    {
      "confirmed_at" => seal.sealed_at.iso8601,
      "confirmed_by_name" => seal.sealed_by&.name,
      "reason" => seal.confirmation_reason,
      "worker_decisions" => Array(seal.evidence["worker_decisions"]).map do |row|
        row.slice("employee_id", "decision").merge("employee_name" => employee_names[row["employee_id"]])
      end
    }
  end

  def reset_memos!
    %i[@applies @dispositions @chains @lineage_start_seal @current_review_package @employee_names @decided_exclusion].each do |name|
      remove_instance_variable(name) if instance_variable_defined?(name)
    end
  end

  # The seal a committed run's release is compared against.
  def release_seal
    commit_seal || release_confirmation_seal
  end

  # Under the lock, for a committed run with neither a commit seal nor a
  # confirmation: lock the wide scope's subjects like evidence(lock: true)
  # does, then decide.
  def verify_missing_release_seal!(lock:)
    release_scope.order(:id).lock("FOR SHARE").load if lock
    code = missing_seal_hold_code
    return unless code

    raise StaleError.new(code, HOLD_MESSAGES.fetch(code), state_details(nil, nil))
  end

  # Client approval or commit with no approval seal, under the new rule
  # (design 2.7). The narrow scope is deliberate: a former worker left off
  # the run is decided at release, where an admin can confirm.
  def approval_unsealed_blocked?
    paid_from_native_time? || (!pays_no_hours? && native_time_in_window?(subjects_scope))
  end

  # Every wage-rate bucket's regular, overtime, holiday and PTO hours are
  # readable zeros. Anything else counts as hours.
  def no_bucket_hours?(custom)
    return true if custom.nil?
    return false unless custom.is_a?(Hash)

    buckets = custom["wage_rate_hours"]
    return true if buckets.nil?
    return false unless buckets.is_a?(Array)

    buckets.all? do |bucket|
      bucket.is_a?(Hash) && NO_HOURS_BUCKET_KEYS.all? { |key| zero_hours_value?(bucket[key]) }
    end
  end

  def zero_hours_value?(value)
    case value
    when nil then true
    when Numeric then value.zero?
    when String then value.strip.match?(/\A[+-]?\d+(\.\d+)?\z/) && BigDecimal(value.strip).zero?
    else false
    end
  end

  def plan_deadline(seal = reference_seal)
    PayrollLatePlanDeadline.new(pay_period, confirmed: seal&.stage == CONFIRMATION_STAGE, rule_on: rule_on?)
  end

  def subjects_scope
    self.class.subjects_scope(pay_period)
  end

  def workweek_start(date)
    weekday = CompanyWorkweek.for_date(pay_period.company_id, date)&.starts_on_weekday || 0
    date - ((date.wday - weekday) % 7).days
  end

  # Workers with a verified weighted-average profile in the span (evidence
  # version 2 ran everyone's evidence through the span end for them).
  def weighted_mixed_rate_employee_ids(employee_ids, starts_on, ends_on)
    return Set.new if employee_ids.empty?

    EmployeeWorkProfile.where(company_id: pay_period.company_id, employee_id: employee_ids)
      .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", ends_on, starts_on)
      .select(&:verified_weighted_mixed_rate?).to_set(&:employee_id)
  end

  # Workers whose time after the period end can change this run's pay: their
  # native worksheet days in the last workweek through the period end hold
  # overtime at a rate that may vary (Timekeeping::LaterWorkweekDays), the
  # same decision NativeHoursWorksheetPreview makes. A week whose days can't
  # be allocated together counts too.
  def trailing_material_employee_ids(employee_ids, span_end, skip_record_ids: Set.new)
    return Set.new if employee_ids.empty? || span_end <= pay_period.end_date

    ww_start = span_end - 6.days
    days_by_employee = DailyTimeRecord.current.native_clock
      .where(company_id: pay_period.company_id, employee_id: employee_ids, work_date: ww_start..pay_period.end_date)
      .order(:work_date, :id).reject { |record| skip_record_ids.include?(record.id) }.group_by(&:employee_id)
    return Set.new if days_by_employee.empty?

    employees = Employee.where(company_id: pay_period.company_id, id: days_by_employee.keys)
      .preload(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).index_by(&:id)
    workweek_row = CompanyWorkweek.for_date(pay_period.company_id, ww_start)
    days_by_employee.filter_map do |employee_id, records|
      day_entries = records.map do |record|
        evidence = record.projection_evidence.to_h
        exact = evidence["exact_worked_seconds_rational"]
        {
          work_date: record.work_date,
          exact_seconds: exact ? Rational(exact) : evidence["worked_seconds"].to_r,
          reported_seconds: evidence["worked_seconds"].to_i,
          exempt: evidence.dig("work_profile", "exempt") == true ||
            EmployeeWorkProfile.for_date(employee_id, record.work_date)&.pay_basis == "contractor"
        }
      end
      overtime = Timekeeping::LaterWorkweekDays.overtime_seconds_through(day_entries: day_entries, workweek_row: workweek_row)
      employee_id if overtime.nil? || Timekeeping::LaterWorkweekDays.change_earlier_pay?(
        employee: employees[employee_id], dates: ww_start..span_end, overtime_seconds: overtime
      )
    end.to_set
  end

  # Shifts in the evidence window that pay time only after the period end:
  # the ones a window ending with the period leaves out.
  def trailing_shift_ids(subjects, shifts, span_start)
    return Set.new if shifts.empty?

    in_period = self.class.shifts_touching_dates(pay_period.company_id, subjects.map(&:id), span_start,
      pay_period.end_date).pluck(:id).to_set
    shifts.reject { |shift| in_period.include?(shift.id) }.to_set(&:id)
  end

  def source_digest_for(rows, span_start, material_end)
    digest([ "native_time_v1", pay_period.company_id, span_start.iso8601, material_end.iso8601,
      rows.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] } ])
  end

  # Evidence version 4: the same rows, with whether converted history is left out.
  def source_digest_v4(rows, span_start, material_end, exclude_converted_history)
    digest([ "native_time_v4", pay_period.company_id, span_start.iso8601, material_end.iso8601, exclude_converted_history,
      rows.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] } ])
  end

  # Keys of the evidence rows that are converted history: every row of an
  # unedited converted shift, and the worksheet days projected only from such
  # shifts (ConvertedHistory).
  def converted_evidence_keys(shifts, owners, native_records)
    candidates = shifts.map(&:id) + native_records.values.flat_map { |record| ConvertedHistory.contributing_shift_ids(record) }
    unedited = ConvertedHistory.unedited_shift_ids(pay_period.company_id, candidates)
    return Set.new if unedited.empty?

    keys = owners.filter_map { |key, shift_id| key if unedited.include?(shift_id) }
    keys += native_records.filter_map { |key, record| key if ConvertedHistory.converted_daily_record?(record, unedited) }
    keys.to_set
  end

  # Worksheet days in the last workweek through the period end that are
  # converted history.
  def converted_trailing_record_ids(employee_ids, span_end)
    return Set.new if employee_ids.empty? || span_end <= pay_period.end_date

    records = DailyTimeRecord.current.native_clock
      .where(company_id: pay_period.company_id, employee_id: employee_ids, work_date: (span_end - 6.days)..pay_period.end_date)
    ConvertedHistory.converted_daily_record_ids(pay_period.company_id, records)
  end

  # Material rows for the shifts: the shift and its breaks, applied
  # corrections, review decisions, work choices, category switches and
  # attestations. Each row's time is recorded in `stamps` by key, and the
  # shift it belongs to in `owners` by key.
  def shift_entries(shifts, employee_by_subject, stamps, owners = {})
    entries = []
    record = lambda do |row_entry, at, shift_id|
      entries << row_entry
      stamps[row_entry.fetch("key")] = at
      owners[row_entry.fetch("key")] = shift_id
    end
    shift_employee = {}
    shifts.each do |shift|
      employee_id = employee_by_subject.fetch(shift.clock_subject_id)
      shift_employee[shift.id] = [ employee_id, shift.clock_in_work_date ]
      record.call(entry("shift", shift.id, employee_id, shift.clock_in_work_date, [
        shift.status, iso(shift.clocked_in_at), iso(shift.clocked_out_at), shift.clock_in_work_date&.iso8601,
        shift.clock_out_work_date&.iso8601, shift.workweek_started_on&.iso8601, shift.worked_seconds,
        shift.paid_break_seconds, shift.unpaid_break_seconds, shift.entry_source
      ]), shift.updated_at, shift.id)
    end

    shift_ids = shift_employee.keys
    return entries if shift_ids.empty?

    TimekeepingBreak.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, work_date = shift_employee.fetch(row.shift_id)
      record.call(entry("break", row.id, employee_id, work_date, [
        row.shift_id, row.break_type, row.status, iso(row.started_at), iso(row.ended_at), row.duration_seconds,
        row.paid, row.qualifying_unpaid_meal, row.fully_relieved
      ]), row.updated_at, row.shift_id)
    end
    TimekeepingShiftCorrection.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, = shift_employee.fetch(row.shift_id)
      record.call(entry("correction", row.id, employee_id, row.corrected_clock_in_work_date, [
        row.shift_id, row.revision_number, iso(row.corrected_clocked_in_at), iso(row.corrected_clocked_out_at),
        row.corrected_clock_in_work_date.iso8601, row.corrected_clock_out_work_date.iso8601,
        row.corrected_workweek_started_on.iso8601, row.corrected_worked_seconds,
        row.corrected_paid_break_seconds, row.corrected_unpaid_break_seconds
      ]), row.created_at, row.shift_id)
    end
    TimekeepingShiftReviewDecision.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, work_date = shift_employee.fetch(row.shift_id)
      record.call(entry("review", row.id, employee_id, work_date, [
        row.shift_id, row.decision_number, row.review_status, row.overtime_authorization_status,
        row.compensable_worked_seconds, row.shift_correction_id
      ]), row.created_at, row.shift_id)
    end
    # A shift's work category, at clock-in and after each switch, decides
    # the rate that pays its time (NativeHoursWorksheetPreview).
    TimekeepingWorkChoiceRecord.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, work_date = shift_employee.fetch(row.shift_id)
      record.call(entry("work_choice", row.id, employee_id, work_date, [ row.shift_id, row.site_id, row.work_category_id ]),
        row.created_at, row.shift_id)
    end
    TimekeepingWorkCategorySwitch.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, = shift_employee.fetch(row.shift_id)
      record.call(entry("category_switch", row.id, employee_id, row.work_date, [
        row.shift_id, row.sequence_number, row.from_work_category_id, row.to_work_category_id, iso(row.switched_at)
      ]), row.created_at, row.shift_id)
    end
    TimekeepingShiftException.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
      employee_id, = shift_employee.fetch(row.shift_id)
      record.call(entry("exception", row.id, employee_id, row.work_date, [
        row.shift_id, row.related_shift_id, row.exception_type, row.authority_kind, row.work_date.iso8601,
        row.workweek_started_on.iso8601, row.worker_consented, row.employer_consented, row.extraordinary_emergency
      ]), row.created_at, row.shift_id)
    end
    entries
  end

  # When the clock change splits a workweek this run pays days in, the hours
  # the old clock paid earlier that week decide its overtime. Each worker they
  # can change gets a row, so correcting, reopening or voiding the old payroll
  # makes this run stale like any changed clock time. Every other run, and
  # every company without an enforcing ownership fence, has no such rows.
  def old_clock_entries(employee_ids, stamps)
    return [] if employee_ids.empty?

    span = Timekeeping::Cutover::SpanningWorkweekEvidence.span_for_run(pay_period)
    return [] unless span

    worked = DailyTimeRecord.current.native_clock
      .where(company_id: pay_period.company_id, employee_id: employee_ids, work_date: span.native_dates)
      .where("actual_worked_hours > 0").distinct.pluck(:employee_id, :work_date)
    with_overtime = worked.reject { |employee_id, work_date|
      profile = EmployeeWorkProfile.for_date(employee_id, work_date)
      profile&.exempt? || profile&.pay_basis == "contractor"
    }.map(&:first).uniq.sort
    return [] if with_overtime.empty?

    hours = Timekeeping::Cutover::SpanningWorkweekEvidence.new(company_id: pay_period.company_id, span: span).call
    with_overtime.map do |employee_id|
      entry("old_clock_hours", employee_id, employee_id, span.prior_ends_on,
        Timekeeping::Cutover::SpanningWorkweekEvidence.facts(hours, employee_id)).tap do |row|
          stamps[row.fetch("key")] = hours[:as_of] if hours[:as_of]
        end
    end
  end

  def shifts_for(subject_ids, starts_on, ends_on)
    return [] if subject_ids.empty?

    self.class.shifts_touching_dates(pay_period.company_id, subject_ids, starts_on, ends_on).order(:id).to_a
  end

  def payable_revision_digest
    items = PayrollItem.where(pay_period_id: pay_period.id).order(:id).pluck(
      :id, :employee_id, :hours_worked, :overtime_hours, :pto_hours, :holiday_hours, :gross_pay, :net_pay,
      Arel.sql("(payroll_items.custom_columns_data -> 'wage_rate_hours')::text"), :hours_source_key, :payroll_reversed_at
    ).map do |id, employee_id, *amounts, rates, source, reversed|
      [ id, employee_id, *amounts.map { |amount| amount.to_d.to_s("F") }, rates, source, iso(reversed) ]
    end
    digest([ "payable_v1", pay_period.id, pay_period.start_date.iso8601, pay_period.end_date.iso8601,
      pay_period.pay_date&.iso8601, iso(pay_period.calculated_at), items ])
  end

  def entry(kind, id, employee_id, work_date, values)
    {
      "key" => "#{kind}:#{id}",
      "kind" => kind,
      "employee_id" => employee_id,
      "work_date" => work_date&.iso8601,
      "fingerprint" => digest(values)[0, 32]
    }
  end

  def iso(value)
    value&.utc&.iso8601(6)
  end

  def digest(value)
    Digest::SHA256.hexdigest(JSON.generate(value))
  end

  def approval_stage
    client_approval_required? ? "client_approval" : "staff_approval"
  end

  def client_approval_required?
    pay_period.client_payroll_approval_required?
  end

  def current_review_package
    return @current_review_package if defined?(@current_review_package)

    @current_review_package = pay_period.payroll_review_packages.current.order(revision: :desc).first
  end

  def staff_seal
    return unless pay_period.approved_at

    PayrollSourceSeal.where(pay_period_id: pay_period.id, stage: "staff_approval", sealed_at: pay_period.approved_at)
      .order(id: :desc).first
  end

  def client_seal
    package = current_review_package
    return unless package&.approved?

    PayrollSourceSeal.where(pay_period_id: pay_period.id, stage: "client_approval", payroll_review_package_id: package.id)
      .order(id: :desc).first
  end

  def approval_seal
    client_approval_required? ? client_seal : staff_seal
  end

  def commit_seal
    PayrollSourceSeal.where(company_id: pay_period.company_id, pay_period_id: pay_period.id, stage: "commit")
      .order(id: :desc).first
  end

  def verify_against!(seal, stage:, allow_disposition:, lock: true)
    current = evidence(lock: lock)
    unless seal
      # The new rule continues when there is nothing to compare: no native
      # time in the window, or a run that pays no hours. The step's own seal
      # is still written whenever applies?.
      return nil if rule_on? && !approval_unsealed_blocked?

      raise StaleError.new(APPROVAL_TIME_CODE, APPROVAL_TIME_MESSAGE, state_details(nil, current)) if rule_on?

      raise StaleError.new("payroll_source_unsealed", UNSEALED_MESSAGE, state_details(nil, current))
    end

    current = view(current, seal)
    unless seal.payable_revision_digest == current.payable_revision_digest
      raise StaleError.new("payroll_revision_changed", format(STALE_REVISION_MESSAGE, stage: STAGE_LABELS.fetch(stage)),
        state_details(seal, current))
    end
    return seal if rule_on? && pays_no_hours?
    return seal if allow_disposition ? covered?(seal, current.source_digest) : seal.source_digest == current.source_digest

    raise StaleError.new("payroll_source_changed", format(STALE_SOURCE_MESSAGE, stage: STAGE_LABELS.fetch(stage)),
      state_details(seal, current))
  end

  def seal_version(seal)
    seal.evidence.to_h["version"].to_i
  end

  def status_for(seal, current, stage, hold_code: nil)
    return [ "awaiting_approval", nil, "Approve payroll to record the time it was based on." ] unless pay_period.approved? || pay_period.committed?

    unless seal
      if rule_on?
        return [ "unsealed", hold_code, HOLD_MESSAGES.fetch(hold_code) ] if pay_period.committed?
        return [ "unsealed", APPROVAL_TIME_CODE, APPROVAL_TIME_MESSAGE ] if approval_unsealed_blocked?
        # A required client approval still pending: commit waits for it.
        if client_approval_required? && !current_review_package&.approved?
          return [ "awaiting_client_approval", nil, "Waiting for client approval of this payroll." ]
        end

        return [ "fresh", nil, pays_no_hours? ? NO_HOURS_MESSAGE : NO_TIME_MESSAGE ]
      end
      message = pay_period.committed? ? UNSEALED_RELEASE_MESSAGE : UNSEALED_MESSAGE
      return [ "unsealed", "payroll_source_unsealed", message ]
    end
    if !pay_period.committed? && seal.payable_revision_digest != current.payable_revision_digest
      return [ "stale", "payroll_revision_changed", format(STALE_REVISION_MESSAGE, stage: STAGE_LABELS.fetch(stage)) ]
    end

    no_hours = rule_on? && pays_no_hours?
    if no_hours || covered?(seal, current.source_digest)
      fresh = no_hours || chain(seal).first.empty?
      if awaiting_client_approval?(seal)
        message = fresh ? "Waiting for client approval of this payroll." :
          "Waiting for client approval. Every time change since Cornerstone approval has an approved late-correction plan."
        return [ "awaiting_client_approval", nil, message ]
      end
      return [ "fresh", nil, NO_HOURS_MESSAGE ] if no_hours
      if seal.stage == CONFIRMATION_STAGE && fresh
        return [ "confirmed", nil, "Time for this payroll was confirmed and hasn't changed since." ]
      end
      return [ "fresh", nil, "No time changed since #{STAGE_LABELS.fetch(stage)}." ] if fresh

      return [ "covered", nil, "Every time change since #{STAGE_LABELS.fetch(stage)} has an approved late-correction plan." ]
    end

    message = pay_period.committed? ? STALE_RELEASE_MESSAGE : format(STALE_SOURCE_MESSAGE, stage: STAGE_LABELS.fetch(stage))
    [ "stale", "payroll_source_changed", message ]
  end

  def awaiting_client_approval?(seal)
    !pay_period.committed? && client_approval_required? && seal.stage == "staff_approval"
  end

  def state_details(seal, current)
    {
      pay_period_id: pay_period.id,
      stage: seal&.stage,
      sealed_at: seal&.sealed_at&.iso8601,
      sealed_watermark_at: seal&.source_watermark_at&.iso8601(6),
      current_watermark_at: current&.source_watermark_at&.iso8601(6),
      change_count: seal && current ? uncovered_changes(seal, current).size : nil
    }.compact
  end

  def chain(seal)
    @chains ||= {}
    @chains[seal.id] ||= begin
      rows = dispositions.select { |row| row.payroll_source_seal_id == seal.id }.index_by(&:base_source_digest)
      base = seal.source_digest
      seen = Set.new
      ordered = []
      while (row = rows[base]) && seen.add?(base)
        ordered << row
        base = row.observed_source_digest
      end
      [ ordered, base ]
    end
  end

  def chain_end(seal)
    chain(seal).last
  end

  # Current evidence matches the seal plus every planned change. With no
  # plans that is the seal itself. Time edited back to the sealed value while
  # a plan is outstanding is a change too: that plan would pay time that no
  # longer exists.
  def covered?(seal, digest)
    chain_end(seal) == digest
  end

  # The evidence as of the chain's last plan: the seal's entries with every
  # planned change applied, so a later edit (even one back to the sealed
  # value) is a new change against what the plans already pay.
  def chain_snapshot(seal)
    snapshot = seal.entries.index_by { |row| row.fetch("key") }
    chain(seal).first.each do |row|
      Array(row.changes_summary).each do |change|
        if change["change"] == "removed"
          snapshot.delete(change["key"])
        else
          snapshot[change["key"]] = change.except("change")
        end
      end
    end
    snapshot.values
  end

  def diff(before_entries, after_entries)
    before = before_entries.index_by { |row| row.fetch("key") }
    after = after_entries.index_by { |row| row.fetch("key") }
    changes = []
    after.each do |key, row|
      previous = before[key]
      if previous.nil?
        changes << row.merge("change" => "added")
      elsif previous.fetch("fingerprint") != row.fetch("fingerprint")
        changes << row.merge("change" => "changed")
      end
    end
    before.each do |key, row|
      changes << row.merge("change" => "removed", "fingerprint" => nil) unless after.key?(key)
    end
    changes.sort_by { |row| [ row["work_date"].to_s, row.fetch("key") ] }
  end

  # Changes since the chain tip, so one change is never assigned to two payers.
  def uncovered_changes(seal, current)
    diff(chain_snapshot(seal), current.entries)
  end

  def dispositions
    @dispositions ||= PayrollLateCorrectionDisposition.where(pay_period_id: pay_period.id)
      .includes(:approved_by, :target_pay_period, deliveries: :target_pay_period).order(:id).to_a
  end

  # Plans recorded against the current approval or commit. Unapproving and
  # recalculating absorbs earlier changes into pay, so earlier plans are
  # superseded and owe nothing.
  def lineage_start_seal
    return @lineage_start_seal if defined?(@lineage_start_seal)

    @lineage_start_seal = if pay_period.approved? || pay_period.committed?
      staff_seal || (release_seal if pay_period.committed?)
    end
  end

  def lineage?(row)
    lineage_start_seal.present? && row.payroll_source_seal_id >= lineage_start_seal.id
  end

  # `current` is the evidence as the reference seal's version sees it, the
  # same evidence a plan is checked against when it is recorded.
  def eligible_target_pay_periods(current = view(evidence(subjects: scope_for(reference_seal)), reference_seal))
    company_periods = PayPeriod.where(company_id: pay_period.company_id, parallel_run: false).where.not(id: pay_period.id)
      .where("test_workspace_role IS NULL OR test_workspace_role <> 'baseline'")
    regular = company_periods.where(cycle: "regular", run_purpose: "regular", correction_status: nil)
      .where.not(status: %w[committed retired_history]).where("start_date > ?", pay_period.end_date)
      .order(:start_date, :id).limit(6)
    corrective = company_periods.where(cycle: "supplemental", corrects_pay_period_id: pay_period.id, status: "committed")
      .where("correction_status IS NULL OR correction_status <> 'voided'").order(:id).limit(10).to_a
    floor = eligible_watermark_floor(current)
    corrective = corrective.select do |target|
      !corrective_consumed?(target) && corrective_paid_workers(target).any? && !committed_before?(target, floor)
    end
    regular.to_a + corrective
  end

  # The earliest evidence time an open plan was approved against, so the list
  # keeps every corrective paycheck that could still pay some open plan.
  def eligible_watermark_floor(current)
    marks = dispositions.select { |row| lineage?(row) && !row.delivered? }.map(&:observed_watermark_at)
    marks << current.source_watermark_at
    marks.any?(&:nil?) ? nil : marks.min
  end

  def committed_before?(target, watermark)
    watermark.present? && target.committed_at.present? && target.committed_at < watermark
  end

  def corrective_paid_workers(target)
    PayrollItem.where(pay_period_id: target.id, voided: false, payroll_reversed_at: nil).distinct.pluck(:employee_id)
  end

  # A corrective paycheck already pays another active plan on this payroll.
  def corrective_consumed?(target, except_disposition: nil)
    dispositions.any? do |row|
      row != except_disposition && lineage?(row) && row.paying_path == "corrective_paycheck" &&
        row.effective_target_pay_period&.id == target.id
    end
  end

  def employee_names
    @employee_names ||= Employee.where(company_id: pay_period.company_id)
      .where(id: PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id))
      .or(Employee.where(company_id: pay_period.company_id, id: scope_for(reference_seal).select(:employee_id)))
      .to_h { |employee| [ employee.id, employee.full_name ] }
  end

  def present_changes(rows)
    rows.map do |row|
      {
        "key" => row.fetch("key"),
        "kind" => row.fetch("kind"),
        "label" => KIND_LABELS.fetch(row.fetch("kind")),
        "change" => row.fetch("change"),
        "employee_id" => row["employee_id"],
        "employee_name" => employee_names[row["employee_id"]],
        "work_date" => row["work_date"]
      }
    end
  end

  def present_target(target)
    {
      "id" => target.id,
      "paying_path" => target.supplemental? ? "corrective_paycheck" : "next_regular_payroll",
      "start_date" => target.start_date&.iso8601,
      "end_date" => target.end_date&.iso8601,
      "pay_date" => target.pay_date&.iso8601,
      "status" => target.status,
      "committed" => target.committed?,
      "voided" => target.voided?
    }
  end

  def present_disposition(row)
    target = row.effective_target_pay_period
    {
      "id" => row.id,
      "paying_path" => row.paying_path,
      "paying_path_label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(row.paying_path),
      "deliver_by" => row.deliver_by.iso8601,
      "reason" => row.reason,
      "approved_by_name" => row.approved_by&.name,
      "approved_at" => row.approved_at.iso8601,
      "target_pay_period_id" => target&.id,
      "target_pay_period" => target && present_target(target),
      "delivered" => row.delivered?,
      "overdue" => row.overdue?,
      "superseded" => !lineage?(row),
      "changes" => present_changes(Array(row.changes_summary))
    }
  end

  # An accepted correction is awaiting delivery until a real payroll that
  # pays it is committed. Connected time-tracking correction receipts not yet
  # confirmed by the source are listed too, so release never hides an unsent
  # correction, even for a company without native time.
  def awaiting_delivery
    native = dispositions.select { |row| lineage?(row) && !row.delivered? }.map do |row|
      target = row.effective_target_pay_period
      {
        "source" => "native_late_correction",
        "id" => row.id,
        "disposition_id" => row.id,
        "label" => "Late time correction",
        "paying_path" => row.paying_path,
        "paying_path_label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(row.paying_path),
        "deliver_by" => row.deliver_by.iso8601,
        "overdue" => row.overdue?,
        "target_pay_period" => target && present_target(target),
        "change_count" => Array(row.changes_summary).size,
        "employee_names" => Array(row.changes_summary).filter_map { |change| employee_names[change["employee_id"]] }.uniq.sort
      }
    end
    item_ids = PayrollItem.where(pay_period_id: pay_period.id).select(:id)
    connected = TimeTrackingCorrectionReceipt.joins(:time_tracking_correction_disposition)
      .where(delivered_at: nil)
      .where(time_tracking_correction_dispositions: { company_id: pay_period.company_id, corrective_payroll_item_id: item_ids })
      .includes(time_tracking_correction_disposition: { corrective_payroll_item: :employee })
      .order(:id).map do |receipt|
        disposition = receipt.time_tracking_correction_disposition
        {
          "source" => "connected_time_tracking",
          "id" => receipt.id,
          "label" => "Connected time correction",
          "status" => receipt.delivery_snapshot[:status],
          "employee_names" => [ disposition.corrective_payroll_item&.employee&.full_name ].compact
        }
      end
    native + connected
  end

  def parse_date!(value)
    Date.iso8601(value.to_s)
  rescue Date::Error
    raise InvalidDisposition, "Enter the date the change will be paid by."
  end

  # A next-regular-payroll plan names a later regular payroll that is not
  # committed yet; it is paid when that payroll commits. A corrective-paycheck
  # plan names a corrective paycheck already issued for this payroll, since
  # corrective paychecks are committed when issued.
  def resolve_target!(target_id, path, due, employee_ids: [], allow_late: false, observed_watermark_at: nil, except_disposition: nil)
    unique_ids = employee_ids.uniq
    if path == "corrective_paycheck" && unique_ids.empty?
      raise InvalidDisposition,
        "A company-wide change has no single-worker corrective paycheck. Pay it on the next regular payroll."
    end
    return nil if target_id.blank?

    target = PayPeriod.where(company_id: pay_period.company_id).find_by(id: target_id.to_s)
    raise InvalidDisposition, "Choose a payroll for this client." unless target && target.id != pay_period.id
    if target.voided? || target.parallel_run? || target.training_baseline? || target.retired_history?
      raise InvalidDisposition,
        "Choose a payroll that pays employees. Voided, parallel-run, training and retired payrolls cannot pay a correction."
    end
    if path == "next_regular_payroll"
      raise InvalidDisposition, "Choose a payroll that has not been committed yet." if target.committed?
      unless target.regular_cycle? && target.regular_run? && target.correction_status.nil? && target.start_date > pay_period.end_date
        raise InvalidDisposition, "Choose the next regular payroll after this one."
      end
    end
    if path == "corrective_paycheck"
      unless target.supplemental? && target.corrects_pay_period_id == pay_period.id && target.committed?
        raise InvalidDisposition, "Choose a corrective paycheck issued for this payroll."
      end
      unless (unique_ids - corrective_paid_workers(target)).empty?
        raise InvalidDisposition, "Choose a corrective paycheck that pays every worker in this plan."
      end
      if committed_before?(target, observed_watermark_at)
        raise InvalidDisposition, "That corrective paycheck was issued before this change was found. Choose a later one."
      end
      if corrective_consumed?(target, except_disposition: except_disposition)
        raise InvalidDisposition, "That corrective paycheck already pays another plan for this payroll."
      end
    end
    if target.pay_date && target.pay_date > due && !allow_late
      raise InvalidDisposition, "That payroll pays after the date you chose. Pick an earlier payroll or a later date."
    end

    target
  end

  def validate_disposition_actor!(actor, action)
    fresh = User.lock("FOR SHARE").find_by(id: actor&.id)
    unless fresh&.active? && fresh.payroll_access_allowed? && fresh.can_access_company?(pay_period.company_id) &&
        StaffRolePolicy.allowed?(fresh, :approve_late_time_correction)
      raise InvalidDisposition, "Admin access required to #{action}."
    end
  end
end
