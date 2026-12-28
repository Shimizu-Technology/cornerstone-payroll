# frozen_string_literal: true

module Timekeeping
  # A worker's own changes to time still waiting for review (AP-6).
  #
  # Withdraw: a completed manual entry the worker logged themselves (never a
  # clock punch, kiosk, or staff-entered time), with no review decision, no
  # correction, no exception, no work-line split, outside locked periods,
  # fenced dates and saved hours exports. The shift moves to 'withdrawn'
  # with its recorded times kept, and a withdrawal record says who and why.
  # A withdrawn shift no longer counts anywhere (TimekeepingShift.not_undone)
  # and no longer blocks overlapping time.
  #
  # Request a change: on any of the worker's own completed shifts that no
  # reviewer has approved or denied, the worker proposes new start and end
  # times (and an unpaid break) with a reason. The shift is untouched until
  # a reviewer decides (EmployeeEntryChanges::Review). One open request per
  # shift.
  #
  # Writes take the phone clock's worker locks (Organization -> Company ->
  # Phone clock switch -> Employee -> User -> link -> clock subject FOR
  # UPDATE, with authorization, View As, Sign in as and the session fence
  # rechecked under them), then the shift FOR UPDATE, then its change
  # requests. One submission per action key: an identical retry replays and
  # a different one is refused.
  class EmployeeEntryChanges
    Result = Data.define(:payload, :status_code, :replayed)

    ValidationError = PhoneClock::ValidationError
    ConflictError = PhoneClock::ConflictError

    MAX_REASON_LENGTH = 1000
    MAX_SHIFT_SECONDS = 24 * 3600
    HISTORY_DAYS = 62
    HISTORY_LIMIT = 30
    WITHDRAWN_LIMIT = 20
    DECIDED_STATUSES = %w[approved denied].freeze

    class NotFoundError < PhoneClock::Error
      def initialize(code = "shift_not_found", message = "That entry wasn't found.")
        super(code, message, status: :not_found)
      end
    end

    def initialize(link:, user:, azp: nil, origin: nil, impersonated: false, verified_session: nil, verified_assisted_fence_generation: nil)
      @link = link
      @user = user
      @company = link.company
      @employee = link.employee
      @clock = PhoneClock.new(
        context: link, actor: user, link: link, azp: azp, origin: origin, impersonated: impersonated,
        verified_session: verified_session, verified_assisted_fence_generation: verified_assisted_fence_generation
      )
    end

    # What each recent shift allows, its latest change request, and the
    # entries the worker withdrew.
    def payload
      subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
      return { "shifts" => [], "withdrawn_entries" => [] } unless subject

      since = PayrollBusinessClock.today - HISTORY_DAYS
      shifts = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id, status: "completed")
        .where(clock_in_work_date: since..).recent_first.limit(HISTORY_LIMIT)
        .preload({ review_decisions: :actor_user }, :corrections, :punches, :shift_exceptions, :change_requests).to_a
      split_ids = TimekeepingWorkLog.where(company_id: company.id, shift_id: shifts.map(&:id)).pluck(:shift_id).to_set
      withdrawn = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id, status: "withdrawn")
        .order(withdrawn_at: :desc, id: :desc).limit(WITHDRAWN_LIMIT).preload(:change_requests).to_a

      {
        "shifts" => shifts.map { |shift| shift_payload(shift, split_ids.include?(shift.id)) },
        "withdrawn_entries" => withdrawn.map { |shift| withdrawn_payload(shift) }
      }
    end

    def withdraw!(action_key:, shift_id:, reason:)
      key = normalize_action_key!(action_key)
      id = parse_shift_id!(shift_id)
      text = normalize_reason!(reason, "Say why you're withdrawing this entry.")

      clock.with_worker_write_locks(create_subject: false) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        raise NotFoundError unless subject

        fingerprint = fingerprint_for(kind: "withdrawal", company_id: locked_company.id, subject_id: subject.id, shift_id: id, reason: text)
        if (replayed = replay(locked_company, subject, key, "withdrawal", fingerprint))
          next replayed
        end

        shift = lock_own_shift!(locked_company, subject, id)
        split = TimekeepingWorkLog.where(company_id: locked_company.id, shift_id: shift.id).exists?
        refusal = withdraw_refusal(shift, fresh_user.id, split)
        raise ConflictError.new(*refusal) if refusal

        dates = [ shift.clock_in_work_date, shift.clock_out_work_date ]
        refuse_locked_or_fenced!(locked_company, dates)
        refuse_saved_export!(locked_company, shift, subject, dates)

        now = Time.current.floor(6)
        snapshot = original_snapshot(shift)
        open_change = shift.change_requests.where(company_id: locked_company.id).pending.lock("FOR UPDATE").first
        shift.update!(status: "withdrawn", withdrawn_at: now)
        withdrawal = TimekeepingShiftChangeRequest.create!(
          company: locked_company, clock_subject: subject, employee: fresh_employee, shift: shift, module_switch: activation,
          requested_by_user: fresh_user, employee_account_link: fresh_link, kind: "withdrawal", status: "withdrawn",
          reason: text, original_snapshot: snapshot, action_key: key, request_fingerprint: fingerprint, requested_at: now
        )
        if open_change
          open_change.update!(
            status: "cancelled", decided_by_user: fresh_user, decided_at: now,
            decision_reason: "The worker withdrew this entry.", decision_action_key: "withdraw-#{withdrawal.id}",
            decision_fingerprint: fingerprint
          )
        end

        AuditLog.record!(
          user: fresh_user, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "timekeeping_shift#withdraw", record_type: "TimekeepingShift", record_id: shift.id, event_category: "employee_portal",
          metadata: {
            shift_id: shift.id, withdrawal_id: withdrawal.id, action_key: key, reason: text,
            original: snapshot, cancelled_change_request_id: open_change&.id
          }
        )
        Result.new(payload: { "withdrawal" => serialize_request(withdrawal) }, status_code: :created, replayed: false)
      end
    end

    def request_change!(action_key:, shift_id:, clocked_in_at:, clocked_out_at:, reason:, unpaid_break_minutes: nil)
      key = normalize_action_key!(action_key)
      id = parse_shift_id!(shift_id)
      text = normalize_reason!(reason, "Say what should change and why.")
      in_at = parse_instant!(clocked_in_at, "Choose a valid start time.")
      out_at = parse_instant!(clocked_out_at, "Choose a valid end time.")
      unpaid_seconds = parse_break_minutes!(unpaid_break_minutes)&.*(60)
      raise ValidationError.new("invalid_change_times", "The end time must be after the start time.") unless out_at > in_at
      if (out_at - in_at) > MAX_SHIFT_SECONDS
        raise ValidationError.new("invalid_change_times", "A shift can't be longer than 24 hours.")
      end
      if unpaid_seconds && unpaid_seconds >= TimekeepingShift.rounded_interval_seconds(in_at, out_at)
        raise ValidationError.new("invalid_change_times", "The unpaid break must be shorter than the shift.")
      end

      clock.with_worker_write_locks(create_subject: false) do |locked_company, activation, fresh_employee, fresh_link, fresh_user, subject|
        raise NotFoundError unless subject

        fingerprint = fingerprint_for(
          kind: "change", company_id: locked_company.id, subject_id: subject.id, shift_id: id, reason: text,
          clocked_in_at: in_at.utc.iso8601(6), clocked_out_at: out_at.utc.iso8601(6), unpaid_break_seconds: unpaid_seconds
        )
        if (replayed = replay(locked_company, subject, key, "change", fingerprint))
          next replayed
        end

        shift = lock_own_shift!(locked_company, subject, id)
        refusal = change_refusal(shift)
        raise ConflictError.new(*refusal) if refusal

        now = Time.current.floor(6)
        if out_at > now
          raise ValidationError.new("invalid_change_times", "The end time can't be in the future.")
        end

        current = original_snapshot(shift)
        if current["clocked_in_at"] == in_at.utc.iso8601(6) && current["clocked_out_at"] == out_at.utc.iso8601(6) &&
            (unpaid_seconds.nil? || unpaid_seconds == current["unpaid_break_seconds"])
          raise ValidationError.new("nothing_changed", "These are the times already saved. Change a time before sending.")
        end

        requested_dates = [ PayrollBusinessClock.date_for(in_at), PayrollBusinessClock.date_for(out_at) ]
        current_dates = [ Date.iso8601(current["clock_in_work_date"]), Date.iso8601(current["clock_out_work_date"]) ]
        refuse_locked_or_fenced!(locked_company, (current_dates + requested_dates).uniq)
        refuse_overlap!(locked_company, subject, shift, in_at, out_at)

        request = TimekeepingShiftChangeRequest.create!(
          company: locked_company, clock_subject: subject, employee: fresh_employee, shift: shift, module_switch: activation,
          requested_by_user: fresh_user, employee_account_link: fresh_link, kind: "change", status: "pending",
          reason: text, original_snapshot: current, requested_clocked_in_at: in_at, requested_clocked_out_at: out_at,
          requested_unpaid_break_seconds: unpaid_seconds, action_key: key, request_fingerprint: fingerprint, requested_at: now
        )
        AuditLog.record!(
          user: fresh_user, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "timekeeping_shift#request_change", record_type: "TimekeepingShift", record_id: shift.id,
          event_category: "employee_portal",
          metadata: {
            shift_id: shift.id, change_request_id: request.id, action_key: key, reason: text, original: current,
            requested: { clocked_in_at: in_at.utc.iso8601(6), clocked_out_at: out_at.utc.iso8601(6), unpaid_break_seconds: unpaid_seconds }
          }
        )
        Result.new(payload: { "change_request" => serialize_request(request) }, status_code: :created, replayed: false)
      end
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.message.include?("idx_tk_shift_change_requests_one_pending")

      raise ConflictError.new("change_request_open", "A change for this shift is already waiting for review.")
    end

    # Shared with the payload: why a shift can't be withdrawn, or nil.
    def withdraw_refusal(shift, user_id, split)
      return [ "entry_not_withdrawable", "Only a finished entry can be withdrawn." ] unless shift.completed?
      unless shift.entry_source == "manual_recovery" && self_entered?(shift, user_id)
        return [ "entry_not_withdrawable", "Only time you entered yourself can be withdrawn. Ask your manager to fix clock punches." ]
      end
      if shift.review_decisions.any? || shift.corrections.any?
        return [ "entry_not_withdrawable", "A reviewer has already worked on this entry. Ask them to change it." ]
      end
      if shift.shift_exceptions.any?
        return [ "entry_not_withdrawable", "This entry has a waiver or exception on it. Ask your manager to change it." ]
      end
      return [ "entry_not_withdrawable", "This entry was split across clients. Ask your manager to change it." ] if split

      nil
    end

    def change_refusal(shift)
      return [ "shift_not_completed", "Clock out before asking for a change." ] unless shift.completed?

      latest = shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
      if latest && DECIDED_STATUSES.include?(latest.review_status)
        return [ "change_not_allowed", decided_message(latest) ]
      end
      if shift.change_requests.any? { |row| row.kind == "change" && row.status == "pending" }
        return [ "change_request_open", "A change for this shift is already waiting for review." ]
      end

      nil
    end

    # Why a decided day can't be changed here, and who to ask: the person who
    # decided it when they have a name on file, and the worker's manager.
    def decided_message(decision)
      name = decision.actor_user&.name.presence
      ask = name ? "#{name}, who #{decision.review_status} it, or your manager" : "your manager"
      if decision.review_status == "approved"
        "This day is approved, so it can't be changed here: approved time goes to payroll as it is. If something is wrong, ask #{ask} to fix it."
      else
        "This day was denied, so it can't be changed here. Ask #{ask} why, or to fix it."
      end
    end

    private

    attr_reader :link, :user, :company, :employee, :clock

    # A worker's own logged entry: its clock-in was saved through the phone
    # clock's manual recovery by this login, never by staff or a kiosk.
    def self_entered?(shift, user_id)
      opening = shift.punches.select { |row| row.punch_type == "clock_in" && row.undone_at.nil? }.min_by { |row| [ row.occurred_at, row.id ] }
      opening.present? && opening.capture_channel == "manual_recovery" && opening.actor_user_id == user_id &&
        opening.employee_account_link_id.present? && opening.kiosk_device_id.nil?
    end

    def lock_own_shift!(locked_company, subject, id)
      shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).lock("FOR UPDATE").find_by(id: id)
      raise NotFoundError unless shift && !shift.undone?

      shift
    end

    def refuse_locked_or_fenced!(locked_company, dates)
      PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: dates.min, to: dates.max, error_class: ConflictError)
      block = PeriodOwnershipFence.native_block(company: locked_company.id, work_dates: dates.uniq, kind: :open)
      raise ConflictError.new(block.code, block.message, details: block.details) if block
    end

    # Time a saved hours export already shows is a reviewer's correction to make.
    def refuse_saved_export!(locked_company, shift, subject, dates)
      HoursReport::ExportGuard.lock!(locked_company)
      covering = HoursReport::ExportGuard.covering(
        company: locked_company, work_dates: dates.uniq, person_key: "employee:#{subject.employee_id}",
        group_id: ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      )
      return if covering.empty?

      raise ConflictError.new("entry_in_saved_export",
        "Your manager already saved an hours export with this entry, so it can't be withdrawn here. Ask them to correct it.")
    end

    def refuse_overlap!(locked_company, subject, shift, in_at, out_at)
      overlapping = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).where.not(id: shift.id)
        .not_undone.overlapping_raw_or_effective_interval(in_at, out_at).exists?
      return unless overlapping

      raise ConflictError.new("overlapping_shift", "Those times overlap another shift of yours.")
    end

    def replay(locked_company, subject, key, kind, fingerprint)
      existing = TimekeepingShiftChangeRequest.find_by(company_id: locked_company.id, clock_subject_id: subject.id, action_key: key)
      return nil unless existing

      unless existing.kind == kind && ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
        raise ConflictError.new("entry_change_key_reused", "This action key was already used for a different request.")
      end

      payload_key = kind == "withdrawal" ? "withdrawal" : "change_request"
      Result.new(payload: { payload_key => serialize_request(existing) }, status_code: :ok, replayed: true)
    end

    def shift_payload(shift, split)
      withdraw = withdraw_refusal(shift, user.id, split)
      change = change_refusal(shift)
      latest_change = shift.change_requests.select { |row| row.kind == "change" }.max_by { |row| [ row.requested_at, row.id ] }
      {
        "shift_id" => shift.id.to_s,
        "can_withdraw" => withdraw.nil?,
        "withdraw_blocked_reason" => withdraw&.last,
        "can_request_change" => change.nil?,
        "change_blocked_reason" => change && change.first != "change_request_open" ? change.last : nil,
        "effective" => original_snapshot(shift),
        "change_request" => latest_change && serialize_request(latest_change)
      }
    end

    def withdrawn_payload(shift)
      withdrawal = shift.change_requests.find { |row| row.kind == "withdrawal" }
      {
        "shift_id" => shift.id.to_s,
        "clocked_in_at" => iso(shift.clocked_in_at),
        "clocked_out_at" => iso(shift.clocked_out_at),
        "clock_in_work_date" => shift.clock_in_work_date.iso8601,
        "worked_seconds" => shift.worked_seconds,
        "timezone" => shift.timezone,
        "withdrawn_at" => iso(shift.withdrawn_at),
        "reason" => withdrawal&.reason
      }
    end

    # The shift's times as they count now: the latest reviewer correction, or as recorded.
    def original_snapshot(shift)
      correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
      {
        "clocked_in_at" => (correction&.corrected_clocked_in_at || shift.clocked_in_at).utc.iso8601(6),
        "clocked_out_at" => (correction&.corrected_clocked_out_at || shift.clocked_out_at).utc.iso8601(6),
        "clock_in_work_date" => (correction&.corrected_clock_in_work_date || shift.clock_in_work_date).iso8601,
        "clock_out_work_date" => (correction&.corrected_clock_out_work_date || shift.clock_out_work_date).iso8601,
        "worked_seconds" => correction&.corrected_worked_seconds || shift.worked_seconds,
        "paid_break_seconds" => correction&.corrected_paid_break_seconds || shift.paid_break_seconds,
        "unpaid_break_seconds" => correction&.corrected_unpaid_break_seconds || shift.unpaid_break_seconds,
        "entry_source" => shift.entry_source,
        "correction_revision" => correction&.revision_number || 0
      }
    end

    def serialize_request(row)
      {
        "id" => row.id.to_s,
        "shift_id" => row.shift_id.to_s,
        "kind" => row.kind,
        "status" => row.status,
        "reason" => row.reason,
        "original" => row.original_snapshot,
        "requested_clocked_in_at" => iso(row.requested_clocked_in_at),
        "requested_clocked_out_at" => iso(row.requested_clocked_out_at),
        "requested_unpaid_break_seconds" => row.requested_unpaid_break_seconds,
        "requested_at" => iso(row.requested_at),
        "decided_at" => iso(row.decided_at),
        "decision_reason" => row.decision_reason
      }
    end

    def iso(time)
      time&.utc&.iso8601(6)
    end

    def fingerprint_for(**params)
      Digest::SHA256.hexdigest(JSON.generate({ version: 1, channel: "employee_entry_changes" }.merge(params)))
    end

    def normalize_action_key!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      return value if value.match?(TimekeepingShiftChangeRequest::ACTION_KEY_PATTERN)

      raise ValidationError.new("invalid_action_key", "Supply a valid action key (1 to 128 letters, numbers, dots, underscores, colons, or hyphens).")
    end

    def parse_shift_id!(raw)
      id = Integer(raw.to_s, 10, exception: false)
      raise NotFoundError unless id&.positive? && id <= 2**63 - 1

      id
    end

    def normalize_reason!(raw, message)
      value = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new("invalid_reason", message) if value.empty?
      raise ValidationError.new("invalid_reason", "Keep the reason to #{MAX_REASON_LENGTH} characters or fewer.") if value.length > MAX_REASON_LENGTH

      value
    end

    def parse_instant!(raw, message)
      raise ValidationError.new("invalid_change_times", message) unless raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}T/)

      Time.iso8601(raw).floor(6)
    rescue ArgumentError
      raise ValidationError.new("invalid_change_times", message)
    end

    def parse_break_minutes!(raw)
      return nil if raw.nil? || raw == ""

      minutes = Integer(raw.to_s, 10, exception: false)
      raise ValidationError.new("invalid_change_times", "Enter the unpaid break in whole minutes.") unless minutes && minutes >= 0 && minutes <= 1440

      minutes
    end
  end
end
