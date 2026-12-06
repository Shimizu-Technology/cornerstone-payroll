# frozen_string_literal: true

require "digest"

# Binds staff approval, client approval, commit and payment release to the
# exact payable revision and the native time evidence behind it (p2.10).
#
# The evidence covers every workweek that touches the pay period, from the
# first day of the workweek holding the period's start date through the
# period's end date. Weekly overtime is allocated in date order, so time on
# the trailing days of the last workweek cannot change this run's pay. Those
# days belong to the next run's evidence, whose leading spanning days include
# them. spanning_ended_on still records the whole workweek for review.
#
# Material evidence: shift clock instants, dates, worked and break seconds,
# breaks, applied shift corrections, manager review decisions and the native
# worksheet day revisions. Notes and metadata are not material.
#
# Lock order (callers already hold the earlier locks):
#   Organization (FOR KEY SHARE) -> Company (FOR UPDATE) -> module switches
#   -> PayPeriod (FOR UPDATE) -> TimekeepingClockSubject (FOR SHARE, ascending id)
# Native writers take Organization and Company FOR SHARE, then lock the clock
# subject FOR UPDATE before changing a shift, break, correction, review
# decision or worksheet day. The guarded action's Company FOR UPDATE and its
# subject FOR SHARE locks each make an edit either commit before the seal
# reads it or wait until the guarded action ends. A writer must never lock the
# subject before Company: its row inserts need a key-share lock on Company.
#
# Companies without native clock subjects for the run's employees skip all of
# this: no locks, no seals and no new checks. Every real client stays there
# while native timekeeping is switched off.
class PayrollSourceFreshness
  class Error < StandardError; end
  class InvalidDisposition < Error; end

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
    "commit" => "commit"
  }.freeze
  KIND_LABELS = {
    "shift" => "Clock times",
    "break" => "Break",
    "correction" => "Applied time correction",
    "review" => "Manager time review",
    "daily_record" => "Hours worksheet day"
  }.freeze
  CHANGE_LABELS = { "added" => "added", "changed" => "changed", "removed" => "removed" }.freeze

  STALE_SOURCE_MESSAGE = "Time changed after %<stage>s. Recalculate payroll and approve it again, " \
    "or record an approved late-correction plan that pays the change through one later payroll."
  STALE_RELEASE_MESSAGE = "Time changed after this payroll was committed. Record an approved late-correction plan " \
    "that pays the change through one later payroll before releasing payment."
  STALE_REVISION_MESSAGE = "Payroll changed after %<stage>s. Recalculate payroll and approve it again."
  UNSEALED_MESSAGE = "Native time for this payroll has no approval record. Unapprove, recalculate and approve payroll again."
  UNSEALED_RELEASE_MESSAGE = "This payroll was committed without a time record for its native hours. " \
    "Review the native hours with an admin before releasing payment."

  Evidence = Struct.new(
    :payable_revision_digest, :source_digest, :native_manifest_digest, :source_watermark_at,
    :spanning_started_on, :spanning_ended_on, :material_ended_on, :entries,
    keyword_init: true
  )

  def self.applies?(pay_period)
    return false unless pay_period&.persisted?

    TimekeepingClockSubject.where(company_id: pay_period.company_id)
      .where(employee_id: PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id))
      .exists?
  end

  # Read-only check used by every payment-release action through
  # PayrollItem#ensure_financial_source_payment_ready!.
  def self.require_release_ready!(pay_period)
    return unless pay_period&.committed?
    return unless applies?(pay_period)

    new(pay_period).verify_for_release!
  end

  # Opens the release fence at the start of a payment-release transaction,
  # before any paycheck row lock, then verifies under that fence.
  def self.fence_release!(pay_period)
    raise Error, "Payment release must run inside a transaction" unless ApplicationRecord.connection.transaction_open?
    return unless pay_period&.committed?
    return unless applies?(pay_period)

    company = Company.find(pay_period.company_id)
    Organization.where(id: company.organization_id).lock("FOR KEY SHARE").load
    Company.lock.find(pay_period.company_id)
    locked_period = PayPeriod.lock.find(pay_period.id)
    new(locked_period).verify_for_release!(lock: true)
  end

  def initialize(pay_period)
    @pay_period = pay_period
  end

  attr_reader :pay_period

  def applies?
    return @applies if defined?(@applies)

    @applies = self.class.applies?(pay_period)
  end

  def evidence(lock: false)
    subjects = subjects_scope.order(:id)
    subjects = subjects.lock("FOR SHARE") if lock
    subjects = subjects.to_a
    employee_by_subject = subjects.to_h { |subject| [ subject.id, subject.employee_id ] }
    span_start, span_end, material_end = ranges

    entries = []
    watermarks = []
    shifts = shifts_for(subjects.map(&:id), span_start, material_end)
    shift_employee = {}
    shifts.each do |shift|
      employee_id = employee_by_subject.fetch(shift.clock_subject_id)
      shift_employee[shift.id] = [ employee_id, shift.clock_in_work_date ]
      watermarks << shift.updated_at
      entries << entry("shift", shift.id, employee_id, shift.clock_in_work_date, [
        shift.status, iso(shift.clocked_in_at), iso(shift.clocked_out_at), shift.clock_in_work_date&.iso8601,
        shift.clock_out_work_date&.iso8601, shift.workweek_started_on&.iso8601, shift.worked_seconds,
        shift.paid_break_seconds, shift.unpaid_break_seconds, shift.entry_source
      ])
    end

    shift_ids = shift_employee.keys
    if shift_ids.any?
      TimekeepingBreak.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
        employee_id, work_date = shift_employee.fetch(row.shift_id)
        watermarks << row.updated_at
        entries << entry("break", row.id, employee_id, work_date, [
          row.shift_id, row.break_type, row.status, iso(row.started_at), iso(row.ended_at), row.duration_seconds,
          row.paid, row.qualifying_unpaid_meal, row.fully_relieved
        ])
      end
      TimekeepingShiftCorrection.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
        employee_id, = shift_employee.fetch(row.shift_id)
        watermarks << row.created_at
        entries << entry("correction", row.id, employee_id, row.corrected_clock_in_work_date, [
          row.shift_id, row.revision_number, iso(row.corrected_clocked_in_at), iso(row.corrected_clocked_out_at),
          row.corrected_clock_in_work_date.iso8601, row.corrected_clock_out_work_date.iso8601,
          row.corrected_workweek_started_on.iso8601, row.corrected_worked_seconds,
          row.corrected_paid_break_seconds, row.corrected_unpaid_break_seconds
        ])
      end
      TimekeepingShiftReviewDecision.where(company_id: pay_period.company_id, shift_id: shift_ids).order(:id).each do |row|
        employee_id, work_date = shift_employee.fetch(row.shift_id)
        watermarks << row.created_at
        entries << entry("review", row.id, employee_id, work_date, [
          row.shift_id, row.decision_number, row.review_status, row.overtime_authorization_status,
          row.compensable_worked_seconds, row.shift_correction_id
        ])
      end
    end

    native_entries = []
    employee_ids = employee_by_subject.values.uniq
    if employee_ids.any?
      DailyTimeRecord.current.native_clock
        .where(company_id: pay_period.company_id, employee_id: employee_ids, work_date: span_start..material_end)
        .order(:employee_id, :work_date, :id).each do |row|
          watermarks << row.updated_at
          native_entries << entry("daily_record", row.id, row.employee_id, row.work_date, [
            row.revision, row.supersedes_id, row.projection_fingerprint, row.actual_worked_hours&.to_d&.to_s("F")
          ])
        end
    end
    entries.concat(native_entries)
    entries.sort_by! { |row| row.fetch("key") }

    Evidence.new(
      payable_revision_digest: payable_revision_digest,
      source_digest: digest([ "native_time_v1", pay_period.company_id, span_start.iso8601, material_end.iso8601,
        entries.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] } ]),
      native_manifest_digest: native_entries.any? ? digest(native_entries.map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] }) : nil,
      source_watermark_at: watermarks.compact.max,
      spanning_started_on: span_start,
      spanning_ended_on: span_end,
      material_ended_on: material_end,
      entries: entries
    )
  end

  # Called inside the locked approval or commit transaction.
  def seal!(stage:, actor:, at: Time.current, review_package: nil)
    return unless applies?

    current = evidence(lock: true)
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
      evidence: { "version" => 1, "entries" => current.entries },
      sealed_by: actor&.persisted? ? actor : nil,
      sealed_at: at
    )
  end

  def verify_for_client_approval!
    return unless applies?

    verify_against!(staff_seal, stage: "staff_approval", allow_disposition: true)
  end

  def verify_for_commit!
    return unless applies?

    verify_against!(approval_seal, stage: approval_stage, allow_disposition: true)
  end

  def verify_for_release!(lock: false)
    seal = commit_seal
    unless seal
      raise StaleError.new("payroll_source_unsealed", UNSEALED_RELEASE_MESSAGE, state_details(nil, nil))
    end

    current = evidence(lock: lock)
    return seal if current.source_digest == seal.source_digest || covered?(seal, current.source_digest)

    raise StaleError.new("payroll_source_changed", STALE_RELEASE_MESSAGE, state_details(seal, current))
  end

  def reference_seal
    return commit_seal if pay_period.committed?
    return approval_seal if pay_period.approved?

    nil
  end

  def status_payload
    return { "applies" => false, "state" => "not_applicable" } unless applies?

    seal = reference_seal
    current = evidence
    stage = seal&.stage || (pay_period.committed? ? "commit" : approval_stage)
    state, code, message = status_for(seal, current, stage)
    awaiting = awaiting_delivery
    {
      "applies" => true,
      "state" => state,
      "code" => code,
      "message" => message,
      "stage" => stage,
      "stage_label" => STAGE_LABELS[stage],
      "commit_allowed" => !pay_period.committed? && pay_period.approved? && state.in?(%w[fresh covered]),
      "release_allowed" => pay_period.committed? && state.in?(%w[fresh covered]),
      "disposition_allowed" => seal.present? && state == "stale" && code == "payroll_source_changed",
      "sealed_at" => seal&.sealed_at&.iso8601,
      "sealed_by_name" => seal&.sealed_by&.name,
      "sealed_watermark_at" => seal&.source_watermark_at&.iso8601(6),
      "current_watermark_at" => current.source_watermark_at&.iso8601(6),
      "spanning_started_on" => current.spanning_started_on.iso8601,
      "spanning_ended_on" => current.spanning_ended_on.iso8601,
      "material_ended_on" => current.material_ended_on.iso8601,
      "expected_source_digest" => current.source_digest,
      "latest_deliver_by" => next_regular_payday.iso8601,
      "paying_paths" => PayrollLateCorrectionDisposition::PAYING_PATHS.map do |path|
        { "key" => path, "label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(path) }
      end,
      "changes" => seal ? present_changes(uncovered_changes(seal, current)) : [],
      "dispositions" => dispositions.map { |row| present_disposition(row) },
      "accepted_corrections_awaiting_delivery" => awaiting,
      "awaiting_delivery_count" => awaiting.size
    }
  end

  # Records an approved, timely plan to pay a late change through one later
  # payroll. Runs under the same fence as commit and payment release.
  def record_disposition!(actor:, expected_source_digest:, paying_path:, deliver_by:, reason:, target_pay_period_id: nil)
    raise InvalidDisposition, "Exit Sign in as before approving a late-correction plan." if Current.view_as_grant
    disposition = nil
    ModuleSwitch.with_open_locks(pay_period.company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS) do
      pay_period.lock!
      remove_instance_variable(:@applies) if defined?(@applies)
      raise InvalidDisposition, "This payroll has no native time to plan for." unless applies?
      validate_disposition_actor!(actor)

      seal = reference_seal
      unless seal
        raise InvalidDisposition, "Approve this payroll first. Before approval, recalculate to include the change."
      end

      current = evidence(lock: true)
      unless ActiveSupport::SecurityUtils.secure_compare(current.source_digest, expected_source_digest.to_s)
        raise StaleError.new("payroll_source_changed_again",
          "Time changed again while you were reviewing. Reload the changes and review them again.",
          state_details(seal, current))
      end
      base = chain_end(seal)
      raise InvalidDisposition, "Every time change is already covered by an approved plan." if base == current.source_digest

      path = paying_path.to_s
      unless PayrollLateCorrectionDisposition::PAYING_PATHS.include?(path)
        raise InvalidDisposition, "Choose which payroll pays this change."
      end
      due = parse_date!(deliver_by)
      latest = next_regular_payday
      if due < PayrollBusinessClock.today || due > latest
        raise InvalidDisposition,
          "Pay the change by the next regular payday (#{latest.strftime('%b %-d, %Y')}) or sooner. A later date is not timely."
      end
      target = resolve_target!(target_pay_period_id, path, due)
      changes = uncovered_changes(seal, current)
      raise InvalidDisposition, "No time changes need a plan." if changes.empty?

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
    raise StaleError.new("payroll_source_changed_again",
      "Another late-correction plan was just recorded for this change. Reload and review it.", {})
  rescue ActiveRecord::RecordInvalid => e
    raise InvalidDisposition, e.record.errors.full_messages.join(", ")
  end

  private

  def subjects_scope
    TimekeepingClockSubject.where(company_id: pay_period.company_id)
      .where(employee_id: PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id))
  end

  def ranges
    span_start = workweek_start(pay_period.start_date)
    span_end = workweek_start(pay_period.end_date) + 6.days
    [ span_start, span_end, pay_period.end_date ]
  end

  def workweek_start(date)
    weekday = CompanyWorkweek.for_date(pay_period.company_id, date)&.starts_on_weekday || 0
    date - ((date.wday - weekday) % 7).days
  end

  # Shifts dated in the material range, plus shifts a correction moves into it.
  def shifts_for(subject_ids, starts_on, ends_on)
    return [] if subject_ids.empty?

    corrected = TimekeepingShiftCorrection.where(company_id: pay_period.company_id, clock_subject_id: subject_ids)
      .where("corrected_clock_in_work_date BETWEEN :from AND :to OR corrected_clock_out_work_date BETWEEN :from AND :to",
        from: starts_on, to: ends_on)
      .select(:shift_id)
    TimekeepingShift.where(company_id: pay_period.company_id, clock_subject_id: subject_ids)
      .where("clock_in_work_date BETWEEN :from AND :to OR clock_out_work_date BETWEEN :from AND :to OR id IN (:corrected)",
        from: starts_on, to: ends_on, corrected: corrected)
      .order(:id).to_a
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

  def staff_seal
    return unless pay_period.approved_at

    PayrollSourceSeal.where(pay_period_id: pay_period.id, stage: "staff_approval", sealed_at: pay_period.approved_at)
      .order(id: :desc).first
  end

  def client_seal
    package = pay_period.payroll_review_packages.current.order(revision: :desc).first
    return unless package&.approved?

    PayrollSourceSeal.where(pay_period_id: pay_period.id, stage: "client_approval", payroll_review_package_id: package.id)
      .order(id: :desc).first
  end

  def approval_seal
    client_approval_required? ? client_seal : staff_seal
  end

  def commit_seal
    PayrollSourceSeal.where(pay_period_id: pay_period.id, stage: "commit").order(id: :desc).first
  end

  def verify_against!(seal, stage:, allow_disposition:)
    current = evidence(lock: true)
    raise StaleError.new("payroll_source_unsealed", UNSEALED_MESSAGE, state_details(nil, current)) unless seal

    unless seal.payable_revision_digest == current.payable_revision_digest
      raise StaleError.new("payroll_revision_changed", format(STALE_REVISION_MESSAGE, stage: STAGE_LABELS.fetch(stage)),
        state_details(seal, current))
    end
    return seal if seal.source_digest == current.source_digest
    return seal if allow_disposition && covered?(seal, current.source_digest)

    raise StaleError.new("payroll_source_changed", format(STALE_SOURCE_MESSAGE, stage: STAGE_LABELS.fetch(stage)),
      state_details(seal, current))
  end

  def status_for(seal, current, stage)
    return [ "awaiting_approval", nil, "Approve payroll to record the time it was based on." ] unless pay_period.approved? || pay_period.committed?

    unless seal
      if pay_period.approved? && client_approval_required? && staff_seal && !client_seal
        return [ "awaiting_client_approval", nil, "Waiting for client approval of this payroll." ]
      end

      message = pay_period.committed? ? UNSEALED_RELEASE_MESSAGE : UNSEALED_MESSAGE
      return [ "unsealed", "payroll_source_unsealed", message ]
    end
    if !pay_period.committed? && seal.payable_revision_digest != current.payable_revision_digest
      return [ "stale", "payroll_revision_changed", format(STALE_REVISION_MESSAGE, stage: STAGE_LABELS.fetch(stage)) ]
    end
    return [ "fresh", nil, "No time changed since #{STAGE_LABELS.fetch(stage)}." ] if seal.source_digest == current.source_digest
    return [ "covered", nil, "Every time change since #{STAGE_LABELS.fetch(stage)} has an approved late-correction plan." ] if covered?(seal, current.source_digest)

    message = pay_period.committed? ? STALE_RELEASE_MESSAGE : format(STALE_SOURCE_MESSAGE, stage: STAGE_LABELS.fetch(stage))
    [ "stale", "payroll_source_changed", message ]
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
    rows = seal.late_correction_dispositions.order(:id).to_a.index_by(&:base_source_digest)
    base = seal.source_digest
    seen = Set.new
    ordered = []
    while (row = rows[base]) && seen.add?(base)
      ordered << row
      base = row.observed_source_digest
    end
    [ ordered, base ]
  end

  def chain_end(seal)
    chain(seal).last
  end

  def covered?(seal, digest)
    chain_end(seal) == digest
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

  # Changes since the seal that no earlier plan in the chain already covers,
  # so one change is never assigned to two payers.
  def uncovered_changes(seal, current)
    covered = chain(seal).first.flat_map { |row| Array(row.changes_summary) }
      .to_set { |row| [ row["key"], row["fingerprint"] ] }
    diff(seal.entries, current.entries).reject { |row| covered.include?([ row["key"], row["fingerprint"] ]) }
  end

  def dispositions
    @dispositions ||= PayrollLateCorrectionDisposition.where(pay_period_id: pay_period.id)
      .includes(:approved_by, :target_pay_period).order(:id).to_a
  end

  def employee_names
    @employee_names ||= Employee.where(company_id: pay_period.company_id,
      id: PayrollItem.where(pay_period_id: pay_period.id).select(:employee_id)).to_h { |employee| [ employee.id, employee.full_name ] }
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

  def present_disposition(row)
    {
      "id" => row.id,
      "paying_path" => row.paying_path,
      "paying_path_label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(row.paying_path),
      "deliver_by" => row.deliver_by.iso8601,
      "reason" => row.reason,
      "approved_by_name" => row.approved_by&.name,
      "approved_at" => row.approved_at.iso8601,
      "target_pay_period_id" => row.target_pay_period_id,
      "delivered" => row.delivered?,
      "changes" => present_changes(Array(row.changes_summary))
    }
  end

  # An accepted correction is awaiting delivery until the payroll that pays it
  # is committed. Connected time-tracking correction receipts not yet confirmed
  # by the source are listed too, so release never hides an unsent correction.
  def awaiting_delivery
    native = dispositions.reject(&:delivered?).map do |row|
      {
        "source" => "native_late_correction",
        "id" => row.id,
        "label" => "Late time correction",
        "paying_path_label" => PayrollLateCorrectionDisposition::PAYING_PATH_LABELS.fetch(row.paying_path),
        "deliver_by" => row.deliver_by.iso8601,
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

  def next_regular_payday
    following = PayPeriod.where(company_id: pay_period.company_id, cycle: "regular", run_purpose: "regular",
      correction_status: nil, parallel_run: false)
      .where("start_date > ?", pay_period.end_date).order(:start_date, :id).first
    return following.pay_date if following&.pay_date

    (pay_period.pay_date || pay_period.end_date) + (pay_period.end_date - pay_period.start_date + 1).to_i.days
  end

  def parse_date!(value)
    Date.iso8601(value.to_s)
  rescue Date::Error
    raise InvalidDisposition, "Enter the date the change will be paid by."
  end

  def resolve_target!(target_id, path, due)
    return nil if target_id.blank?

    target = PayPeriod.where(company_id: pay_period.company_id).find_by(id: target_id.to_s)
    raise InvalidDisposition, "Choose a payroll for this client." unless target && target.id != pay_period.id
    raise InvalidDisposition, "Choose a payroll that has not been committed yet." if target.committed? || target.voided?
    if path == "next_regular_payroll" && !(target.regular_cycle? && target.regular_run? && target.start_date > pay_period.end_date)
      raise InvalidDisposition, "Choose the next regular payroll after this one."
    end
    if path == "corrective_paycheck" && !target.supplemental?
      raise InvalidDisposition, "Choose a corrective paycheck run."
    end
    if target.pay_date && target.pay_date > due
      raise InvalidDisposition, "That payroll pays after the date you chose. Pick an earlier payroll or a later date."
    end

    target
  end

  def validate_disposition_actor!(actor)
    fresh = User.find_by(id: actor&.id)
    unless fresh&.active? && fresh.payroll_access_allowed? && fresh.can_access_company?(pay_period.company_id) &&
        StaffRolePolicy.allowed?(fresh, :approve_late_time_correction)
      raise InvalidDisposition, "Admin access required to approve a late-correction plan."
    end
  end
end
