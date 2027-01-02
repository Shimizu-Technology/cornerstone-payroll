# frozen_string_literal: true

require "base64"
require "digest"
require "json"

module Timekeeping
  class ShiftReview
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    MAX_REASON_LENGTH = Timekeeping::PhoneClock::MAX_REASON_LENGTH
    MAX_CORRECTION_SHIFT_SECONDS = Timekeeping::PhoneClock::MAX_RECOVERY_SHIFT_SECONDS
    DAILY_ALERT_THRESHOLD_SECONDS = 8 * 3600
    SHIFTS_LIMIT = 100
    SUPERVISOR_HIDDEN_DECISION_METADATA_KEYS = %w[work_profile_pay_basis work_profile_overtime_status].freeze
    CURSOR_VERSION = 1
    MAX_CURSOR_LENGTH = 256
    # Queue flags (p2.09). auto_closed, stuck, unscheduled, staff_assisted, and
    # missing_category filter in SQL before the page limit; exceptions, overtime,
    # and hours_alert need the computed policy facts, so they filter the page
    # like the status filter.
    FLAG_FILTERS = %w[all auto_closed stuck unscheduled staff_assisted exceptions overtime hours_alert missing_category].freeze
    STATUS_FILTERS = %w[all pending needs_review approved denied needs_correction].freeze
    SORT_ORDERS = %w[newest oldest].freeze
    BULK_STATUSES = %w[approved needs_correction].freeze
    # Roles can_review_company? can ever let review a company's time.
    REVIEWER_ROLES = %w[super_admin org_admin admin manager accountant time_supervisor].freeze
    # Up to 100 shifts per bulk review. Where review batches are available
    # (Timekeeping::ClockRules.opted_in?), a new batch is all or nothing: one
    # refused shift saves none of them.
    BULK_LIMIT = 100
    # A reversible approval batch, bulk or single-shift, can be undone for 15
    # minutes after it is saved.
    UNDO_WINDOW = 15.minutes
    SINGLE_BATCH_DEFAULT_REASON = "Approved one shift in review."
    BULK_LOCK_WAIT_SECONDS = 20
    RECENT_BATCHES_LIMIT = 20
    LOCATION_ATTEMPT_LOOKBACK = 2.hours
    LOCATION_ATTEMPTS_LIMIT = 10

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    class ForbiddenError < Error
      def initialize(code = "review_unauthorized", message = "You are not authorized to review timekeeping shifts for this scope.")
        super(code, message, status: :forbidden)
      end
    end

    class NotFoundError < Error
      def initialize(code = "shift_not_found", message = "Shift was not found.")
        super(code, message, status: :not_found)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    # Review batches (or clock rules, which they need) are off while Phone clock is still on.
    # A ModuleSwitch::Off, so every caller that fails closed on a switched-off module still does,
    # but the API answers with its own code so the client keeps the action key and can retry.
    class ReviewBatchesOff < ModuleSwitch::Off
      def initialize(message = "Review batches are switched off for this company.")
        super
      end
    end

    Result = Data.define(:status_code, :payload, :replayed)

    LONG_BREAK_REVIEW_TYPE = "long_break_review"
    MEAL_RELIEF_BASES = %w[confirmed_with_worker worker_answer_at_kiosk].freeze
    MAX_UNPAID_MEAL_INTERVALS = 10

    # A real unpaid meal a manager placed inside a long break (spec 8.13).
    # duration_seconds is whole seconds, so totals never drift by a rounded second.
    MealInterval = Data.define(:started_at, :ended_at, :duration_seconds, :source_break_id, :relief_basis) do
      def self.build(started_at:, ended_at:, source_break_id:, relief_basis:)
        new(
          started_at: started_at,
          ended_at: ended_at,
          duration_seconds: TimekeepingBreak.actual_interval_seconds(started_at, ended_at),
          source_break_id: source_break_id,
          relief_basis: relief_basis
        )
      end

      def self.from_stored(row)
        build(
          started_at: Time.iso8601(row.fetch("started_at")).utc,
          ended_at: Time.iso8601(row.fetch("ended_at")).utc,
          source_break_id: Integer(row.fetch("source_break_id")),
          relief_basis: row.fetch("relief_basis")
        )
      end

      def self.format_utc(time)
        utc = time.utc
        utc.nsec.zero? ? utc.iso8601 : utc.iso8601(6)
      end

      def as_stored
        {
          "started_at" => self.class.format_utc(started_at),
          "ended_at" => self.class.format_utc(ended_at),
          "duration_seconds" => duration_seconds,
          "source_break_id" => source_break_id,
          "relief_basis" => relief_basis
        }
      end

      def fingerprint_value
        [ started_at.utc.iso8601(6), ended_at.utc.iso8601(6), duration_seconds, source_break_id, relief_basis ]
      end

      # Unsaved, so PolicyEvaluator and NativeDayProjection treat it like a recorded qualifying meal.
      def to_break
        TimekeepingBreak.new(
          break_type: "unpaid_meal", status: "completed", started_at: started_at, ended_at: ended_at,
          duration_seconds: duration_seconds, paid: false, fully_relieved: true, qualifying_unpaid_meal: true
        )
      end
    end

    EffectiveShiftProxy = Data.define(
      :id, :company_id, :clock_subject_id, :status, :entry_source,
      :clocked_in_at, :clocked_out_at, :clock_in_work_date, :clock_out_work_date,
      :workweek_started_on, :timezone, :worked_seconds, :paid_break_seconds,
      :unpaid_break_seconds, :breaks, :shift_exceptions, :corrected,
      :corrected_unpaid_meal_intervals, :worked_meal_break_ids
    ) do
      def initialize(corrected_unpaid_meal_intervals: [], worked_meal_break_ids: [], **attributes)
        super(corrected_unpaid_meal_intervals: corrected_unpaid_meal_intervals.freeze,
          worked_meal_break_ids: worked_meal_break_ids.freeze, **attributes)
      end

      def completed?
        status == "completed"
      end

      # Breaks a correction's meal intervals replace, and lunches it marks
      # worked (W-B "Mark lunch paid"): they stop counting as breaks at all,
      # so their time is worked time on the dates it fell on and a
      # cross-midnight shift's unpaid total still matches its named meals.
      def replaced_break_ids
        (corrected_unpaid_meal_intervals.map(&:source_break_id) + worked_meal_break_ids).uniq
      end

      def corrected_unpaid_meal_breaks
        corrected_unpaid_meal_intervals.map(&:to_break)
      end

      def active?
        %w[working on_break].include?(status)
      end

      def corrected?
        corrected == true
      end

      def new_record?
        false
      end

      def association(name)
        Struct.new(:loaded?, :target).new(true, public_send(name))
      end
    end

    class << self
      # Single server-side company-level review policy shared by shift review
      # endpoints, reviewer eligibility checks, and employer attestation.
      def can_review_company?(
        user:, company:, request_method: "GET", action_name: "index",
        controller_path: "api/v1/admin/timekeeping_reviews", audience: :staff
      )
        return false if Current.view_as_grant.present?
        return false unless user.is_a?(User) && company.is_a?(Company)
        return false unless user.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)
        return false unless company.active? && company.operating? && !company.practice_copy?
        return ClientAccess.available?(user, company, write: request_method != "GET") if audience == :client
        return false if audience == :supervisor && !user.time_supervisor?
        return supervisor_can_review_company?(user: user, company: company) if user.time_supervisor?
        return false unless StaffRolePolicy.allowed?(user, :staff_workspace)
        return false unless StaffRolePolicy.allowed?(user, :manage_client_configuration, company: company)
        return false unless user.can_access_company?(company.id)
        if (user.manager? || user.accountant?) && !user.company_assignments.active_access.exists?(company_id: company.id)
          return false
        end

        TestWorkspaceAccessPolicy.allowed?(
          user: user,
          company: company,
          request_method: request_method,
          capability: :manage_client_configuration,
          controller_path: controller_path,
          action_name: action_name
        )
      end

      # A company-scoped time supervisor (#874) reviews only companies it holds
      # an active, unexpired assignment to, in its own organization, read fresh
      # on every check. Review groups narrow it further, exactly as for staff.
      def supervisor_can_review_company?(user:, company:)
        user.organization_id == company.organization_id &&
          company.organization&.active? == true &&
          user.supervisor_company_ids.include?(company.id)
      end

      # Which of these people can_review_company? lets review this company, read
      # in bulk: the same number of queries however many people are asked about.
      # Only for naming people on a read-only screen; every action still asks
      # can_review_company? itself. reviewer_access_in_bulk_spec holds the two to the
      # same answer. (A demo company's time supervisors whose address isn't on
      # the server's list each cost the demo-list lookup.)
      def user_ids_able_to_review(company:, user_ids:)
        return Set.new if user_ids.empty? || Current.view_as_grant.present?
        return Set.new unless company.active? && company.operating? && !company.practice_copy?

        grants = CompanyAssignment.active_access.where(company_id: company.id, user_id: user_ids).index_by(&:user_id)
        User.where(id: user_ids, active: true, role: REVIEWER_ROLES).includes(:company, :organization).select do |user|
          next false unless user.payroll_access_allowed?(deactivate_closed_practice: false)
          next true if user.super_admin?
          next false unless user.organization_id == company.organization_id
          next true if user.organization_admin?

          grant = grants[user.id]
          next false if grant.nil? || company.test_workspace_archived_at.present?
          next grant.client_management? if user.accountant?
          next true if user.manager?

          company.demo? == user.demo_time_supervisor? && (!company.demo? || DemoOutbound.listed?(company, user.email))
        end.to_set(&:id)
      end

      # A stable signed 64-bit advisory lock key for one (company, action key),
      # company-wide like review batch uniqueness, whichever actor sends it.
      def bulk_action_lock_key(company_id, action_key)
        Digest::SHA256.digest("timekeeping_bulk_review:#{company_id}:#{action_key}")[0, 8].unpack1("q>")
      end

      def assigned_review_group_ids_for(company:, actor:, lock: nil, audience: :staff)
        if audience == :client
          return [] unless ClientAccess.manager?(actor, company)

          return TimekeepingReviewGroup.catalog.where(company_id: company.id).ids
        end

        scope = TimekeepingReviewGroupReviewer.active
          .where(company_id: company.id, user_id: actor.id)
        if lock
          scope.order(:review_group_id).lock(lock).pluck(:review_group_id)
        else
          scope.pluck(:review_group_id)
        end
      end

      # Resolves the authoritative review group for a shift:
      # 1. Immutable work choice record captured at clock-in/kiosk (even if its
      #    review_group_id is nil, never fall back).
      # 2. Otherwise (capture-channel independent), the historical worker
      #    assignment effective when the shift began (assigned_at <= clocked_in_at
      #    and (superseded_at IS NULL OR superseded_at > clocked_in_at)).
      #    Never falls back to a later/current reassignment.
      # 3. Returns nil if unassigned.
      def resolve_shift_review_group_id(shift:, historical_assignments_by_subject: nil, lock: nil)
        work_choice = shift.work_choice_record
        return work_choice.review_group_id if work_choice.present?

        if historical_assignments_by_subject
          candidates = historical_assignments_by_subject[shift.clock_subject_id] || []
          effective = candidates
            .select { |a| a.assigned_at <= shift.clocked_in_at && (a.superseded_at.nil? || a.superseded_at > shift.clocked_in_at) }
            .max_by { |a| [ a.version, a.assigned_at, a.id ] }
          return effective&.review_group_id
        end

        scope = TimekeepingWorkerAssignment
          .where(company_id: shift.company_id, clock_subject_id: shift.clock_subject_id)
          .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", shift.clocked_in_at, shift.clocked_in_at)
          .order(version: :desc, assigned_at: :desc, id: :desc)
        scope = scope.lock(lock) if lock
        scope.pick(:review_group_id)
      end

      def shift_accessible_to_reviewer?(shift:, assigned_group_ids:, allow_unassigned: false, historical_assignments_by_subject: nil, lock: nil)
        group_id = resolve_shift_review_group_id(
          shift: shift,
          historical_assignments_by_subject: historical_assignments_by_subject,
          lock: lock
        )
        return allow_unassigned if group_id.nil?

        assigned_group_ids.include?(group_id)
      end

      def effective_shift_proxy_for(shift, latest_correction = nil, breaks: nil, exceptions: nil)
        correction = if latest_correction.nil? && shift.respond_to?(:corrections)
          if shift.association(:corrections).loaded?
            shift.corrections.max_by { |c| [ c.revision_number, c.id ] }
          else
            shift.corrections.where(company_id: shift.company_id).latest_first.first
          end
        else
          latest_correction
        end

        break_rows = breaks || (shift.association(:breaks).loaded? ? shift.breaks.target.reject(&:undone?) : shift.breaks.not_undone.to_a)
        exc_rows = exceptions || (shift.association(:shift_exceptions).loaded? ? shift.shift_exceptions.target : shift.shift_exceptions.to_a)

        if correction
          EffectiveShiftProxy.new(
            id: shift.id,
            company_id: shift.company_id,
            clock_subject_id: shift.clock_subject_id,
            status: shift.status,
            entry_source: shift.entry_source,
            clocked_in_at: correction.corrected_clocked_in_at,
            clocked_out_at: correction.corrected_clocked_out_at,
            clock_in_work_date: correction.corrected_clock_in_work_date,
            clock_out_work_date: correction.corrected_clock_out_work_date,
            workweek_started_on: correction.corrected_workweek_started_on,
            timezone: correction.timezone,
            worked_seconds: correction.corrected_worked_seconds,
            paid_break_seconds: correction.corrected_paid_break_seconds,
            unpaid_break_seconds: correction.corrected_unpaid_break_seconds,
            breaks: break_rows,
            shift_exceptions: exc_rows,
            corrected: true,
            corrected_unpaid_meal_intervals: meal_intervals_from(correction),
            worked_meal_break_ids: worked_meal_break_ids_from(correction)
          )
        else
          EffectiveShiftProxy.new(
            id: shift.id,
            company_id: shift.company_id,
            clock_subject_id: shift.clock_subject_id,
            status: shift.status,
            entry_source: shift.entry_source,
            clocked_in_at: shift.clocked_in_at,
            clocked_out_at: shift.clocked_out_at,
            clock_in_work_date: shift.clock_in_work_date,
            clock_out_work_date: shift.clock_out_work_date,
            workweek_started_on: shift.workweek_started_on,
            timezone: shift.timezone,
            worked_seconds: shift.worked_seconds,
            paid_break_seconds: shift.paid_break_seconds,
            unpaid_break_seconds: shift.unpaid_break_seconds,
            breaks: break_rows,
            shift_exceptions: exc_rows,
            corrected: false
          )
        end
      end

      # Lunches a correction marks worked (W-B), as break ids.
      def worked_meal_break_ids_from(correction)
        return [] unless correction

        Array(correction.metadata.to_h["worked_meal_break_ids"]).filter_map do |raw|
          id = Integer(raw.to_s, 10, exception: false)
          id if id&.positive?
        end.uniq.sort
      end

      # Flagged long breaks a correction keeps paid: the reviewer's explicit
      # "Keep this break paid" answer, each with when it was given. Stored next
      # to worked_meal_break_ids; changes no hours (a long break is already paid).
      def kept_paid_breaks_from(correction)
        return [] unless correction

        metadata = correction.metadata.to_h
        answered = metadata["kept_paid_break_answered_at"].is_a?(Hash) ? metadata["kept_paid_break_answered_at"] : {}
        Array(metadata["kept_paid_break_ids"]).filter_map do |raw|
          id = Integer(raw.to_s, 10, exception: false)
          { "break_id" => id.to_s, "answered_at" => answered[id.to_s] } if id&.positive?
        end.uniq { |row| row["break_id"] }.sort_by { |row| row["break_id"].to_i }
      end

      def meal_intervals_from(correction)
        return [] unless correction

        Array(correction.corrected_unpaid_meal_intervals)
          .map { |row| MealInterval.from_stored(row) }
          .sort_by { |interval| [ interval.started_at, interval.ended_at, interval.source_break_id ] }
      end

      def format_precise_iso8601(time, timezone)
        return nil if time.nil?

        zoned = time.in_time_zone(timezone)
        zoned.nsec.zero? ? zoned.iso8601 : zoned.iso8601(6)
      end

      # Whether a correction records its "Keep this break paid" answers. Every
      # correction on a shift with a flagged long break does from round 3 on,
      # even with none; one without the key was saved before that.
      def kept_paid_recorded?(correction)
        correction.present? && correction.metadata.to_h.key?("kept_paid_break_ids")
      end

      # kept_paid_breaks for a review payload: nil for a correction saved
      # before the answers were recorded, so the rule can tell old from new.
      def kept_paid_breaks_payload(correction)
        kept_paid_recorded?(correction) ? kept_paid_breaks_from(correction) : nil
      end

      # The "Keep this break paid" answers that stand, as break id to when each
      # was given (the ISO string), read from a shift's review payload. The
      # same function as standingKeptPaidAnswers in
      # web/src/lib/long-break-correction.ts; the drawer, the list, bulk
      # approve and the server all read it.
      #
      # An answer stands when it was given at or after its break's latest flag,
      # so a newer flag asks again. Only the latest correction's answers count.
      # When that correction was saved before answers were recorded (its
      # kept_paid_breaks is nil), the old rule stands in for the shift's only
      # flagged break: an old correction saved since the flag that marks no
      # new lunch paid keeps it paid, dated when that correction was saved. It
      # never does for a break that has a real lunch time or is marked worked.
      def standing_kept_paid_answers(review)
        sources = Array(review["long_break_corrections"])
        corrections = Array(review["corrections"]).sort_by { |row| row["revision_number"].to_i }
        latest = corrections.last
        return {} if sources.empty? || latest.nil?

        exceptions = Array(review["exceptions"])
        latest_flag = lambda do |source|
          flag_ids = Array(source["exception_ids"]).map(&:to_s)
          exceptions.select { |exc| flag_ids.include?(exc["id"].to_s) }.filter_map { |exc| review_millis(exc["recorded_at"]) }.max
        end

        unless latest["kept_paid_breaks"].nil?
          return Array(latest["kept_paid_breaks"]).each_with_object({}) do |row, standing|
            id = row["break_id"].to_s
            source = sources.find { |item| item["source_break_id"].to_s == id }
            flagged_at = source && latest_flag.call(source)
            answered_at = review_millis(row["answered_at"])
            standing[id] = row["answered_at"] if flagged_at && answered_at && answered_at >= flagged_at
          end
        end

        return {} unless sources.length == 1

        # A break with a real lunch time saved, or marked paid as worked, got
        # that answer instead; clearing it must ask again.
        sole_id = sources.first["source_break_id"].to_s
        other_answers = Array(review.dig("effective", "unpaid_meal_intervals")).map { |row| row["source_break_id"].to_s } +
          Array(latest["worked_meal_break_ids"]).map(&:to_s)
        return {} if other_answers.include?(sole_id)

        flagged_at = latest_flag.call(sources.first)
        return {} if flagged_at.nil?

        marked_paid = ->(index) { index.negative? ? [] : Array(corrections[index]&.dig("worked_meal_break_ids")) }
        old_answer = corrections.each_with_index
          .select { |row, index| row["kept_paid_breaks"].nil? && marked_paid.call(index).length <= marked_paid.call(index - 1).length }
          .map(&:first)
          .select { |row| (at = review_millis(row["recorded_at"])) && at >= flagged_at }
          .max_by { |row| review_millis(row["recorded_at"]) }
        old_answer ? { sole_id => old_answer["recorded_at"] } : {}
      end

      # The flagged long breaks nobody has settled, as break ids, read from a
      # shift's review payload ("long_break_corrections", "corrections",
      # "effective", "exceptions"). The same rule as hasUnsettledLongBreak in
      # web/src/pages/timekeeping-review/review-formatters.ts; both run
      # docs/contracts/fixtures/unsettled_long_break.v1.json.
      #
      # A flagged break is settled only by what the drawer shows: a real lunch
      # time saved inside it, the latest correction marking that lunch paid,
      # or a "Keep this break paid" answer that stands
      # (standing_kept_paid_answers). Times compare to the millisecond, as the
      # page's Date.parse does.
      def unsettled_long_break_ids(review)
        sources = Array(review["long_break_corrections"])
        return [] if sources.empty?

        corrections = Array(review["corrections"]).sort_by { |row| row["revision_number"].to_i }
        settled = Array(review.dig("effective", "unpaid_meal_intervals")).map { |row| row["source_break_id"].to_s }
        settled += Array(corrections.last&.dig("worked_meal_break_ids")).map(&:to_s)
        standing = standing_kept_paid_answers(review)

        sources.filter_map do |source|
          id = source["source_break_id"].to_s
          id unless settled.include?(id) || standing.key?(id)
        end
      end

      def review_millis(value)
        (Time.iso8601(value.to_s).to_r * 1000).floor
      rescue ArgumentError
        nil
      end
    end

    def workspace_payload(company:, actor:, filters: {})
      require_module_on!(company)
      ensure_company_reviewer_access!(company: company, actor: actor, request_method: "GET", action_name: "index")

      assigned_groups = assigned_review_groups_for(company: company, actor: actor)
      if assigned_groups.empty? && !client_manager_company_scope?
        raise ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end

      assigned_group_ids = assigned_groups.map(&:id)
      requested_group_id = parse_optional_positive_id(filters[:review_group_id], code: "invalid_review_group", message: "Invalid review group ID.")
      if requested_group_id && !assigned_group_ids.include?(requested_group_id)
        raise ForbiddenError.new(
          "review_group_unauthorized",
          "You are not assigned to the requested review group."
        )
      end

      requested_employee_id = parse_optional_positive_id(filters[:employee_id], code: "invalid_employee", message: "Invalid employee ID.")
      requested_status = filters[:status].to_s.strip.presence
      if requested_status && !STATUS_FILTERS.include?(requested_status)
        raise ValidationError.new("invalid_status_filter", "Status filter must be all, pending, needs_review, approved, denied, or needs_correction.")
      end
      # needs_attention is the wider list (the cards Review shifts marks); it wins over exceptions_only,
      # which older web builds still send.
      attention_only = parse_optional_flag(filters[:needs_attention], code: "invalid_needs_attention", message: "needs_attention must be true or false.")
      exceptions_only = !attention_only && ActiveModel::Type::Boolean.new.cast(filters[:exceptions_only])
      flag = filters[:flag].to_s.strip.presence || "all"
      raise ValidationError.new("invalid_flag_filter", "Flag filter must be one of: #{FLAG_FILTERS.join(', ')}.") unless FLAG_FILTERS.include?(flag)
      sort = filters[:sort].to_s.strip.presence || "newest"
      raise ValidationError.new("invalid_sort", "Sort must be newest or oldest.") unless SORT_ORDERS.include?(sort)
      from_date = parse_optional_date(filters[:work_date_from], code: "invalid_work_date", message: "Invalid work_date_from (YYYY-MM-DD).")
      to_date = parse_optional_date(filters[:work_date_to], code: "invalid_work_date", message: "Invalid work_date_to (YYYY-MM-DD).")
      cursor = parse_optional_cursor(filters[:cursor])

      target_group_ids = requested_group_id ? [ requested_group_id ] : assigned_group_ids
      now = Time.current.floor(6)

      # Filter authorization (via immutable work_choice_record or historical
      # worker assignment effective at clocked_in_at) and SQL-level facets
      # BEFORE bounded pagination and cursor seek.
      authorized_scope = build_authorized_shifts_scope(
        company_id: company.id,
        target_group_ids: target_group_ids,
        include_unassigned: client_manager_company_scope? && requested_group_id.nil?,
        employee_id: requested_employee_id,
        from_date: from_date,
        to_date: to_date,
        cursor: cursor,
        sort: sort
      )
      authorized_scope = apply_flag_filter(authorized_scope, flag, now)

      candidates = authorized_scope
        .includes(
          :breaks,
          :punches,
          :recovery_events,
          :attendance,
          :auto_closure,
          { work_category_switches: :actor_user },
          { shift_exceptions: %i[actor_user kiosk_device] },
          { work_choice_record: %i[site work_category schedule review_group] },
          { corrections: :actor_user },
          { review_decisions: :actor_user },
          { clock_subject: :employee }
        )
        .then { |scope| sort == "oldest" ? scope.order(clocked_in_at: :asc, id: :asc) : scope.recent_first }
        .limit(SHIFTS_LIMIT + 1)
        .to_a

      has_more = candidates.length > SHIFTS_LIMIT
      page_candidates = has_more ? candidates.first(SHIFTS_LIMIT) : candidates
      next_cursor = has_more && page_candidates.any? ? encode_cursor(page_candidates.last) : nil

      subject_ids = page_candidates.map(&:clock_subject_id).uniq
      historical_assignments_by_subject = preload_historical_assignments(company.id, subject_ids)
      context_shifts_by_subject = load_effective_context_shifts_by_subject(
        company_id: company.id,
        shifts: page_candidates,
        now: now
      )
      dated_waivers_by_subject = load_dated_meal_waivers_by_subject(
        company_id: company.id,
        shifts: page_candidates,
        now: now
      )

      self_employee_ids = Timekeeping::SelfApproval.blocked_employee_ids(company: company, actor: actor)
      review_groups_by_id = TimekeepingReviewGroup.catalog.where(company_id: company.id).index_by(&:id)
      period_locks = locks_for_shifts(company.id, page_candidates)
      clock_rules_view = clock_rules_view?(company)
      hours_alerts = if clock_rules_view
        Timekeeping::HoursAlerts.for_shifts(
          company: company, shifts: page_candidates, now: now,
          assigned_group_ids: hours_alert_group_ids(assigned_group_ids), historical_assignments_by_subject: historical_assignments_by_subject
        )
      else
        {}
      end

      location_attempts_by_shift = load_location_block_attempts_by_shift(page_candidates)

      serialized = page_candidates.map do |shift|
        shift_window = effective_policy_window_for(shift, now: now)
        local_subject_shifts = filter_context_shifts_for_window(
          context_shifts_by_subject[shift.clock_subject_id] || [ shift ],
          shift: shift,
          window: shift_window
        )
        serialize_shift_review(
          company: company,
          shift: shift,
          subject_shifts: local_subject_shifts,
          dated_meal_waivers: dated_waivers_by_subject[shift.clock_subject_id] || [],
          historical_assignments_by_subject: historical_assignments_by_subject,
          assigned_group_ids: assigned_group_ids,
          review_groups_by_id: review_groups_by_id,
          self_employee_ids: self_employee_ids,
          restricted_view: client_manager_company_scope? || actor.time_supervisor?,
          location_attempts_by_shift: location_attempts_by_shift,
          period_locks: period_locks,
          now: now,
          hours_alert: hours_alerts[shift.id],
          clock_rules_view: clock_rules_view
        )
      end

      attach_kiosk_unsaved_actions!(company.id, page_candidates, serialized)

      # The counts cover every shift loaded for the chosen dates, group and
      # employee, so they are taken before the status, alert, overtime and
      # hours-alert filters below narrow the list. The flags apply_flag_filter
      # handles in SQL (stuck, auto-closed and the like) never load other shifts,
      # so under those the counts cover the flagged shifts.
      summary = workspace_summary(serialized, include_hours_alerts: clock_rules_view)

      if requested_status == "needs_review"
        serialized.select! { |row| to_do?(row) }
      elsif requested_status && requested_status != "all"
        serialized.select! { |row| row["current_review_status"] == requested_status }
      end
      serialized.select! { |row| row["needs_attention"] } if attention_only
      if exceptions_only || flag == "exceptions"
        serialized.select! { |row| row["has_exceptions"] }
      end
      serialized.select! { |row| row.dig("compensable_time", "overtime_flagged") } if flag == "overtime"
      serialized.select! { |row| row.dig("hours_alert", "triggered") } if flag == "hours_alert"

      bounded_shifts = serialized
      workweek = CompanyWorkweek.for_date(company.id, PayrollBusinessClock.today)

      {
        "company_id" => company.id,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "workweek_starts_on_weekday" => workweek&.starts_on_weekday || 0,
        "assigned_review_groups" => assigned_groups.map do |group|
          {
            "id" => group.id,
            "name" => group.name,
            "code" => group.code,
            "status" => group.status
          }
        end,
        "summary" => summary,
        "filters" => { "flag" => flag, "sort" => sort },
        "can_correct_locked_time" => Timekeeping::PeriodLocks.can_override?(audience: @audience, user: actor, company: company),
        "review_batches_available" => review_batches_available?(company),
        "cutoff_controls_enabled" => Timekeeping::Cutoff.enabled?(company),
        "stuck_after_hours" => Timekeeping::StuckShifts::THRESHOLD.in_hours.to_i,
        "pagination" => {
          "next_cursor" => next_cursor
        },
        "shifts" => bounded_shifts
      }
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ValidationError.new(
        "ambiguous_cross_date_unpaid_break",
        Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    end

    def shift_detail_payload(company:, actor:, shift_id:)
      require_module_on!(company)
      ensure_company_reviewer_access!(company: company, actor: actor, request_method: "GET", action_name: "show_shift")

      parsed_shift_id = parse_required_positive_id(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      assigned_group_ids = self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      if assigned_group_ids.empty? && !client_manager_company_scope?
        raise ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end

      shift = TimekeepingShift.not_undone.where(company_id: company.id)
        .includes(
          :breaks,
          :attendance,
          :auto_closure,
          { work_category_switches: :actor_user },
          { punches: :actor_user },
          { recovery_events: :actor_user },
          { shift_exceptions: %i[actor_user kiosk_device] },
          { work_choice_record: %i[site work_category schedule review_group] },
          { corrections: :actor_user },
          { review_decisions: :actor_user },
          { clock_subject: :employee }
        )
        .find_by(id: parsed_shift_id)
      raise NotFoundError unless shift

      historical_assignments_by_subject = preload_historical_assignments(company.id, [ shift.clock_subject_id ])
      unless self.class.shift_accessible_to_reviewer?(
        shift: shift,
        assigned_group_ids: assigned_group_ids,
        allow_unassigned: client_manager_company_scope?,
        historical_assignments_by_subject: historical_assignments_by_subject
      )
        raise ForbiddenError.new(
          "review_group_unauthorized",
          "You are not assigned to the review group for this shift."
        )
      end

      now = Time.current.floor(6)
      subject_shifts = load_effective_context_shifts_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || [ shift ]
      dated_meal_waivers = load_dated_meal_waivers_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || []
      self_employee_ids = Timekeeping::SelfApproval.blocked_employee_ids(company: company, actor: actor)
      review_groups_by_id = TimekeepingReviewGroup.catalog.where(company_id: company.id).index_by(&:id)

      row = serialize_shift_review(
        company: company,
        shift: shift,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers,
        historical_assignments_by_subject: historical_assignments_by_subject,
        assigned_group_ids: assigned_group_ids,
        review_groups_by_id: review_groups_by_id,
        self_employee_ids: self_employee_ids,
        restricted_view: client_manager_company_scope? || actor.time_supervisor?,
        now: now,
        period_locks: locks_for_shifts(company.id, [ shift ]),
        include_history: true,
        hours_alert: hours_alert_for(
          company: company, shift: shift, now: now,
          assigned_group_ids: assigned_group_ids, historical_assignments_by_subject: historical_assignments_by_subject
        ),
        clock_rules_view: clock_rules_view?(company)
      )
      attach_kiosk_unsaved_actions!(company.id, [ shift ], [ row ])
      {
        "shift" => row,
        "can_correct_locked_time" => Timekeeping::PeriodLocks.can_override?(audience: @audience, user: actor, company: company)
      }
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ValidationError.new(
        "ambiguous_cross_date_unpaid_break",
        Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    end

    def decide_shift!(
      company:, actor:, shift_id:, action_key:, review_status:,
      expected_correction_revision:, expected_decision_number:,
      expected_revision_token:,
      reason: nil,
      overtime_authorization_status: nil,
      locked_period_override: false,
      bulk_action_key: nil,
      review_batch_id: nil,
      decision_source: "manual",
      require_pending: false
    )
      key = normalize_action_key!(action_key)
      acknowledged = parse_override_acknowledgement!(locked_period_override)
      parsed_shift_id = parse_required_positive_id(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      normalized_status = normalize_review_status!(review_status)
      normalized_ot_status = normalize_optional_ot_status!(overtime_authorization_status)
      reason_required = TimekeepingShiftReviewDecision.reason_required_for?(
        review_status: normalized_status,
        overtime_authorization_status: normalized_ot_status
      ) || acknowledged
      normalized_reason = normalize_decision_reason!(
        reason,
        review_status: normalized_status,
        overtime_authorization_status: normalized_ot_status,
        required: reason_required
      )
      exp_corr = parse_non_negative_int!(expected_correction_revision, code: "invalid_expected_revision", message: "Supply expected_correction_revision as a non-negative integer.")
      exp_dec = parse_non_negative_int!(expected_decision_number, code: "invalid_expected_revision", message: "Supply expected_decision_number as a non-negative integer.")
      exp_token = normalize_revision_token!(expected_revision_token)
      # A single manual approval where review batches are available is saved as
      # a 1-shift reversible batch, so it can be undone like a bulk approval
      # (UNDO_WINDOW). Only approvals are reversible, so a send-back or denial
      # gets no batch, and neither does a row of a legacy bulk retry. Clock
      # rules are held softly: if they were switched off meanwhile, the
      # approval is saved without a batch.
      single_batch = normalized_status == "approved" && bulk_action_key.nil? && review_batch_id.nil? &&
        decision_source == "manual" && review_batches_available?(company)

      with_locked_review_context(
        company: company,
        actor: actor,
        shift_id: parsed_shift_id,
        request_method: "POST",
        action_name: "create_decision",
        hold_clock_rules: review_batch_id.present? || (single_batch && :soft)
      ) do |ctx|
        locked_company = ctx[:company]
        fresh_actor = ctx[:actor]
        activation = ctx[:activation]
        subject = ctx[:subject]
        shift = ctx[:shift]
        review_group = ctx[:review_group]
        assigned_group_ids = ctx[:assigned_group_ids]
        now = ctx[:now]

        # Fingerprint ONLY stable normalized incoming inputs before reading or
        # computing any mutable defaults so identical retries remain idempotent
        # even after later shift/workweek updates.
        fingerprint = build_fingerprint(
          action: "decide_shift",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          shift_id: shift.id,
          actor_user_id: fresh_actor.id,
          params: {
            review_status: normalized_status,
            overtime_authorization_status: normalized_ot_status,
            reason: normalized_reason,
            expected_correction_revision: exp_corr,
            expected_decision_number: exp_dec,
            expected_revision_token: exp_token
          }.merge(acknowledged ? { locked_period_override: true } : {})
        )

        existing = TimekeepingShiftReviewDecision.find_by(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          action_key: key
        )
        if existing
          if existing.request_fingerprint != fingerprint
            raise ConflictError.new(
              "action_key_conflict",
              "This action key was already used for a different review decision."
            )
          end

          payload = build_decision_response(
            company: locked_company,
            shift: shift,
            decision: existing,
            actor: fresh_actor,
            assigned_group_ids: assigned_group_ids,
            now: now
          )
          if ctx[:clock_rules_held] && review_batch_id.nil? && existing.bulk_batch? && (existing_batch = single_shift_batch_for(existing))
            payload = payload.merge("review_batch" => serialize_batch(existing_batch))
          end
          next Result.new(status_code: 200, payload: payload, replayed: true)
        end

        latest_correction = shift.corrections.where(company_id: locked_company.id).latest_first.first
        latest_decision = shift.review_decisions.where(company_id: locked_company.id).latest_first.first
        breaks = shift.breaks.not_undone.where(company_id: locked_company.id).chronological.to_a
        punches = shift.punches.not_undone.where(company_id: locked_company.id).order(:occurred_at, :id).to_a
        recovery_events = shift.recovery_events.where(company_id: locked_company.id).order(:occurred_at, :id).to_a
        exceptions = shift.shift_exceptions.where(company_id: locked_company.id).order(:recorded_at, :id).to_a
        subject_shifts = load_effective_context_shifts_by_subject(
          company_id: locked_company.id,
          shifts: [ shift ],
          now: now,
          latest_correction_by_shift_id: { shift.id => latest_correction }
        )[subject.id] || [ shift ]
        dated_meal_waivers = load_dated_meal_waivers_by_subject(
          company_id: locked_company.id,
          shifts: [ shift ],
          now: now,
          latest_correction_by_shift_id: { shift.id => latest_correction }
        )[subject.id] || []

        snapshot = build_material_snapshot(
          company: locked_company,
          shift: shift,
          latest_correction: latest_correction,
          latest_decision: latest_decision,
          subject_shifts: subject_shifts,
          dated_meal_waivers: dated_meal_waivers,
          breaks: breaks,
          punches: punches,
          recovery_events: recovery_events,
          exceptions: exceptions,
          now: now
        )

        actual_corr = snapshot[:correction_revision]
        actual_dec = snapshot[:decision_number]
        if exp_corr != actual_corr || exp_dec != actual_dec || exp_token != snapshot[:revision_token]
          raise stale_review_conflict(
            expected_correction_revision: exp_corr,
            expected_decision_number: exp_dec,
            expected_revision_token: exp_token,
            current_correction_revision: actual_corr,
            current_decision_number: actual_dec,
            current_revision_token: snapshot[:revision_token],
            latest_correction: latest_correction,
            latest_decision: latest_decision,
            timezone: shift.timezone
          )
        end

        if !shift.completed? && normalized_status == "approved"
          raise ConflictError.new(
            "shift_not_completed",
            "Open shifts cannot be approved as final until clocked out and completed."
          )
        end

        if require_pending
          current_status = decision_covers_current_material?(
            decision: latest_decision,
            latest_correction: latest_correction,
            current_material_fingerprint: snapshot[:material_evidence_fingerprint],
            legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
            previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
          ) ? latest_decision.review_status : "pending"
          if current_status != "pending"
            raise ConflictError.new(
              "shift_not_pending",
              "Only pending shifts can be approved in bulk. This shift is currently #{current_status.tr('_', ' ')}.",
              details: { "current_review_status" => current_status }
            )
          end
        end

        # Every approval, whichever path sent it (one shift, bulk, the older
        # bulk, or a batch resumed), waits for these to be settled. Sending a
        # shift back or denying it stays allowed.
        refuse_unsettled_approval!(company: locked_company, shift: shift, latest_correction: latest_correction,
          breaks: breaks, exceptions: exceptions) if normalized_status == "approved"

        override_lock, override_basis = enforce_period_lock!(
          company: locked_company, actor: fresh_actor, acknowledged: acknowledged,
          dates: Timekeeping::PeriodLocks.shift_dates(shift, correction_dates(latest_correction))
        )

        effective_calendar = snapshot[:effective_calendar]
        material_fp = snapshot[:material_evidence_fingerprint]
        policy_facts = snapshot[:policy_facts]

        resolved_ot_status = normalized_ot_status || (policy_facts[:overtime_flagged] ? "pending" : "not_applicable")

        review_group ||= unassigned_audit_group!(locked_company, fresh_actor)
        single_shift_batch = if single_batch && ctx[:clock_rules_held]
          TimekeepingReviewBatch.create!(
            company: locked_company,
            module_switch: activation,
            actor_user: fresh_actor,
            actor_role: fresh_actor.role,
            review_status: normalized_status,
            reason: normalized_reason.presence || SINGLE_BATCH_DEFAULT_REASON,
            action_key: single_batch_action_key(key, shift.id),
            request_fingerprint: fingerprint,
            status: "active",
            requested_count: 1,
            saved_count: 0,
            refused_count: 0,
            review_group_ids: [],
            results_snapshot: []
          )
        end
        if single_shift_batch
          review_batch_id = single_shift_batch.id
          decision_source = "bulk_batch"
        end
        decision = TimekeepingShiftReviewDecision.create!(
          company: locked_company,
          clock_subject: subject,
          employee_id: subject.employee_id,
          shift: shift,
          module_switch: activation,
          review_group: review_group,
          actor_user: fresh_actor,
          decision_source: decision_source,
          review_batch_id: review_batch_id,
          decision_number: actual_dec + 1,
          supersedes_decision: latest_decision,
          shift_correction: latest_correction,
          target_source_revision: actual_corr,
          review_status: normalized_status,
          overtime_authorization_status: resolved_ot_status,
          compensable_worked_seconds: effective_calendar[:worked_seconds],
          reason: normalized_reason,
          action_key: key,
          request_fingerprint: fingerprint,
          decided_at: now,
          metadata: {
            "actor_role" => fresh_actor.role,
            "decision_source" => decision_source,
            "prior_review_status" => latest_decision&.review_status || "pending",
            "prior_overtime_authorization_status" => latest_decision&.overtime_authorization_status,
            "overtime_flagged" => policy_facts[:overtime_flagged],
            "weekly_worked_seconds" => policy_facts[:weekly_worked_seconds],
            "weekly_overtime_seconds" => policy_facts[:weekly_overtime_seconds],
            "work_profile_pay_basis" => policy_facts.dig(:work_profile, "pay_basis"),
            "work_profile_overtime_status" => policy_facts.dig(:work_profile, "overtime_status"),
            "workweek_starts_on_weekday" => policy_facts.dig(:workweek, "starts_on_weekday"),
            "material_evidence_fingerprint" => material_fp,
            "material_components" => snapshot[:material_components]
          }.merge(bulk_action_key ? { "bulk_action_key" => bulk_action_key } : {})
            .merge(review_batch_id ? { "review_batch_id" => review_batch_id.to_s } : {})
            .merge(single_shift_batch ? { "single_shift_batch" => true } : {})
            .merge(override_lock ? { "locked_period_override" => override_metadata(override_lock, fresh_actor) } : {})
        )

        AuditLog.create!(
          company_id: locked_company.id,
          user_id: fresh_actor.id,
          action: "timekeeping_shift_review#decide",
          record_type: "TimekeepingShiftReviewDecision",
          record_id: decision.id,
          metadata: {
            "shift_id" => shift.id,
            "review_group_id" => review_group.id,
            "decision_number" => decision.decision_number,
            "target_source_revision" => decision.target_source_revision,
            "review_status" => decision.review_status,
            "decision_source" => decision.decision_source,
            "review_batch_id" => decision.review_batch_id,
            "overtime_authorization_status" => decision.overtime_authorization_status,
            "compensable_worked_seconds" => decision.compensable_worked_seconds,
            "bulk_action_key" => bulk_action_key
          }.compact
        )
        record_override_audit!(company: locked_company, actor: fresh_actor, lock: override_lock, basis: override_basis, shift: shift,
          record: decision, reason: normalized_reason)
        finalize_single_shift_batch!(single_shift_batch, decision: decision, actor: fresh_actor, company: locked_company, now: now) if single_shift_batch

        shift.association(:review_decisions).reset
        payload = build_decision_response(
          company: locked_company,
          shift: shift,
          decision: decision,
          actor: fresh_actor,
          assigned_group_ids: assigned_group_ids,
          now: now
        )
        payload = payload.merge("review_batch" => serialize_batch(single_shift_batch)) if single_shift_batch
        Result.new(status_code: 201, payload: payload, replayed: false)
      end
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ValidationError.new(
        "ambiguous_cross_date_unpaid_break",
        Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_constraint_error!(error)
    end

    # Bulk review (p2.09 / p3.09): in a demo company, creates a first-class
    # reversible review batch for staff, client managers and company-scoped time
    # supervisors. Repeating the same idempotency key returns the original batch
    # result without creating duplicate decisions or overwriting newer evidence.
    # Any other company keeps the p2.09 bulk review: one decision per shift, no batch.
    def bulk_decide!(company:, actor:, action_key:, review_status:, reason:, items:)
      key = normalize_action_key!(action_key)
      status = review_status.to_s.strip
      unless BULK_STATUSES.include?(status)
        raise ValidationError.new("invalid_review_status", "Bulk review can approve or send back for correction.")
      end
      normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Give the reason for this bulk review.")
      rows = parse_bulk_items!(items)
      require_module_on!(company)
      ensure_company_reviewer_access!(company: company, actor: actor, request_method: "POST", action_name: "bulk_decide")

      # One request at a time owns an action key, company-wide: a concurrent identical retry waits
      # here, then finds the finalized batch instead of racing the row work and storing its own
      # refusals. The routing below runs under the same lock, so a request can't decide on the
      # legacy path while another creates a batch with the same key.
      with_bulk_action_lock(company, key) do
        ActiveRecord::Base.uncached do
          # Outside eligible companies, and for a retry of a bulk action recorded before batches
          # existed, keep the p2.09 one-decision-per-shift path (and its per-row refusals) untouched.
          # A retry of an action key that already has a batch stays with that batch: while review
          # batches are off it is refused, never re-run outside the batch on the legacy path.
          unless review_batches_available?(company)
            raise ReviewBatchesOff if review_batch_recorded?(company, key)

            next legacy_bulk_decide!(company: company, actor: actor, key: key, status: status, reason: normalized_reason, rows: rows)
          end
          if legacy_bulk_action_recorded?(company, key)
            next legacy_bulk_decide!(company: company, actor: actor, key: key, status: status, reason: normalized_reason, rows: rows)
          end

          assigned_group_ids = self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
          if assigned_group_ids.empty? && !client_manager_company_scope?
            raise ForbiddenError.new(
              "reviewer_scope_required",
              "You are not assigned to any timekeeping review group for this company."
            )
          end

          batch_fingerprint = Digest::SHA256.hexdigest(
            JSON.generate(
              action: "bulk_decide",
              company_id: company.id,
              actor_user_id: actor.id,
              review_status: status,
              reason: normalized_reason,
              items: rows.map do |row|
                {
                  shift_id: row[:shift_id],
                  expected_correction_revision: canonical_bulk_revision(row[:expected_correction_revision]),
                  expected_decision_number: canonical_bulk_revision(row[:expected_decision_number]),
                  expected_revision_token: canonical_bulk_revision(row[:expected_revision_token])
                }
              end
            )
          )

          process_atomic_review_batch(
            company: company, actor: actor, key: key, status: status, reason: normalized_reason,
            rows: rows, fingerprint: batch_fingerprint
          )
        end
      end
    end

    # Recent bulk approval batches strictly within the reviewer's assigned
    # review groups (p3.09, #882). Zero pay fields are ever included.
    def list_batches(company:, actor:, limit: RECENT_BATCHES_LIMIT)
      require_module_on!(company)
      raise ReviewBatchesOff unless review_batches_available?(company)
      ensure_company_reviewer_access!(company: company, actor: actor, request_method: "GET", action_name: "batches")

      assigned_group_ids = ActiveRecord::Base.uncached do
        self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      end
      if assigned_group_ids.empty? && !client_manager_company_scope?
        raise ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end

      visible = TimekeepingReviewBatch
        .where(company_id: company.id, review_status: "approved")
        .finalized
        .where("saved_count > 0")
      # A client manager reviews the whole company, including shifts with no review group.
      visible = visible.where("cardinality(review_group_ids) > 0 AND review_group_ids <@ ARRAY[?]::bigint[]", assigned_group_ids) unless client_manager_company_scope?
      visible = visible
        .includes(:actor_user, :undone_by_user)
        .recent_first
        .limit(limit)
        .to_a

      {
        "batches" => visible.map { |batch| serialize_batch(batch) }
      }
    end

    # Reversible batch undo (p3.09, #882): appends a `pending` decision for
    # each shift still at the batch's exact decision in an unlocked period, and
    # preserves untouched any shift with a newer decision, correction, evidence
    # change, locked period, or self-review restriction.
    def undo_batch!(company:, actor:, batch_id:, action_key:, reason:)
      raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      parsed_batch_id = parse_required_positive_id(batch_id, code: "invalid_batch_id", message: "Supply a valid review batch ID.")
      key = normalize_action_key!(action_key)
      normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Give a reason for undoing this batch.")
      undo_fingerprint = Digest::SHA256.hexdigest(
        JSON.generate(
          action: "undo_review_batch",
          company_id: company.id,
          batch_id: parsed_batch_id,
          actor_user_id: actor.id,
          reason: normalized_reason
        )
      )

      TimekeepingReviewBatch.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_organization.id
            raise ForbiddenError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization
            raise ReviewBatchesOff unless review_batches_available?(locked_company)

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              hold_review_batches!(locked_company)
              # Match the global lock order (Employee before User) used by
              # with_locked_review_context and PhoneClock#clock_out!.
              probed_employee_ids = TimekeepingShiftReviewDecision
                .where(company_id: locked_company.id, review_batch_id: parsed_batch_id, decision_source: "bulk_batch")
                .where.not(employee_id: nil)
                .distinct
                .order(:employee_id)
                .pluck(:employee_id)
              if probed_employee_ids.any?
                Employee.where(company_id: locked_company.id, id: probed_employee_ids).order(:id).lock("FOR SHARE").load
              end

              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor&.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor&.company_id == locked_company.id

              ensure_company_reviewer_access!(
                company: locked_company,
                actor: fresh_actor,
                request_method: "POST",
                action_name: "undo_batch"
              )

              assigned_group_ids = self.class.assigned_review_group_ids_for(
                audience: @audience,
                company: locked_company,
                actor: fresh_actor,
                lock: "FOR SHARE"
              )
              if assigned_group_ids.empty? && !client_manager_company_scope?
                raise ForbiddenError.new(
                  "reviewer_scope_required",
                  "You are not assigned to any timekeeping review group for this company."
                )
              end

              if TimekeepingReviewBatch.where(company_id: locked_company.id, undo_action_key: key).where.not(id: parsed_batch_id).exists?
                raise ConflictError.new(
                  "action_key_conflict",
                  "This action key was already used to undo another review batch."
                )
              end

              # A converted AIRE batch is refused before the batch or any subject
              # is locked: conversion holds a subject and then inserts decisions
              # that need this batch row, so locking in the other order could
              # deadlock (W-F design 2.5). An unlocked read of a column that
              # never changes; a missing batch still gets batch_not_found.
              # Someone who can't review the batch's groups gets the same answer
              # as for a missing batch, so the refusal never reveals it.
              role, converted_group_ids = TimekeepingReviewBatch.where(company_id: locked_company.id, id: parsed_batch_id)
                .where.not(finalized_at: nil).pick(:actor_role, :review_group_ids)
              if role == TimekeepingReviewBatch::CONVERTED_ACTOR_ROLE
                group_ids = Array(converted_group_ids)
                unless client_manager_company_scope? || (group_ids.any? && (group_ids - assigned_group_ids).empty?)
                  raise NotFoundError.new("batch_not_found", "Review batch was not found.")
                end

                raise ValidationError.new(
                  "batch_not_reversible",
                  "Batches converted from AIRE are AIRE's own record and can't be undone in Payroll."
                )
              end

              batch = TimekeepingReviewBatch.where(company_id: locked_company.id)
                .includes(:actor_user, :undone_by_user)
                .lock("FOR UPDATE")
                .find_by(id: parsed_batch_id)
              raise NotFoundError.new("batch_not_found", "Review batch was not found.") unless batch && batch.finalized_at.present?

              unless client_manager_company_scope? || (batch.review_group_ids.any? && (batch.review_group_ids - assigned_group_ids).empty?)
                raise ForbiddenError.new(
                  "review_group_unauthorized",
                  "You are not assigned to the review groups covered by this batch."
                )
              end

              unless batch.review_status == "approved" && batch.saved_count.positive?
                raise ValidationError.new(
                  "batch_not_reversible",
                  "Only bulk approval batches with approved shifts can be undone."
                )
              end

              if batch.undone?
                if batch.undo_action_key == key
                  if batch.undone_by_user_id != fresh_actor.id || batch.undo_request_fingerprint != undo_fingerprint
                    raise ConflictError.new(
                      "action_key_conflict",
                      "This action key was already used for a different batch undo request."
                    )
                  end

                  next Result.new(
                    status_code: 200,
                    payload: {
                      "action" => "undo_batch",
                      "batch" => serialize_batch(batch),
                      "already_undone" => false,
                      "summary" => {
                        "total" => batch.reverted_count + batch.preserved_count,
                        "reverted" => batch.reverted_count,
                        "preserved" => batch.preserved_count
                      },
                      "results" => batch.undo_results_snapshot
                    },
                    replayed: true
                  )
                end

                total = batch.reverted_count + batch.preserved_count
                next Result.new(
                  status_code: 200,
                  payload: {
                    "action" => "undo_batch",
                    "batch" => serialize_batch(batch),
                    "already_undone" => true,
                    "summary" => {
                      "total" => total,
                      "reverted" => 0,
                      "preserved" => total,
                      "previously_reverted" => batch.reverted_count,
                      "previously_preserved" => batch.preserved_count
                    },
                    "results" => batch.undo_results_snapshot
                  },
                  replayed: true
                )
              end

              now = Time.current.floor(6)
              unless undo_window_open?(batch, now)
                raise ValidationError.new(
                  "undo_window_expired",
                  "This approval can only be undone within #{UNDO_WINDOW.in_minutes.to_i} minutes of saving it. Review the shift instead.",
                  details: { "undo_expires_at" => self.class.format_precise_iso8601(undo_expires_at(batch), PayrollBusinessClock::TIME_ZONE) }
                )
              end
              batch_decisions = TimekeepingShiftReviewDecision
                .where(company_id: locked_company.id, review_batch_id: batch.id, decision_source: "bulk_batch")
                .order(:clock_subject_id, :shift_id, :id)
                .to_a

              employee_ids = batch_decisions.filter_map(&:employee_id).uniq.sort
              if (employee_ids - probed_employee_ids).any?
                raise ConflictError.new(
                  "stale_review_revision",
                  "This review batch changed while preparing undo. Refresh and retry."
                )
              end

              subject_ids = batch_decisions.map(&:clock_subject_id).uniq.sort
              subjects_by_id = TimekeepingClockSubject
                .where(company_id: locked_company.id, id: subject_ids)
                .order(:id)
                .lock("FOR UPDATE")
                .index_by(&:id)

              self_employee_ids = Timekeeping::SelfApproval.blocked_employee_ids(company: locked_company, actor: fresh_actor, lock: "FOR SHARE")

              results = batch_decisions.map do |batch_decision|
                undo_single_batch_decision!(
                  company: locked_company,
                  activation: activation,
                  actor: fresh_actor,
                  batch: batch,
                  batch_decision: batch_decision,
                  subject: subjects_by_id[batch_decision.clock_subject_id],
                  assigned_group_ids: assigned_group_ids,
                  self_employee_ids: self_employee_ids,
                  undo_action_key: key,
                  reason: normalized_reason,
                  now: now
                )
              end
              results.sort_by! { |row| row["shift_id"].to_i }

              reverted_rows = results.select { |row| row["outcome"] == "reverted" }
              preserved_rows = results.select { |row| row["outcome"] == "preserved" }

              batch.update!(
                status: "undone",
                undone_at: now,
                undone_by_user: fresh_actor,
                undo_reason: normalized_reason,
                undo_action_key: key,
                undo_request_fingerprint: undo_fingerprint,
                reverted_count: reverted_rows.size,
                preserved_count: preserved_rows.size,
                undo_results_snapshot: results
              )

              AuditLog.record!(
                user: fresh_actor,
                organization_id: locked_company.organization_id,
                company_id: locked_company.id,
                action: "timekeeping_review_batch#undo",
                record_type: "TimekeepingReviewBatch",
                record_id: batch.id,
                metadata: {
                  batch_id: batch.id,
                  undo_action_key: key,
                  actor_role: fresh_actor.role,
                  reason: normalized_reason,
                  reverted_count: reverted_rows.size,
                  preserved_count: preserved_rows.size,
                  reverted_shift_ids: reverted_rows.map { |r| r["shift_id"].to_i },
                  preserved_shift_ids: preserved_rows.map { |r| r["shift_id"].to_i }
                }
              )

              Result.new(
                status_code: 200,
                payload: {
                  "action" => "undo_batch",
                  "batch" => serialize_batch(batch.reload),
                  "already_undone" => false,
                  "summary" => {
                    "total" => results.size,
                    "reverted" => reverted_rows.size,
                    "preserved" => preserved_rows.size
                  },
                  "results" => results
                },
                replayed: false
              )
            end
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_constraint_error!(error)
    end

    def correct_shift!(
      company:, actor:, shift_id:, action_key:,
      corrected_clocked_in_at:, corrected_clocked_out_at:,
      reason:, expected_correction_revision:, expected_decision_number:,
      expected_revision_token:,
      corrected_paid_break_seconds: nil, corrected_unpaid_break_seconds: nil,
      unpaid_meal_intervals: nil, worked_meal_break_ids: nil, kept_paid_break_ids: nil, export_acknowledged: false,
      locked_period_override: false, correction_kind: nil, lunch_paid_break_id: nil
    )
      key = normalize_action_key!(action_key)
      acknowledged = parse_override_acknowledgement!(locked_period_override)
      parsed_shift_id = parse_required_positive_id(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      # mark_lunch_paid! sends no times: they and the worked lunches come from
      # the locked shift below, after access checks and the replay lookup.
      lunch_mode = !lunch_paid_break_id.nil?
      unless lunch_mode
        in_at = parse_required_timestamp!(corrected_clocked_in_at, code: "invalid_clocked_in_at", message: "Supply a valid ISO-8601 corrected_clocked_in_at timestamp.")
        out_at = parse_required_timestamp!(corrected_clocked_out_at, code: "invalid_clocked_out_at", message: "Supply a valid ISO-8601 corrected_clocked_out_at timestamp.")
      end
      normalized_reason = normalize_required_text!(reason, code: "invalid_reason", message: "Provide a reason for this shift correction.")
      exp_corr = parse_non_negative_int!(expected_correction_revision, code: "invalid_expected_revision", message: "Supply expected_correction_revision as a non-negative integer.")
      exp_dec = parse_non_negative_int!(expected_decision_number, code: "invalid_expected_revision", message: "Supply expected_decision_number as a non-negative integer.")
      exp_token = normalize_revision_token!(expected_revision_token)
      parsed_paid = parse_optional_non_negative_int!(corrected_paid_break_seconds, code: "invalid_break_seconds", message: "corrected_paid_break_seconds must be a non-negative integer.")
      parsed_unpaid = parse_optional_non_negative_int!(corrected_unpaid_break_seconds, code: "invalid_break_seconds", message: "corrected_unpaid_break_seconds must be a non-negative integer.")
      # nil means omitted: the latest correction's intervals carry forward. [] clears them.
      requested_meal_intervals = normalize_unpaid_meal_intervals!(unpaid_meal_intervals)
      # nil means omitted: the latest correction's worked lunches carry forward. [] clears them.
      requested_worked_ids = normalize_worked_meal_break_ids!(worked_meal_break_ids)
      # nil means omitted: the latest correction's kept-paid answers carry forward. [] clears them.
      requested_kept_paid_ids = normalize_kept_paid_break_ids!(kept_paid_break_ids)

      elapsed_seconds = validate_correction_interval!(in_at, out_at) unless lunch_mode

      with_locked_review_context(
        company: company,
        actor: actor,
        shift_id: parsed_shift_id,
        request_method: "POST",
        action_name: "create_correction"
      ) do |ctx|
        locked_company = ctx[:company]
        fresh_actor = ctx[:actor]
        activation = ctx[:activation]
        subject = ctx[:subject]
        shift = ctx[:shift]
        review_group = ctx[:review_group]
        assigned_group_ids = ctx[:assigned_group_ids]
        now = ctx[:now]

        # Fingerprint ONLY stable normalized incoming inputs before reading or
        # computing mutable defaults (break defaults from prior revisions).
        fingerprint_params = lunch_mode ? {
          lunch_paid_break_id: lunch_paid_break_id,
          reason: normalized_reason,
          expected_correction_revision: exp_corr,
          expected_decision_number: exp_dec,
          expected_revision_token: exp_token
        } : {
          corrected_clocked_in_at: in_at.utc.iso8601(6),
          corrected_clocked_out_at: out_at.utc.iso8601(6),
          corrected_paid_break_seconds: parsed_paid,
          corrected_unpaid_break_seconds: parsed_unpaid,
          reason: normalized_reason,
          expected_correction_revision: exp_corr,
          expected_decision_number: exp_dec,
          expected_revision_token: exp_token
        }
        # Only when sent, so corrections recorded before M9 keep replaying.
        fingerprint_params[:unpaid_meal_intervals] = requested_meal_intervals.map(&:fingerprint_value) unless requested_meal_intervals.nil?
        fingerprint_params[:worked_meal_break_ids] = requested_worked_ids unless requested_worked_ids.nil?
        fingerprint_params[:kept_paid_break_ids] = requested_kept_paid_ids unless requested_kept_paid_ids.nil?
        fingerprint_params[:correction_kind] = correction_kind if correction_kind
        fingerprint = build_fingerprint(
          action: "correct_shift",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          shift_id: shift.id,
          actor_user_id: fresh_actor.id,
          params: acknowledged ? fingerprint_params.merge(locked_period_override: true) : fingerprint_params
        )

        existing = TimekeepingShiftCorrection.find_by(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          action_key: key
        )
        if existing
          if existing.request_fingerprint != fingerprint
            raise ConflictError.new(
              "action_key_conflict",
              "This action key was already used for a different shift correction."
            )
          end

          next Result.new(
            status_code: 200,
            payload: build_correction_response(
              company: locked_company,
              shift: shift,
              correction: existing,
              actor: fresh_actor,
              assigned_group_ids: assigned_group_ids,
              now: now
            ),
            replayed: true
          )
        end

        unless shift.completed?
          raise ConflictError.new("shift_not_completed", "Only completed shifts can receive a manager correction.")
        end

        latest_correction = shift.corrections.where(company_id: locked_company.id).latest_first.first
        if lunch_mode
          # The shift's effective times and worked lunches, read under the lock.
          in_at = latest_correction&.corrected_clocked_in_at || shift.clocked_in_at
          out_at = latest_correction&.corrected_clocked_out_at || shift.clocked_out_at
          prior_worked = self.class.worked_meal_break_ids_from(latest_correction)
          raise ConflictError.new("lunch_already_paid", "This lunch is already marked paid.") if prior_worked.include?(lunch_paid_break_id)

          requested_worked_ids = (prior_worked + [ lunch_paid_break_id ]).sort
          elapsed_seconds = validate_correction_interval!(in_at, out_at)
        end
        latest_decision = shift.review_decisions.where(company_id: locked_company.id).latest_first.first
        breaks = shift.breaks.not_undone.where(company_id: locked_company.id).chronological.to_a
        punches = shift.punches.not_undone.where(company_id: locked_company.id).order(:occurred_at, :id).to_a
        recovery_events = shift.recovery_events.where(company_id: locked_company.id).order(:occurred_at, :id).to_a
        exceptions = shift.shift_exceptions.where(company_id: locked_company.id).order(:recorded_at, :id).to_a
        subject_shifts = load_effective_context_shifts_by_subject(
          company_id: locked_company.id,
          shifts: [ shift ],
          now: now,
          latest_correction_by_shift_id: { shift.id => latest_correction }
        )[subject.id] || [ shift ]
        dated_meal_waivers = load_dated_meal_waivers_by_subject(
          company_id: locked_company.id,
          shifts: [ shift ],
          now: now,
          latest_correction_by_shift_id: { shift.id => latest_correction }
        )[subject.id] || []

        snapshot = build_material_snapshot(
          company: locked_company,
          shift: shift,
          latest_correction: latest_correction,
          latest_decision: latest_decision,
          subject_shifts: subject_shifts,
          dated_meal_waivers: dated_meal_waivers,
          breaks: breaks,
          punches: punches,
          recovery_events: recovery_events,
          exceptions: exceptions,
          now: now
        )

        actual_corr = snapshot[:correction_revision]
        actual_dec = snapshot[:decision_number]
        if exp_corr != actual_corr || exp_dec != actual_dec || exp_token != snapshot[:revision_token]
          raise stale_review_conflict(
            expected_correction_revision: exp_corr,
            expected_decision_number: exp_dec,
            expected_revision_token: exp_token,
            current_correction_revision: actual_corr,
            current_decision_number: actual_dec,
            current_revision_token: snapshot[:revision_token],
            latest_correction: latest_correction,
            latest_decision: latest_decision,
            timezone: shift.timezone
          )
        end

        if in_at > now || out_at > now
          raise ValidationError.new("future_correction_time", "Corrected shift times cannot be in the future.")
        end

        meal_intervals_carried_forward = requested_meal_intervals.nil?
        meal_intervals = meal_intervals_carried_forward ? self.class.meal_intervals_from(latest_correction) : requested_meal_intervals
        meal_intervals_cleared = !meal_intervals_carried_forward && meal_intervals.empty?
        # Carried-forward intervals are validated again against this revision's shift.
        validate_unpaid_meal_intervals!(meal_intervals, breaks: breaks, exceptions: exceptions, in_at: in_at, out_at: out_at)

        worked_ids_carried_forward = requested_worked_ids.nil?
        worked_ids = worked_ids_carried_forward ? self.class.worked_meal_break_ids_from(latest_correction) : requested_worked_ids
        validate_worked_meal_break_ids!(worked_ids, breaks: breaks, meal_intervals: meal_intervals, in_at: in_at, out_at: out_at)
        kept_paid_carried_forward = requested_kept_paid_ids.nil?
        long_break_sources = long_break_correction_sources(breaks: breaks, exceptions: exceptions)
        kept_paid = resolve_kept_paid_breaks!(
          requested_kept_paid_ids, company: locked_company, shift: shift, latest_correction: latest_correction,
          sources: long_break_sources, exceptions: exceptions, meal_intervals: meal_intervals, now: now
        )
        # A lunch marked worked leaves the unpaid total; its time is worked.
        recorded_unpaid_meals = breaks.select do |brk|
          brk.completed? && !brk.paid? && brk.qualifying_unpaid_meal? &&
            brk.started_at && brk.ended_at &&
            brk.started_at >= in_at && brk.ended_at <= out_at
        end
        recorded_qualifying_unpaid = recorded_unpaid_meals.reject { |brk| worked_ids.include?(brk.id) }
          .sum { |b| b.duration_seconds.to_i }
        worked_ids_changed = !worked_ids_carried_forward &&
          worked_ids != self.class.worked_meal_break_ids_from(latest_correction)
        meal_interval_seconds = meal_intervals.sum(&:duration_seconds)
        paid_break_base = nil

        if meal_intervals.any?
          computed_unpaid = recorded_qualifying_unpaid + meal_interval_seconds
          if !parsed_unpaid.nil? && parsed_unpaid != computed_unpaid
            raise ValidationError.new(
              "meal_intervals_total_mismatch",
              "Unpaid break seconds must equal the recorded unpaid meals plus the real meal intervals (#{computed_unpaid}s). Leave them out to use that total.",
              details: {
                "requested_unpaid_break_seconds" => parsed_unpaid,
                "recorded_qualifying_unpaid_break_seconds" => recorded_qualifying_unpaid,
                "meal_interval_seconds" => meal_interval_seconds,
                "expected_unpaid_break_seconds" => computed_unpaid
              }
            )
          end
          resolved_unpaid = computed_unpaid
          replaced_seconds = replaced_break_seconds(breaks: breaks, meal_intervals: meal_intervals)
          if parsed_paid.nil?
            paid_break_base = paid_break_base_seconds(shift: shift, latest_correction: latest_correction, breaks: breaks)
            resolved_paid = [ paid_break_base - replaced_seconds, 0 ].max
          else
            resolved_paid = parsed_paid
            paid_break_base = parsed_paid + replaced_seconds
          end
        elsif meal_intervals_cleared
          # A cleared deduction can't linger: fall back to the shift's recorded totals.
          resolved_paid = parsed_paid.nil? ? shift.paid_break_seconds : parsed_paid
          resolved_unpaid = parsed_unpaid.nil? ? shift.unpaid_break_seconds : parsed_unpaid
        else
          resolved_paid = parsed_paid.nil? ? (latest_correction&.corrected_paid_break_seconds || shift.paid_break_seconds) : parsed_paid
          resolved_unpaid = parsed_unpaid.nil? ? (latest_correction&.corrected_unpaid_break_seconds || shift.unpaid_break_seconds) : parsed_unpaid
        end
        # Marking a lunch worked (or unmarking it) sets the unpaid total to
        # the named meals that still count, unless the reviewer sent one.
        if meal_intervals.empty? && parsed_unpaid.nil? && (worked_ids_changed || (worked_ids.any? && meal_intervals_cleared))
          resolved_unpaid = recorded_qualifying_unpaid
          if lunch_mode
            resolved_unpaid = lunch_paid_unpaid_seconds!(
              prior_unpaid: latest_correction&.corrected_unpaid_break_seconds || shift.unpaid_break_seconds,
              prior_reconstructed: recorded_unpaid_meals.reject { |brk| prior_worked.include?(brk.id) }.sum { |b| b.duration_seconds.to_i },
              reconstructed: recorded_qualifying_unpaid
            )
          end
        end

        if (resolved_paid + resolved_unpaid) > elapsed_seconds
          raise ValidationError.new("invalid_break_seconds", "Total break duration cannot exceed the corrected shift duration.")
        end

        in_cal = resolve_calendar(locked_company.id, in_at)
        out_work_date = PayrollBusinessClock.date_for(out_at)
        # The time it moves from and the time it moves to both count.
        override_lock, override_basis = enforce_period_lock!(
          company: locked_company, actor: fresh_actor, acknowledged: acknowledged,
          dates: Timekeeping::PeriodLocks.shift_dates(shift, correction_dates(latest_correction),
            { clock_in_work_date: in_cal[:work_date], clock_out_work_date: out_work_date })
        )

        # The dated period ownership fence (p3.16, #889): a correction writes
        # native hours, and can move a shift across native_effective_on, so
        # the shift's current and corrected Guam dates must all be dates the
        # native writer owns right now. Taken after the User lock (canonical order).
        fence_block = Timekeeping::PeriodOwnershipFence.native_block(
          company: locked_company.id,
          work_dates: [ shift.clock_in_work_date, shift.clock_out_work_date, latest_correction&.corrected_clock_in_work_date,
                        latest_correction&.corrected_clock_out_work_date, in_cal[:work_date], out_work_date ].compact.uniq,
          kind: :open
        )
        raise ConflictError.new(fence_block.code, fence_block.message, details: fence_block.details) if fence_block

        if in_cal[:work_date] < out_work_date && resolved_unpaid.positive?
          # Named meal intervals place the deduction on the right dates, so they count as exact.
          exact_unpaid_total = recorded_qualifying_unpaid + meal_interval_seconds
          if resolved_unpaid != exact_unpaid_total
            raise ValidationError.new(
              "ambiguous_cross_date_unpaid_break",
              "Cannot place an aggregate unpaid break deduction across Guam calendar dates without matching recorded qualifying unpaid meal intervals. Keep the recorded unpaid meal duration (#{exact_unpaid_total}s) or adjust the shift within a single Guam workday.",
              details: {
                "corrected_clock_in_work_date" => in_cal[:work_date].iso8601,
                "corrected_clock_out_work_date" => out_work_date.iso8601,
                "requested_unpaid_break_seconds" => resolved_unpaid,
                "recorded_qualifying_unpaid_break_seconds" => exact_unpaid_total,
                "guidance" => "Cross-midnight unpaid meal deductions must match recorded qualifying unpaid meal intervals inside the corrected shift span so compensable hours are allocated truthfully to each Pacific/Guam workday and workweek."
              }
            )
          end
        end

        worked_seconds = [ elapsed_seconds - resolved_unpaid, 0 ].max

        # Verify no overlap against other shifts of this clock subject (using each shift's
        # effective interval, treating open/active shifts as unbounded [other_in, +infinity)
        # so a completed-shift correction cannot be placed inside or after an active shift).
        overlapping = find_overlapping_effective_shift(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          exclude_shift_id: shift.id,
          in_at: in_at,
          out_at: out_at
        )
        if overlapping
          overlap_details = {}
          overlap_message = "This overlaps another shift for this worker."
          # Another review group's shift stays private: no time, date or ID.
          if self.class.shift_accessible_to_reviewer?(
            shift: overlapping,
            assigned_group_ids: assigned_group_ids,
            allow_unassigned: client_manager_company_scope?
          )
            overlap_details["conflicting_shift_id"] = overlapping.id.to_s
            overlap_message = overlap_refusal_message(overlapping, work_date: in_cal[:work_date], now: now)
          end
          raise ConflictError.new(
            "overlapping_shift",
            overlap_message,
            details: overlap_details
          )
        end

        # Time in a saved hours export (p2.05) is corrected only on the
        # reviewer's confirmation, checked here under the company lock so a
        # concurrent export can't slip in between.
        covered_exports = HoursReport::ExportGuard.require_acknowledged!(
          company: locked_company, actor: fresh_actor, audience: @audience, group_id: review_group&.id, person_key: "employee:#{subject.employee_id}",
          work_dates: [ latest_correction ? latest_correction.corrected_clock_in_work_date : shift.clock_in_work_date, in_cal[:work_date] ],
          acknowledged: export_acknowledged
        )

        prior_effective = effective_shift_values(shift, latest_correction, now: now, breaks: breaks)

        review_group ||= unassigned_audit_group!(locked_company, fresh_actor)
        correction = TimekeepingShiftCorrection.create!(
          company: locked_company,
          clock_subject: subject,
          employee_id: subject.employee_id,
          shift: shift,
          module_switch: activation,
          review_group: review_group,
          actor_user: fresh_actor,
          revision_number: actual_corr + 1,
          supersedes_correction: latest_correction,
          corrected_clocked_in_at: in_at,
          corrected_clocked_out_at: out_at,
          corrected_clock_in_work_date: in_cal[:work_date],
          corrected_clock_out_work_date: out_work_date,
          corrected_workweek_started_on: in_cal[:workweek_started_on],
          timezone: PayrollBusinessClock::TIME_ZONE,
          corrected_paid_break_seconds: resolved_paid,
          corrected_unpaid_break_seconds: resolved_unpaid,
          corrected_worked_seconds: worked_seconds,
          corrected_unpaid_meal_intervals: meal_intervals.map(&:as_stored),
          reason: normalized_reason,
          action_key: key,
          request_fingerprint: fingerprint,
          recorded_at: now,
          metadata: {
            "actor_role" => fresh_actor.role,
            "prior_clocked_in_at" => prior_effective[:clocked_in_at].utc.iso8601(6),
            "prior_clocked_out_at" => prior_effective[:clocked_out_at]&.utc&.iso8601(6),
            "prior_worked_seconds" => prior_effective[:worked_seconds],
            "prior_paid_break_seconds" => prior_effective[:paid_break_seconds],
            "prior_unpaid_break_seconds" => prior_effective[:unpaid_break_seconds],
            "prior_correction_revision" => actual_corr
          }.merge(meal_interval_correction_metadata(
            meal_intervals, carried_forward: meal_intervals_carried_forward, cleared: meal_intervals_cleared,
            paid_break_base: paid_break_base
          )).merge(worked_meal_correction_metadata(worked_ids, carried_forward: worked_ids_carried_forward,
            latest_correction: latest_correction))
            .merge(kept_paid_correction_metadata(kept_paid, carried_forward: kept_paid_carried_forward,
              flagged: long_break_sources.any?))
            .merge(correction_kind ? { "correction_kind" => correction_kind } : {})
            .merge(override_lock ? { "locked_period_override" => override_metadata(override_lock, fresh_actor) } : {})
        )

        AuditLog.create!(
          company_id: locked_company.id,
          user_id: fresh_actor.id,
          action: "timekeeping_shift_review#correct",
          record_type: "TimekeepingShiftCorrection",
          record_id: correction.id,
          metadata: {
            "shift_id" => shift.id,
            "review_group_id" => review_group.id,
            "revision_number" => correction.revision_number,
            "corrected_worked_seconds" => correction.corrected_worked_seconds,
            # The shift as reviewers saw it just before, and as corrected.
            "before_values" => correction_audit_times(prior_effective),
            "after_values" => correction_audit_times(
              clocked_in_at: correction.corrected_clocked_in_at, clocked_out_at: correction.corrected_clocked_out_at,
              worked_seconds: correction.corrected_worked_seconds, paid_break_seconds: correction.corrected_paid_break_seconds,
              unpaid_break_seconds: correction.corrected_unpaid_break_seconds
            ),
            "corrected_clock_in_work_date" => correction.corrected_clock_in_work_date.iso8601,
            "export_acknowledged" => export_acknowledged == true && covered_exports.any?,
            "covered_export_references" => covered_exports.map(&:reference),
            "unpaid_meal_interval_count" => meal_intervals.length,
            "worked_meal_break_ids" => worked_ids,
            "kept_paid_break_ids" => kept_paid.map { |row| row["break_id"].to_i }
          }.merge(correction_kind ? { "correction_kind" => correction_kind } : {})
        )
        record_override_audit!(company: locked_company, actor: fresh_actor, lock: override_lock, basis: override_basis, shift: shift,
          record: correction, reason: normalized_reason)

        shift.association(:corrections).reset
        Result.new(
          status_code: 201,
          payload: build_correction_response(
            company: locked_company,
            shift: shift,
            correction: correction,
            actor: fresh_actor,
            assigned_group_ids: assigned_group_ids,
            now: now
          ),
          replayed: false
        )
      end
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ValidationError.new(
        "ambiguous_cross_date_unpaid_break",
        Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_constraint_error!(error)
    end

    # "Mark lunch paid (worked)" (W-B safety valve, 29 CFR 785.19): one tap
    # that corrects the shift at its current effective times with this lunch
    # added to the lunches marked worked, through correct_shift! (revision
    # checks, period locks, the ownership fence, saved exports, review group
    # access and audit). The lunch's time becomes worked time on the dates it
    # fell on, so a cross-midnight lunch needs no aggregate guess. A worker's
    # "I worked during lunch" report on it reads as resolved afterwards.
    def mark_lunch_paid!(
      company:, actor:, shift_id:, break_id:, action_key:, expected_correction_revision:, expected_decision_number:,
      expected_revision_token:, reason: nil, export_acknowledged: false, locked_period_override: false
    )
      parsed_break_id = parse_required_positive_id(break_id, code: "invalid_break_id", message: "Choose the lunch to mark paid.")
      text = reason.is_a?(String) && reason.strip.present? ? reason.strip : "Worked during lunch, so the lunch is paid."
      # Everything about the shift is read inside correct_shift!'s locked
      # review context, after access checks and the action_key replay lookup,
      # so a retry replays and an out-of-scope reviewer learns nothing.
      correct_shift!(
        company: company, actor: actor, shift_id: shift_id, action_key: action_key,
        corrected_clocked_in_at: nil, corrected_clocked_out_at: nil,
        reason: text, expected_correction_revision: expected_correction_revision,
        expected_decision_number: expected_decision_number, expected_revision_token: expected_revision_token,
        export_acknowledged: export_acknowledged, locked_period_override: locked_period_override,
        correction_kind: "lunch_paid_worked", lunch_paid_break_id: parsed_break_id
      )
    end

    def attest_exception!(
      company:, actor:, shift_id:, exception_type:, action_key:,
      reason:, evidence_summary:, work_date: nil, related_shift_id: nil,
      expected_revision_token: nil
    )
      service = client_manager_company_scope? ? ClientAttestation : PhoneClock
      service.attest_exception!(
        company: company,
        actor: actor,
        shift_id: shift_id,
        exception_type: exception_type,
        action_key: action_key,
        reason: reason,
        evidence_summary: evidence_summary,
        work_date: work_date,
        related_shift_id: related_shift_id,
        expected_revision_token: expected_revision_token,
        controller_path: "api/v1/#{client_manager_company_scope? ? 'client' : 'admin'}/timekeeping_reviews",
        action_name: "attest_exception"
      )
    end

    # Computes the exact same bounded material snapshot and revision_token used
    # by queue/detail/decide/correct so locked employer attestation enforces the
    # identical reviewed-evidence freshness contract.
    def material_snapshot_for_shift(company:, shift:, now:, breaks: nil)
      latest_correction = shift.corrections.where(company_id: company.id).latest_first.first
      latest_decision = shift.review_decisions.where(company_id: company.id).latest_first.first
      break_rows = breaks || shift.breaks.not_undone.where(company_id: company.id).chronological.to_a
      punches = shift.punches.not_undone.where(company_id: company.id).order(:occurred_at, :id).to_a
      recovery_events = shift.recovery_events.where(company_id: company.id).order(:occurred_at, :id).to_a
      exceptions = shift.shift_exceptions.where(company_id: company.id).order(:recorded_at, :id).to_a
      subject_shifts = load_effective_context_shifts_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now,
        latest_correction_by_shift_id: { shift.id => latest_correction }
      )[shift.clock_subject_id] || [ shift ]
      dated_meal_waivers = load_dated_meal_waivers_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now,
        latest_correction_by_shift_id: { shift.id => latest_correction }
      )[shift.clock_subject_id] || []

      snapshot = build_material_snapshot(
        company: company,
        shift: shift,
        latest_correction: latest_correction,
        latest_decision: latest_decision,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers,
        breaks: break_rows,
        punches: punches,
        recovery_events: recovery_events,
        exceptions: exceptions,
        now: now
      )
      snapshot.merge(
        latest_correction: latest_correction,
        latest_decision: latest_decision,
        breaks: break_rows,
        exceptions: exceptions,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers
      )
    end

    # Public seam for Phase 1 native-hours projection/preview to reuse the exact
    # #914 effective material snapshot and decision-freshness verification.
    def effective_review_snapshot_for_shift(company:, shift:, now:, breaks: nil)
      snapshot = material_snapshot_for_shift(company: company, shift: shift, now: now, breaks: breaks)
      decision_current = decision_covers_current_material?(
        decision: snapshot[:latest_decision],
        latest_correction: snapshot[:latest_correction],
        current_material_fingerprint: snapshot[:material_evidence_fingerprint],
        legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
        previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
      )
      policy_summary = Timekeeping::PolicyEvaluator.shift_policy_summary(
        shift: snapshot[:effective_proxy],
        breaks: snapshot[:breaks],
        exceptions: snapshot[:exceptions],
        related_shifts: snapshot[:all_subject_proxies],
        now: now,
        extra_exceptions: snapshot[:dated_meal_waivers],
        **policy_worker_inputs(employee: shift.clock_subject&.employee, policy_facts: snapshot[:policy_facts])
      )

      snapshot.merge(decision_current: decision_current, policy_summary: policy_summary)
    end

    # Whether each shift's latest review decision still covers the material
    # evidence it was made on, for many shifts at once (the staff hours
    # report). The shifts need breaks, punches, recovery_events,
    # shift_exceptions, corrections, review_decisions and work_choice_record
    # preloaded; the subject context and waivers load in one query each, as
    # the review workspace does. A shift whose cross-date allocation is
    # ambiguous maps to false (waiting for review).
    def decision_currency_for_shifts(company:, shifts:, now:)
      return {} if shifts.empty?

      preload_batch_policy_context(company: company, shifts: shifts)
      context = load_effective_context_shifts_by_subject(company_id: company.id, shifts: shifts, now: now)
      waivers = load_dated_meal_waivers_by_subject(company_id: company.id, shifts: shifts, now: now)
      shifts.to_h do |shift|
        latest_correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
        latest_decision = shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
        subject_shifts = filter_context_shifts_for_window(
          context[shift.clock_subject_id] || [ shift ], shift: shift, window: effective_policy_window_for(shift, now: now)
        )
        snapshot = build_material_snapshot(
          company: company, shift: shift, latest_correction: latest_correction, latest_decision: latest_decision,
          subject_shifts: subject_shifts, dated_meal_waivers: waivers[shift.clock_subject_id] || [],
          # Undone breaks and punches are not evidence: approvals and the queue leave them out too.
          breaks: shift.breaks.reject(&:undone?).sort_by { |row| [ row.started_at, row.id ] },
          punches: shift.punches.reject(&:undone?).sort_by { |row| [ row.occurred_at, row.id ] },
          recovery_events: shift.recovery_events.sort_by { |row| [ row.occurred_at, row.id ] },
          exceptions: shift.shift_exceptions.sort_by { |row| [ row.recorded_at, row.id ] }, now: now
        )
        [ shift.id, decision_covers_current_material?(
          decision: latest_decision, latest_correction: latest_correction, current_material_fingerprint: snapshot[:material_evidence_fingerprint],
          legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
          previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
        ) ]
      rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
        [ shift.id, false ]
      end
    ensure
      @batch_policy_context = nil
    end

    # Practice work-line corrections (Timekeeping::WorkLines::Review) take the
    # same reviewer locks and checks as a shift correction.
    def with_shift_review_locks(company:, actor:, shift_id:, request_method:, action_name:, &)
      with_locked_review_context(company: company, actor: actor, shift_id: shift_id, request_method: request_method,
        action_name: action_name, &)
    end

    # Public batch seam for workforce hours exports (#883): each shift's
    # current review status by the same #914 material snapshot and decision
    # freshness check as the review queue, with policy context loaded once
    # per worker and the company's workweeks and the workers' work profiles
    # loaded once for the whole batch. Shifts must preload breaks, punches, recovery_events,
    # shift_exceptions, corrections, review_decisions, work_choice_record and
    # clock_subject. Context is complete worker evidence, used only to decide
    # freshness and never returned.
    def current_review_states_for(company:, shifts:, now:)
      return {} if shifts.empty?

      preload_batch_policy_context(company: company, shifts: shifts)
      context_shifts_by_subject = load_effective_context_shifts_by_subject(company_id: company.id, shifts: shifts, now: now)
      dated_waivers_by_subject = load_dated_meal_waivers_by_subject(company_id: company.id, shifts: shifts, now: now)

      shifts.each_with_object({}) do |shift, states|
        latest_correction = shift.corrections.max_by { |c| [ c.revision_number, c.id ] }
        latest_decision = shift.review_decisions.max_by { |d| [ d.decision_number, d.id ] }
        subject_shifts = filter_context_shifts_for_window(
          context_shifts_by_subject[shift.clock_subject_id] || [ shift ],
          shift: shift,
          window: effective_policy_window_for(shift, now: now)
        )
        snapshot = build_material_snapshot(
          company: company,
          shift: shift,
          latest_correction: latest_correction,
          latest_decision: latest_decision,
          subject_shifts: subject_shifts,
          dated_meal_waivers: dated_waivers_by_subject[shift.clock_subject_id] || [],
          breaks: shift.breaks.reject(&:undone?).sort_by { |b| [ b.started_at, b.id ] },
          punches: shift.punches.reject(&:undone?).sort_by { |p| [ p.occurred_at, p.id ] },
          recovery_events: shift.recovery_events.sort_by { |r| [ r.occurred_at, r.id ] },
          exceptions: shift.shift_exceptions.sort_by { |e| [ e.recorded_at, e.id ] },
          now: now
        )
        current = decision_covers_current_material?(
          decision: latest_decision,
          latest_correction: latest_correction,
          current_material_fingerprint: snapshot[:material_evidence_fingerprint],
          legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
          previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
        )
        states[shift.id] = {
          review_status: current ? latest_decision.review_status : "pending",
          decision: current ? latest_decision : nil,
          latest_correction: latest_correction,
          overtime_flagged: snapshot.dig(:policy_facts, :overtime_flagged) == true
        }
      end
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      raise ValidationError.new(
        "ambiguous_cross_date_unpaid_break",
        Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      )
    ensure
      @batch_policy_context = nil
    end

    # Public SQL authorization scope shared by the review queue and Today attention (#881),
    # filtering by immutable work_choice_record or historical worker assignment BEFORE limits.
    def authorized_shifts_scope(company_id:, target_group_ids:, include_unassigned: false, employee_id: nil, from_date: nil, to_date: nil, cursor: nil, sort: "newest")
      build_authorized_shifts_scope(
        company_id: company_id,
        target_group_ids: target_group_ids,
        include_unassigned: include_unassigned,
        employee_id: employee_id,
        from_date: from_date,
        to_date: to_date,
        cursor: cursor,
        sort: sort
      )
    end

    private

    # Returns the rounded elapsed seconds of a valid corrected interval.
    # The unpaid total after marking one lunch paid. When the shift's unpaid
    # total is still the recorded unpaid meals, only the selected lunch
    # leaves it. A prior correction that already lowered the total is kept
    # when it is at or below the new total (the lunch was already paid in
    # effect), so marking a lunch paid never lowers worked time. Any other
    # aggregate can't be mapped to individual lunches: it is refused, and
    # the reviewer sets the break totals in a regular correction.
    def lunch_paid_unpaid_seconds!(prior_unpaid:, prior_reconstructed:, reconstructed:)
      return reconstructed if prior_unpaid == prior_reconstructed
      return prior_unpaid if prior_unpaid <= reconstructed

      raise ValidationError.new(
        "lunch_paid_ambiguous_unpaid_total",
        "An earlier correction changed this shift's unpaid break total, so this lunch can't be marked paid on its own. " \
          "Correct the shift's break totals instead.",
        details: {
          "current_unpaid_break_seconds" => prior_unpaid,
          "recorded_unpaid_meal_seconds" => prior_reconstructed
        }
      )
    end

    def validate_correction_interval!(in_at, out_at)
      if out_at <= in_at
        raise ValidationError.new("invalid_shift_interval", "Corrected clock-out must be after corrected clock-in.")
      end

      elapsed_seconds = TimekeepingShift.rounded_interval_seconds(in_at, out_at)
      if elapsed_seconds > MAX_CORRECTION_SHIFT_SECONDS
        raise ValidationError.new("shift_too_long", "Corrected shift duration cannot exceed 24 hours.")
      end

      elapsed_seconds
    end

    # The company's workweek rows and the batch workers' work profiles, read
    # once, so the per-shift policy facts do no queries of their own.
    def preload_batch_policy_context(company:, shifts:)
      employee_ids = shifts.filter_map { |shift| shift.clock_subject&.employee_id }.uniq
      @batch_policy_context = {
        company_id: company.id,
        workweeks: CompanyWorkweek.where(company_id: company.id).order(effective_on: :desc, id: :desc).to_a,
        profiles: EmployeeWorkProfile.where(company_id: company.id, employee_id: employee_ids)
          .order(effective_on: :desc, id: :desc).group_by(&:employee_id)
      }
    end

    def batch_policy_context_for(company_id)
      context = @batch_policy_context
      context if context && context[:company_id] == company_id
    end

    def policy_workweek_for(company_id, date)
      context = batch_policy_context_for(company_id)
      return CompanyWorkweek.for_date(company_id, date) unless context

      context[:workweeks].find { |row| row.effective_on <= date && (row.ends_on.nil? || row.ends_on >= date) }
    end

    def policy_earliest_workweek_effective_on(company_id)
      context = batch_policy_context_for(company_id)
      return CompanyWorkweek.where(company_id: company_id).minimum(:effective_on) unless context

      context[:workweeks].map(&:effective_on).min
    end

    # The worker facts the Guam break rules read: date of birth for the minors
    # rule (19 GCA § 11106(d)) and the confirmed-exempt flag that lifts the
    # adult 5-hour meal flag (22 GCA § 3107(c)). Exempt is the same definition
    # overtime uses (compute_pay_policy_facts): a confirmed work profile marked
    # exempt on the shift's effective clock-in date. Anything else (unconfirmed,
    # needs review, nonexempt, contractor, no profile) keeps the meal flag.
    def policy_worker_inputs(employee:, policy_facts:)
      profile = policy_facts.is_a?(Hash) ? policy_facts[:work_profile] : nil
      profile = {} unless profile.is_a?(Hash)
      {
        date_of_birth: employee&.date_of_birth,
        exempt: profile["confirmation_status"] == "confirmed" && profile["overtime_status"] == "exempt"
      }
    end

    def policy_work_profile_for(company_id, employee_id, date)
      context = batch_policy_context_for(company_id)
      return EmployeeWorkProfile.for_date(employee_id, date) unless context

      Array(context[:profiles][employee_id]).find { |row| row.effective_on <= date && (row.ends_on.nil? || row.ends_on >= date) }
    end

    def require_module_on!(company)
      raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def ensure_company_reviewer_access!(company:, actor:, request_method:, action_name:)
      return if self.class.can_review_company?(audience: @audience, user: actor, company: company, request_method: request_method, action_name: action_name)

      raise ForbiddenError.new(
        "review_unauthorized",
        "You are not authorized to access timekeeping shift review for this company."
      )
    end

    def assigned_review_groups_for(company:, actor:)
      group_ids = self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      return [] if group_ids.empty?

      TimekeepingReviewGroup.where(company_id: company.id, id: group_ids).ordered.to_a
    end

    def build_authorized_shifts_scope(company_id:, target_group_ids:, include_unassigned:, employee_id:, from_date:, to_date:, cursor: nil, sort: "newest")
      resolved_group_sql = "(CASE WHEN wcr.id IS NOT NULL THEN wcr.review_group_id ELSE hist_wa.review_group_id END)"

      scope = TimekeepingShift.not_undone.where(company_id: company_id)
        .joins(
          "LEFT JOIN timekeeping_work_choice_records wcr " \
          "ON wcr.shift_id = timekeeping_shifts.id AND wcr.company_id = timekeeping_shifts.company_id"
        )
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT wa.review_group_id " \
          "  FROM timekeeping_worker_assignments wa " \
          "  WHERE wa.company_id = timekeeping_shifts.company_id " \
          "    AND wa.clock_subject_id = timekeeping_shifts.clock_subject_id " \
          "    AND wa.assigned_at <= timekeeping_shifts.clocked_in_at " \
          "    AND (wa.superseded_at IS NULL OR wa.superseded_at > timekeeping_shifts.clocked_in_at) " \
          "  ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC " \
          "  LIMIT 1" \
          ") hist_wa ON TRUE"
        )
      scope = scope.where("#{resolved_group_sql} IN (?)", target_group_ids) unless include_unassigned

      if employee_id
        scope = scope.joins(:clock_subject).where(timekeeping_clock_subjects: { employee_id: employee_id })
      end

      if from_date || to_date
        scope = scope.joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT c.corrected_clock_in_work_date, c.corrected_clock_out_work_date " \
          "  FROM timekeeping_shift_corrections c " \
          "  WHERE c.company_id = timekeeping_shifts.company_id " \
          "    AND c.shift_id = timekeeping_shifts.id " \
          "  ORDER BY c.revision_number DESC, c.id DESC " \
          "  LIMIT 1" \
          ") latest_corr ON TRUE"
        )
        if from_date
          scope = scope.where(
            "COALESCE(latest_corr.corrected_clock_out_work_date, timekeeping_shifts.clock_out_work_date, " \
            "latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) >= ?",
            from_date
          )
        end
        if to_date
          scope = scope.where(
            "COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) <= ?",
            to_date
          )
        end
      end

      if cursor
        scope = scope.where(
          "(timekeeping_shifts.clocked_in_at, timekeeping_shifts.id) #{sort == 'oldest' ? '>' : '<'} (?, ?)",
          cursor[:clocked_in_at],
          cursor[:id]
        )
      end

      scope
    end

    def workspace_summary(rows, include_hours_alerts:)
      {
        "total_shifts" => rows.length,
        # Waiting for review means a finished shift, as on Today and the cutoff.
        # A shift still in progress can't be approved yet, so it counts apart.
        "pending_count" => rows.count { |r| r["status"] == "completed" && r["current_review_status"] == "pending" },
        "open_count" => rows.count { |r| %w[working on_break].include?(r["status"]) },
        "approved_count" => rows.count { |r| r["current_review_status"] == "approved" },
        # Approved, with the overtime still waiting for a yes or no. These are in "To do" too.
        "overtime_waiting_count" => rows.count { |r| overtime_waiting?(r) },
        "denied_count" => rows.count { |r| r["current_review_status"] == "denied" },
        "needs_correction_count" => rows.count { |r| r["current_review_status"] == "needs_correction" },
        "exceptions_count" => rows.count { |r| r["has_exceptions"] },
        "needs_attention_count" => rows.count { |r| r["needs_attention"] },
        "overtime_flagged_count" => rows.count { |r| r.dig("compensable_time", "overtime_flagged") },
        "auto_closed_count" => rows.count { |r| r["auto_closure"] },
        "stuck_count" => rows.count { |r| r["stuck"] },
        "period_locked_count" => rows.count { |r| r["period_lock"] },
        **(include_hours_alerts ? { "hours_alert_count" => rows.count { |r| r.dig("hours_alert", "triggered") } } : {})
      }
    end

    def to_do?(row)
      CutoffPendingApprovals.to_do?(**row_statuses(row))
    end

    def overtime_waiting?(row)
      CutoffPendingApprovals.overtime_waiting?(**row_statuses(row))
    end

    def row_statuses(row)
      { review_status: row["current_review_status"], overtime_status: row.dig("compensable_time", "overtime_authorization_status") }
    end

    # One answer for the card's color, the count and the list "Needs attention" opens.
    # Overtime and a flagged location are already in has_exceptions.
    def needs_attention?(row)
      settled = row["current_review_status"] == "approved"
      return true if row["has_exceptions"] || row["stuck"] || row["current_review_status"] == "needs_correction"
      return true if %w[working on_break].include?(row["status"])
      return true if row["auto_closure"] && !row.dig("effective", "corrected")

      !settled && row.dig("attendance", "unscheduled_review_required") == true
    end

    def apply_flag_filter(scope, flag, now)
      case flag
      when "auto_closed"
        scope.where(
          "EXISTS (SELECT 1 FROM timekeeping_shift_auto_closures ac " \
          "WHERE ac.company_id = timekeeping_shifts.company_id AND ac.shift_id = timekeeping_shifts.id)"
        )
      when "stuck"
        scope.where(status: TimekeepingShift::ACTIVE_STATUSES)
          .where("timekeeping_shifts.clocked_in_at <= ?", now - Timekeeping::StuckShifts::THRESHOLD)
      when "unscheduled"
        scope.where(
          "EXISTS (SELECT 1 FROM timekeeping_shift_attendances sa WHERE sa.company_id = timekeeping_shifts.company_id " \
          "AND sa.shift_id = timekeeping_shifts.id AND sa.unscheduled_review_required)"
        )
      when "staff_assisted"
        scope.where(
          "EXISTS (SELECT 1 FROM timekeeping_punches sp WHERE sp.company_id = timekeeping_shifts.company_id " \
          "AND sp.shift_id = timekeeping_shifts.id AND sp.capture_channel = 'manual_recovery' AND sp.metadata ->> 'staff_assisted' = 'true')"
        )
      when "missing_category"
        scope.where(status: "completed")
          .where("wcr.work_category_id IS NULL")
          .where(
            "NOT EXISTS (SELECT 1 FROM timekeeping_work_category_switches swcs " \
            "WHERE swcs.company_id = timekeeping_shifts.company_id AND swcs.shift_id = timekeeping_shifts.id)"
          )
          .where(
            "EXISTS (SELECT 1 FROM timekeeping_worker_assignments twa " \
            "INNER JOIN timekeeping_worker_assignment_categories twac " \
            "  ON twac.worker_assignment_id = twa.id AND twac.company_id = twa.company_id " \
            "INNER JOIN timekeeping_work_categories twc " \
            "  ON twc.id = twac.work_category_id AND twc.company_id = twa.company_id " \
            "WHERE twa.company_id = timekeeping_shifts.company_id " \
            "  AND twa.clock_subject_id = timekeeping_shifts.clock_subject_id " \
            "  AND twa.status = 'active' " \
            "  AND twc.status = 'active')"
          )
      else
        scope
      end
    end

    # Locked periods that could touch these shifts, read once per page.
    def locks_for_shifts(company_id, shifts)
      return [] if shifts.empty?

      dates = shifts.flat_map do |shift|
        [ shift.clock_in_work_date, shift.clock_out_work_date || PayrollBusinessClock.today,
          *shift.corrections.flat_map { |c| [ c.corrected_clock_in_work_date, c.corrected_clock_out_work_date ] } ]
      end.compact
      TimekeepingPeriodLock.locked.where(company_id: company_id).covering_range(dates.min, dates.max).order(:starts_on).to_a
    end

    def period_lock_for(shift, latest_correction, locks)
      return nil if locks.blank?

      from, to = Timekeeping::PeriodLocks.shift_dates(shift, correction_dates(latest_correction))
      lock = locks.find { |row| row.starts_on <= to && row.ends_on >= from }
      lock && Timekeeping::PeriodLocks.serialize_brief(lock)
    end

    def serialize_auto_closure(shift, corrections = shift.corrections.to_a, current_review_status: nil)
      closure = shift.auto_closure
      return nil unless closure

      # The reviewed outcome sits beside the system's close, which never
      # changes: the latest correction a reviewer recorded after it and the
      # shift's current review status (a correction supersedes an earlier
      # decision).
      correction = corrections.select { |row| row.recorded_at >= closure.created_at }.max_by { |row| [ row.revision_number, row.id ] }

      {
        "id" => closure.id.to_s,
        "author" => "system",
        "prior_status" => closure.prior_status,
        "threshold_hours" => closure.threshold_seconds / 3600.0,
        "original_clocked_in_at" => self.class.format_precise_iso8601(closure.original_clocked_in_at, shift.timezone),
        "closed_at" => self.class.format_precise_iso8601(closure.closed_at, shift.timezone),
        "detected_at" => self.class.format_precise_iso8601(closure.detected_at, shift.timezone),
        "required_details_missing" => closure.required_details_missing,
        "missing_details" => closure.metadata["missing_details"] || [],
        "period_locked" => closure.period_locked,
        "reason" => closure.reason,
        "review_outcome" => {
          "corrected" => correction.present?,
          "corrected_clocked_in_at" => correction && self.class.format_precise_iso8601(correction.corrected_clocked_in_at, shift.timezone),
          "corrected_clocked_out_at" => correction && self.class.format_precise_iso8601(correction.corrected_clocked_out_at, shift.timezone),
          "corrected_worked_seconds" => correction&.corrected_worked_seconds,
          "corrected_by" => correction && actor_label(correction.actor_user),
          "corrected_at" => correction && self.class.format_precise_iso8601(correction.recorded_at, shift.timezone),
          "review_status" => current_review_status || "pending"
        }
      }
    end

    # Everything that happened to the shift, oldest first: punches (worker,
    # kiosk or staff), recovery, the automatic close, corrections and
    # decisions, each with who did it and why.
    def build_history(shift, punches, recovery_events, corrections, decisions, clock_rules_view: false)
      zone = shift.timezone
      events = punches.map do |punch|
        staff = punch.metadata&.dig("staff_assisted") == true
        worker_entered_at = worker_entered_stop_recorded_at(punch, recovery_events)
        channel, summary =
          if staff
            [ "staff_assisted", "Staff #{punch.punch_type.tr('_', '-')}" ]
          elsif worker_entered_at
            [ "worker", worker_entered_stop_summary(punch, worker_entered_at) ]
          elsif punch_entered_by(punch) == "worker"
            [ "worker", "Worker-entered #{punch.punch_type.tr('_', '-')}" ]
          else
            [ punch.capture_channel, punch.punch_type.tr("_", "-").capitalize ]
          end
        {
          "kind" => punch.punch_type,
          "at" => punch.created_at || punch.occurred_at,
          "occurred_at" => self.class.format_precise_iso8601(punch.occurred_at, zone),
          "actor" => punch.capture_channel == "kiosk" ? "Kiosk" : actor_label(punch.actor_user),
          "channel" => channel,
          "reason" => punch.metadata&.dig("reason"),
          "summary" => summary
        }
      end
      events += recovery_events.map do |event|
        {
          "kind" => "recovery", "at" => event.occurred_at, "occurred_at" => self.class.format_precise_iso8601(event.occurred_at, zone),
          "actor" => actor_label(event.actor_user), "channel" => event.changes_summary&.dig("staff_assisted") ? "staff_assisted" : "worker",
          "reason" => event.reason, "summary" => event.changes_summary&.dig("summary") || event.recovery_kind.humanize
        }
      end
      if (closure = shift.auto_closure)
        events << {
          "kind" => "auto_close", "at" => closure.detected_at, "occurred_at" => self.class.format_precise_iso8601(closure.closed_at, zone),
          "actor" => "System", "channel" => "system", "reason" => closure.reason,
          "summary" => "Closed automatically after #{(closure.threshold_seconds / 3600.0).round(1).to_s.delete_suffix('.0')} hours open"
        }
      end
      # Demo-only (p3.02): never shown where the clock rules view is closed.
      events += (clock_rules_view ? shift.work_category_switches : []).map do |switch|
        staff = switch.capture_channel == "manual_recovery"
        {
          "kind" => "work_category_switch", "at" => switch.created_at,
          "occurred_at" => self.class.format_precise_iso8601(switch.switched_at, zone),
          "actor" => staff ? actor_label(switch.actor_user) : "Worker", "channel" => staff ? "staff_assisted" : "phone",
          "reason" => switch.reason,
          "summary" => "Switched work from #{switch.from_work_category_name || Timekeeping::CategorySwitches::NO_CATEGORY_NAME} " \
            "to #{switch.to_work_category_name}"
        }
      end
      events += corrections.map do |correction|
        override = correction.metadata&.dig("locked_period_override")
        {
          "kind" => "correction", "at" => correction.recorded_at, "occurred_at" => self.class.format_precise_iso8601(correction.recorded_at, zone),
          "actor" => actor_label(correction.actor_user), "channel" => "review", "reason" => correction.reason,
          "summary" => "Correction #{correction.revision_number}: #{self.class.format_precise_iso8601(correction.corrected_clocked_in_at, zone)} to " \
            "#{self.class.format_precise_iso8601(correction.corrected_clocked_out_at, zone)}#{' (locked period override)' if override}" \
            "#{" · #{SelfApproval.label_for(correction)}" if SelfApproval.self_review?(correction)}",
          "locked_period_override" => override.present?
        }
      end
      events += decisions.map do |decision|
        override = decision.metadata&.dig("locked_period_override")
        if decision.auto_approval?
          {
            "kind" => "decision", "at" => decision.decided_at, "occurred_at" => self.class.format_precise_iso8601(decision.decided_at, zone),
            "actor" => "System", "channel" => "auto_approval",
            "reason" => decision.reason,
            "summary" => "Decision #{decision.decision_number}: approved automatically",
            "locked_period_override" => false
          }
        elsif decision.batch_undo?
          {
            "kind" => "decision", "at" => decision.decided_at, "occurred_at" => self.class.format_precise_iso8601(decision.decided_at, zone),
            "actor" => actor_label(decision.actor_user), "channel" => "batch_undo",
            "reason" => decision.reason,
            "summary" => "Decision #{decision.decision_number}: returned to pending (batch undo)" \
              "#{" · #{SelfApproval.label_for(decision)}" if SelfApproval.self_review?(decision)}",
            "locked_period_override" => false
          }
        else
          # A single decision saved in its own 1-shift batch (UNDO_WINDOW) is still a single review.
          single = decision.metadata.is_a?(Hash) && decision.metadata["single_shift_batch"] == true
          bulk = (decision.bulk_batch? && !single) || decision.metadata&.dig("bulk_action_key").present?
          {
            "kind" => "decision", "at" => decision.decided_at, "occurred_at" => self.class.format_precise_iso8601(decision.decided_at, zone),
            "actor" => actor_label(decision.actor_user), "channel" => bulk ? "bulk_review" : "review",
            "reason" => decision.reason,
            "summary" => "Decision #{decision.decision_number}: #{decision.review_status.humanize.downcase}" \
              "#{' (bulk)' if bulk}#{' (locked period override)' if override}" \
              "#{" · #{SelfApproval.label_for(decision)}" if SelfApproval.self_review?(decision)}",
            "locked_period_override" => override.present?
          }
        end
      end
      events.sort_by { |event| event["at"] }.map { |event| event.except("at") }
    end

    # Who typed in a punch that wasn't clocked live: "worker" when it was saved
    # through their own employee account, "staff" when it was entered for them
    # in review. The entry channel decides, not the user: a supervisor logging
    # their own work in the employee app is a worker here. nil for live punches
    # and for imported history, which neither entered.
    def punch_entered_by(punch)
      return nil unless punch.capture_channel == "manual_recovery"
      return "staff" if punch.metadata&.dig("staff_assisted") == true

      "worker" if punch.employee_account_link_id.present?
    end

    # When the worker entered this clock-out time themselves ("I stopped
    # earlier" on the kiosk, the missed clock-out recovery on the phone), the
    # moment they entered it. nil for a live punch and for staff entries.
    def worker_entered_stop_recorded_at(punch, recovery_events)
      return nil unless punch.punch_type == "clock_out"

      metadata = punch.metadata || {}
      return nil if metadata["staff_assisted"] == true

      if metadata["stopped_earlier"] == true
        return Time.iso8601(metadata["reported_at"].to_s)
      end
      return nil unless punch.capture_channel == "manual_recovery"

      recovery_events.find { |event| event.recovery_kind == "missed_clock_out" }&.occurred_at
    rescue ArgumentError
      punch.created_at
    end

    def worker_entered_stop_summary(punch, recorded_at)
      recorded = recorded_at.in_time_zone(punch.timezone)
      format = recorded.to_date == punch.occurred_at.in_time_zone(punch.timezone).to_date ? "%-l:%M %p" : "%-l:%M %p on %a, %b %-d"
      "Worker-entered clock-out (recorded at #{recorded.strftime(format)})"
    end

    def actor_label(user)
      return "Unknown" unless user

      user.name.presence || user.email
    end

    def encode_cursor(shift)
      payload = JSON.generate(
        "v" => CURSOR_VERSION,
        "clocked_in_at" => shift.clocked_in_at.utc.iso8601(6),
        "id" => shift.id
      )
      Base64.urlsafe_encode64(payload, padding: false)
    end

    def parse_optional_cursor(raw)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
      unless raw.is_a?(String)
        raise ValidationError.new("invalid_cursor", "Invalid pagination cursor.")
      end

      token = raw.strip
      if token.length > MAX_CURSOR_LENGTH || !token.match?(/\A[A-Za-z0-9_-]+\z/)
        raise ValidationError.new("invalid_cursor", "Invalid pagination cursor.")
      end

      decoded = Base64.urlsafe_decode64(token)
      parsed = JSON.parse(decoded)
      unless parsed.is_a?(Hash) && parsed.keys.sort == %w[clocked_in_at id v] &&
          parsed["v"] == CURSOR_VERSION &&
          parsed["clocked_in_at"].is_a?(String) &&
          parsed["id"].is_a?(Integer) && parsed["id"].positive? && parsed["id"] <= (2**63 - 1)
        raise ValidationError.new("invalid_cursor", "Invalid pagination cursor.")
      end

      clocked_in_at = Time.iso8601(parsed["clocked_in_at"]).utc.floor(6)
      { clocked_in_at: clocked_in_at, id: parsed["id"] }
    rescue ArgumentError, JSON::ParserError
      raise ValidationError.new("invalid_cursor", "Invalid pagination cursor.")
    end

    def effective_policy_window_for(shift, latest_correction = nil, now:)
      correction = if latest_correction.nil? && shift.association(:corrections).loaded?
        shift.corrections.max_by { |c| [ c.revision_number, c.id ] }
      elsif latest_correction.nil?
        shift.corrections.where(company_id: shift.company_id).latest_first.first
      else
        latest_correction
      end

      eff_in = correction ? correction.corrected_clocked_in_at : shift.clocked_in_at
      eff_out = (correction ? correction.corrected_clocked_out_at : shift.clocked_out_at) || now
      min_date = correction ? correction.corrected_clock_in_work_date : shift.clock_in_work_date
      max_date = (correction ? correction.corrected_clock_out_work_date : shift.clock_out_work_date) || PayrollBusinessClock.date_for(eff_out)
      max_date = min_date if max_date < min_date

      ww_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(min_date - 6.days)
      _, ww_end = Timekeeping::PolicyEvaluator.guam_day_bounds(max_date + 6.days)
      window_start = [ ww_start, eff_in - 24.hours ].min
      window_end = [ ww_end, eff_out + 24.hours ].max
      [ window_start, window_end ]
    end

    def merge_time_windows(windows)
      sorted = windows.sort_by(&:first)
      merged = []
      sorted.each do |w_start, w_end|
        if merged.empty? || w_start > merged.last[1]
          merged << [ w_start, w_end ]
        elsif w_end > merged.last[1]
          merged.last[1] = w_end
        end
      end
      merged
    end

    def load_effective_context_shifts_by_subject(company_id:, shifts:, now:, latest_correction_by_shift_id: nil)
      return {} if shifts.empty?

      shifts_by_subject = shifts.group_by(&:clock_subject_id)
      windows_by_subject = shifts_by_subject.transform_values do |subject_batch|
        merge_time_windows(
          subject_batch.map do |s|
            corr = latest_correction_by_shift_id ? latest_correction_by_shift_id[s.id] : nil
            effective_policy_window_for(s, corr, now: now)
          end
        )
      end

      base_scope = TimekeepingShift.not_undone.where(company_id: company_id).with_latest_correction_bounds

      combined_scope = nil
      windows_by_subject.each do |subject_id, intervals|
        intervals.each do |w_start, w_end|
          branch = base_scope.where(clock_subject_id: subject_id).where(
            "COALESCE(latest_corr.corrected_clocked_in_at, timekeeping_shifts.clocked_in_at) < ? " \
            "AND (COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at) IS NULL " \
            "OR COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at) > ?)",
            w_end,
            w_start
          )
          combined_scope = combined_scope ? combined_scope.or(branch) : branch
        end
      end

      loaded = if combined_scope
        combined_scope
          .includes(:breaks, { shift_exceptions: %i[actor_user kiosk_device] }, :corrections, :work_choice_record)
          .to_a
      else
        []
      end

      by_subject = loaded.group_by(&:clock_subject_id)
      shifts_by_subject.each do |subject_id, batch_shifts|
        existing = by_subject[subject_id] ||= []
        existing_ids = existing.map(&:id).to_set
        batch_shifts.each do |s|
          existing << s unless existing_ids.include?(s.id)
        end
      end
      by_subject
    end

    # Bounded query for enduring dated meal waiver evidence on the exact Pacific/Guam
    # work dates covered by the target shift(s), even if the waiver's original anchor
    # shift was later corrected outside the bounded policy window.
    def load_dated_meal_waivers_by_subject(company_id:, shifts:, now:, latest_correction_by_shift_id: nil)
      return {} if shifts.empty?

      dates_by_subject = Hash.new { |h, k| h[k] = Set.new }
      shifts.each do |shift|
        corr = if latest_correction_by_shift_id && latest_correction_by_shift_id.key?(shift.id)
          latest_correction_by_shift_id[shift.id]
        elsif shift.association(:corrections).loaded?
          shift.corrections.max_by { |c| [ c.revision_number, c.id ] }
        else
          shift.corrections.where(company_id: company_id).latest_first.first
        end

        eff_out = (corr ? corr.corrected_clocked_out_at : shift.clocked_out_at) || now
        min_date = corr ? corr.corrected_clock_in_work_date : shift.clock_in_work_date
        max_date = (corr ? corr.corrected_clock_out_work_date : shift.clock_out_work_date) || PayrollBusinessClock.date_for(eff_out)
        max_date = min_date if max_date < min_date

        (min_date..max_date).each { |d| dates_by_subject[shift.clock_subject_id] << d }
      end

      subject_ids = dates_by_subject.keys
      all_dates = dates_by_subject.values.flat_map(&:to_a).uniq
      return {} if subject_ids.empty? || all_dates.empty?

      TimekeepingShiftException
        .where(
          company_id: company_id,
          clock_subject_id: subject_ids,
          exception_type: "meal_waiver",
          work_date: all_dates
        )
        .includes(:actor_user, shift: :work_choice_record)
        .to_a
        .group_by(&:clock_subject_id)
    end

    def filter_context_shifts_for_window(context_shifts, shift:, window:)
      w_start, w_end = window
      context_shifts.select do |other|
        next true if other.id == shift.id

        other_latest = other.corrections.max_by { |c| [ c.revision_number, c.id ] }
        other_in = other_latest ? other_latest.corrected_clocked_in_at : other.clocked_in_at
        other_out = other_latest ? other_latest.corrected_clocked_out_at : other.clocked_out_at
        other_in < w_end && (other_out.nil? || other_out > w_start)
      end
    end

    def find_overlapping_effective_shift(company_id:, clock_subject_id:, exclude_shift_id:, in_at:, out_at:)
      TimekeepingShift.not_undone.where(company_id: company_id, clock_subject_id: clock_subject_id)
        .where.not(id: exclude_shift_id)
        .overlapping_effective_interval(in_at, out_at)
        .includes(:work_choice_record)
        .order(:id)
        .first
    end

    # Names the shift in the way by the start time it counts with now, a
    # reviewer's correction included. Only for a shift this reviewer can open.
    def overlap_refusal_message(overlapping, work_date:, now:)
      latest_correction = overlapping.corrections.where(company_id: overlapping.company_id).latest_first.first
      effective = effective_shift_values(overlapping, latest_correction, now: now)
      zone = overlapping.timezone.presence || PayrollBusinessClock::TIME_ZONE
      started = effective[:clocked_in_at].in_time_zone(zone).strftime("%-I:%M %p")
      started = "#{effective[:clock_in_work_date].strftime('%b %-d')}, #{started}" if effective[:clock_in_work_date] != work_date
      "This overlaps their #{'active ' if effective[:clocked_out_at].nil?}#{started} shift."
    end

    def preload_historical_assignments(company_id, subject_ids)
      return {} if subject_ids.empty?

      TimekeepingWorkerAssignment
        .where(company_id: company_id, clock_subject_id: subject_ids)
        .to_a
        .group_by(&:clock_subject_id)
    end

    # Decisions and corrections require a tenant-scoped group FK. For a
    # historically unassigned shift, record an archived audit group only on
    # the first successful write. It can never assign a worker or reviewer,
    # and the shift's original group (nil) remains the scope for all reads.
    def unassigned_audit_group!(company, actor)
      raise ForbiddenError unless client_manager_company_scope?

      connection = ApplicationRecord.connection
      key = connection.quote("timekeeping_unassigned_reviews:#{company.id}")
      connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{key}, 0))")
      group = TimekeepingReviewGroup.unassigned_audit.find_or_create_by!(company: company) do |row|
        row.name = "Unassigned shifts"
        row.created_by_user = row.archived_by_user = actor
        row.archived_at = Time.current
      end
      if group.previously_new_record?
        AuditLog.record!(actor: AuditActor.system_job("Timekeeping"), user: nil, company_id: company.id,
          action: "timekeeping_review_group#create_unassigned_audit_group", record_type: "TimekeepingReviewGroup",
          record_id: group.id, metadata: { triggered_by_user_id: actor.id })
      end
      group
    end

    # hold_clock_rules: a review batch row (p3.09) also holds the company's
    # open clock rules switch, after the phone clock activation (parent
    # before child) and before any worker or shift lock, so no batch decision
    # is written once timekeeping.clock_rules is switched off. :soft holds it
    # when it is open and yields clock_rules_held: false instead of raising.
    def with_locked_review_context(company:, actor:, shift_id:, request_method:, action_name:, hold_clock_rules: false)
      raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      TimekeepingShift.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_organization.id
            raise ForbiddenError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              clock_rules_held = if hold_clock_rules == :soft
                review_batches_available?(locked_company) && Timekeeping::ClockRules.hold_opt_in?(locked_company)
              elsif hold_clock_rules
                hold_review_batches!(locked_company)
                true
              else
                false
              end
              shift_probe = TimekeepingShift.not_undone.where(company_id: locked_company.id)
                .joins(:clock_subject)
                .where(id: shift_id)
                .pick(:clock_subject_id, "timekeeping_clock_subjects.employee_id")
              probed_subject_id, probed_employee_id = shift_probe

              locked_employee = if probed_employee_id.present?
                Employee.lock("FOR SHARE").find_by(id: probed_employee_id, company_id: locked_company.id)
              end

              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor&.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor&.company_id == locked_company.id

              ensure_company_reviewer_access!(
                company: locked_company,
                actor: fresh_actor,
                request_method: request_method,
                action_name: action_name
              )

              assigned_group_ids = self.class.assigned_review_group_ids_for(
                audience: @audience,
                company: locked_company,
                actor: fresh_actor,
                lock: "FOR SHARE"
              )
              if assigned_group_ids.empty? && !client_manager_company_scope?
                raise ForbiddenError.new(
                  "reviewer_scope_required",
                  "You are not assigned to any timekeeping review group for this company."
                )
              end

              raise NotFoundError unless probed_subject_id

              subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by!(
                id: probed_subject_id,
                company_id: locked_company.id
              )
              if subject.employee_id.present? && locked_employee&.id != subject.employee_id
                raise ConflictError.new("shift_not_found", "Shift subject changed; retry review.")
              end

              if Timekeeping::SelfApproval.blocks?(company: locked_company, actor: fresh_actor, employee_id: subject.employee_id, lock: "FOR SHARE")
                raise ForbiddenError.new(
                  "self_review_forbidden",
                  "A worker cannot review or correct their own shift."
                )
              end

              shift = TimekeepingShift.not_undone.where(
                company_id: locked_company.id,
                clock_subject_id: subject.id
              ).lock("FOR UPDATE").find_by(id: shift_id)
              raise NotFoundError unless shift

              group_id = self.class.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
              unless group_id ? assigned_group_ids.include?(group_id) : client_manager_company_scope?
                raise ForbiddenError.new(
                  "review_group_unauthorized",
                  "You are not assigned to the review group for this shift."
                )
              end

              review_group = if group_id
                TimekeepingReviewGroup.where(company_id: locked_company.id).lock("FOR SHARE").find(group_id)
              end

              yield(
                company: locked_company,
                actor: fresh_actor,
                activation: activation,
                subject: subject,
                shift: shift,
                review_group: review_group,
                assigned_group_ids: assigned_group_ids,
                clock_rules_held: clock_rules_held,
                now: Time.current.floor(6)
              )
            end
          end
        end
      end
    end

    # A locked period refuses routine review writes. The authorized correction
    # route is the same request with locked_period_override acknowledged by a
    # reviewer who may override locks (PeriodLocks.can_override?); it returns
    # the lock and why they may, so the write records both.
    def enforce_period_lock!(company:, actor:, dates:, acknowledged:)
      lock = Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: dates.first, to: dates.last)
      return nil unless lock

      basis = Timekeeping::LockAuthority.basis(audience: @audience, user: actor, company: company, lock: "FOR SHARE")
      if acknowledged && !basis
        raise ForbiddenError.new("period_lock_override_unauthorized", Timekeeping::PeriodLocks::UNAUTHORIZED_MESSAGE)
      end
      return [ lock, basis ] if acknowledged

      raise ConflictError.new(
        Timekeeping::PeriodLocks::LOCKED_CODE,
        Timekeeping::PeriodLocks::LOCKED_MESSAGE,
        details: {
          "locked_period" => Timekeeping::PeriodLocks.serialize_brief(lock),
          "authorized_correction_available" => basis.present?
        }
      )
    end

    def correction_dates(correction)
      correction && { clock_in_work_date: correction.corrected_clock_in_work_date, clock_out_work_date: correction.corrected_clock_out_work_date }
    end

    def correction_audit_times(times)
      times.slice(:clocked_in_at, :clocked_out_at, :worked_seconds, :paid_break_seconds, :unpaid_break_seconds)
        .to_h { |field, value| [ field.to_s, value.respond_to?(:utc) ? value.utc.iso8601 : value ] }
    end

    def override_metadata(lock, actor)
      Timekeeping::PeriodLocks.serialize_brief(lock).merge("acknowledged_by_user_id" => actor.id, "acknowledged" => true)
    end

    def record_override_audit!(company:, actor:, lock:, basis:, shift:, record:, reason:)
      return unless lock

      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id,
        action: "timekeeping_period_lock#authorized_override", record_type: record.class.name, record_id: record.id,
        metadata: { shift_id: shift.id, period_lock_id: lock.id, starts_on: lock.starts_on.iso8601, ends_on: lock.ends_on.iso8601,
                    reason: reason, override_of: record.is_a?(TimekeepingShiftCorrection) ? "correction" : "decision",
                    authority: basis.metadata }
      )
    end

    def parse_bulk_items!(raw)
      raw = raw.to_a if raw.is_a?(ActionController::Parameters)
      unless raw.is_a?(Array) && raw.any? && raw.length <= BULK_LIMIT
        raise ValidationError.new("invalid_bulk_items", "Select between 1 and #{BULK_LIMIT} shifts.")
      end

      rows = raw.map do |entry|
        entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
        raise ValidationError.new("invalid_bulk_items", "Each selected shift needs its id and the revision you reviewed.") unless entry.is_a?(Hash)

        entry = entry.stringify_keys
        {
          shift_id: parse_required_positive_id(entry["shift_id"], code: "invalid_shift_id", message: "Supply a valid shift ID."),
          expected_correction_revision: entry["expected_correction_revision"],
          expected_decision_number: entry["expected_decision_number"],
          expected_revision_token: entry["expected_revision_token"]
        }
      end
      if rows.map { |row| row[:shift_id] }.uniq.size != rows.size
        raise ValidationError.new("invalid_bulk_items", "Each shift can be selected once.")
      end

      rows
    end

    # Each row's own action key, so a retried bulk replays row by row.
    def bulk_row_key(key, shift_id)
      "bulk-#{Digest::SHA256.hexdigest("#{key}/#{shift_id}")[0, 48]}"
    end

    def batch_undo_row_key(key, batch_id, shift_id)
      "undo-#{Digest::SHA256.hexdigest("#{key}/#{batch_id}/#{shift_id}")[0, 48]}"
    end

    def find_or_initialize_review_batch!(company:, actor:, action_key:, review_status:, reason:, fingerprint:, requested_count:)
      TimekeepingReviewBatch.transaction(requires_new: true) do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_org.id &&
              locked_org.active? && locked_company.active? && locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_org

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              raise ReviewBatchesOff unless review_batches_available?(locked_company)
              hold_review_batches!(locked_company)
              existing = TimekeepingReviewBatch.where(company_id: locked_company.id, action_key: action_key)
                .includes(:actor_user, :undone_by_user)
                .lock("FOR UPDATE")
                .first
              if existing
                if existing.actor_user_id != actor.id || existing.request_fingerprint != fingerprint
                  raise ConflictError.new(
                    "action_key_conflict",
                    "This action key was already used for a different bulk review."
                  )
                end

                if existing.finalized_at.present?
                  next [ existing, replay_bulk_result(existing, action_key, company: locked_company, actor: actor) ]
                end

                next [ existing, nil ]
              end

              batch = TimekeepingReviewBatch.create!(
                company: locked_company,
                module_switch: activation,
                actor_user: actor,
                actor_role: actor.role,
                review_status: review_status,
                reason: reason,
                action_key: action_key,
                request_fingerprint: fingerprint,
                status: "active",
                requested_count: requested_count,
                saved_count: 0,
                refused_count: 0,
                review_group_ids: [],
                results_snapshot: []
              )
              [ batch, nil ]
            end
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique
      collision = TimekeepingReviewBatch.transaction do
        ActiveRecord::Base.uncached do
          existing = TimekeepingReviewBatch.where(company_id: company.id, action_key: action_key)
            .includes(:actor_user, :undone_by_user)
            .lock("FOR UPDATE")
            .first
          if existing && existing.actor_user_id == actor.id && existing.request_fingerprint == fingerprint
            if existing.finalized_at.present?
              [ existing, replay_bulk_result(existing, action_key, company: company, actor: actor) ]
            else
              [ existing, nil ]
            end
          end
        end
      end
      return collision if collision

      raise ConflictError.new("action_key_conflict", "This action key was already used for a different bulk review.")
    end

    # A replay returns the stored shift results, so it needs the same current
    # review-group coverage as listing and undoing a batch: a reviewer who lost
    # a group since the original request no longer sees that group's shifts.
    # The assignments are read uncached on every replay path, so a revocation made
    # on another connection is seen even by a request whose query cache already holds them.
    def replay_bulk_result(batch, action_key, company:, actor:)
      current_group_ids = ActiveRecord::Base.uncached do
        self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      end
      unless client_manager_company_scope? || batch.review_group_ids.empty? || (batch.review_group_ids - current_group_ids).empty?
        raise ForbiddenError.new(
          "review_group_unauthorized",
          "You are not assigned to the review groups covered by this batch."
        )
      end

      build_replayed_bulk_result(batch, action_key, redact_outside: client_manager_company_scope? ? nil : current_group_ids)
    end

    # The p2.09 bulk review used outside demo companies: each shift decided on its own, no batch record.
    def legacy_bulk_decide!(company:, actor:, key:, status:, reason:, rows:)
      results = rows.map do |row|
        result = decide_shift!(
          company: company, actor: actor, shift_id: row[:shift_id], action_key: bulk_row_key(key, row[:shift_id]),
          review_status: status, reason: reason,
          expected_correction_revision: row[:expected_correction_revision], expected_decision_number: row[:expected_decision_number],
          expected_revision_token: row[:expected_revision_token], bulk_action_key: key
        )
        decision = result.payload["decision"]
        {
          "shift_id" => row[:shift_id].to_s,
          "outcome" => result.replayed ? "replayed" : "saved",
          "decision_id" => decision&.dig("id"),
          "decision_number" => decision&.dig("decision_number"),
          "review_status" => decision&.dig("review_status"),
          "revision_token" => result.payload.dig("shift", "source_revision", "revision_token")
        }
      rescue Error => error
        { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => error.code, "message" => error.message,
          "details" => error.details }
      rescue ModuleSwitch::Off
        { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "module_switched_off",
          "message" => "Phone clock is switched off for this company.", "details" => {} }
      end

      Result.new(
        status_code: 200,
        payload: {
          "action" => "bulk_decide",
          "action_key" => key,
          "review_status" => status,
          "summary" => {
            "requested" => rows.size,
            "saved" => results.count { |row| row["outcome"] == "saved" },
            "replayed" => results.count { |row| row["outcome"] == "replayed" },
            "refused" => results.count { |row| row["outcome"] == "refused" }
          },
          "results" => results
        },
        replayed: false
      )
    end

    # Raised inside the atomic batch transaction so it rolls back; carries every row's outcome.
    class AtomicBatchRefused < StandardError
      attr_reader :results

      def initialize(results)
        @results = results
        super("bulk review refused")
      end
    end

    # All-or-nothing bulk review (AP-5) where review batches are available.
    # One transaction takes the locks in canonical order (Organization ->
    # Company -> phone clock -> clock rules -> employees -> actor -> reviewer
    # rows -> clock subjects -> shifts, each set sorted by id), then decides
    # every row. If any row is refused (stale revision, outside the reviewer's
    # groups, self-review, locked or fenced period, not pending, ...) the whole
    # transaction rolls back: no batch and no decision is saved, and the
    # response lists the refused rows. A batch an earlier request left
    # unfinished resumes on the per-row path (process_review_batch).
    def process_atomic_review_batch(company:, actor:, key:, status:, reason:, rows:, fingerprint:)
      outcome = TimekeepingReviewBatch.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_org.id &&
              locked_org.active? && locked_company.active? && locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_org

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              raise ReviewBatchesOff unless review_batches_available?(locked_company)
              hold_review_batches!(locked_company)

              existing = TimekeepingReviewBatch.where(company_id: locked_company.id, action_key: key)
                .includes(:actor_user, :undone_by_user)
                .lock("FOR UPDATE")
                .first
              if existing
                if existing.actor_user_id != actor.id || existing.request_fingerprint != fingerprint
                  raise ConflictError.new("action_key_conflict", "This action key was already used for a different bulk review.")
                end
                next [ :replayed, replay_bulk_result(existing, key, company: locked_company, actor: actor) ] if existing.finalized_at.present?

                next [ :resume, nil ]
              end

              locked_actor = prelock_atomic_batch_rows!(locked_company, actor, rows.map { |row| row[:shift_id] })

              batch = TimekeepingReviewBatch.create!(
                company: locked_company,
                module_switch: activation,
                actor_user: locked_actor,
                actor_role: locked_actor.role,
                review_status: status,
                reason: reason,
                action_key: key,
                request_fingerprint: fingerprint,
                status: "active",
                requested_count: rows.size,
                saved_count: 0,
                refused_count: 0,
                review_group_ids: [],
                results_snapshot: []
              )

              results = rows.map { |row| decide_atomic_batch_row(company: locked_company, actor: locked_actor, key: key, status: status, reason: reason, row: row, batch: batch) }
              raise AtomicBatchRefused, results if results.any? { |row| row["outcome"] == "refused" }

              group_ids = TimekeepingShiftReviewDecision
                .where(company_id: locked_company.id, review_batch_id: batch.id, decision_source: "bulk_batch")
                .distinct
                .pluck(:review_group_id)
                .sort
              batch.update!(
                saved_count: results.size,
                refused_count: 0,
                review_group_ids: group_ids,
                results_snapshot: results,
                finalized_at: Time.current.floor(6)
              )
              record_batch_created_audit!(company: locked_company, actor: locked_actor, batch: batch, action_key: key,
                review_status: status, reason: reason, requested_count: rows.size, saved_rows: results, refused_count: 0,
                group_ids: group_ids)
              [ :saved, batch.reload, results ]
            end
          end
        end
      end

      kind, value, results = outcome
      return value if kind == :replayed
      if kind == :resume
        return process_review_batch(company: company, actor: actor, key: key, status: status, reason: reason, rows: rows, fingerprint: fingerprint)
      end

      batch_result_payload(company: company, actor: actor, key: key, status: status, rows: rows, results: results, batch: value)
    rescue AtomicBatchRefused => refusal
      refused = refusal.results.select { |row| row["outcome"] == "refused" }
      verb = status == "approved" ? "approved" : "sent back"
      raise ConflictError.new(
        "bulk_review_refused",
        "Nothing was saved. #{refused.size} of #{rows.size} selected #{rows.size == 1 ? 'shift' : 'shifts'} can't be #{verb} as loaded. " \
        "Refresh the list and check #{refused.size == 1 ? 'it' : 'them'} before trying again.",
        details: {
          "requested" => rows.size,
          "saved" => 0,
          "refused" => refused.map { |row| row.slice("shift_id", "code", "message") }
        }
      )
    rescue ActiveRecord::RecordNotUnique
      # Another request created this key's batch first (the bulk action lock normally prevents it).
      existing = ActiveRecord::Base.uncached do
        TimekeepingReviewBatch.where(company_id: company.id, action_key: key).includes(:actor_user, :undone_by_user).first
      end
      if existing&.finalized_at.present? && existing.actor_user_id == actor.id && existing.request_fingerprint == fingerprint
        return replay_bulk_result(existing, key, company: company, actor: actor)
      end

      raise ConflictError.new("action_key_conflict", "This action key was already used for a different bulk review.")
    end

    # Takes every row's worker, subject and shift lock up front, each sorted by
    # id, after the actor and reviewer rows, as with_locked_review_context
    # takes them for one shift. The per-row decisions then only re-enter locks
    # this transaction already holds, so two batches (or a batch and a single
    # decision) can't wait on each other in opposite orders. Returns the locked
    # actor, so the batch and its audit entry record the role held right now.
    def prelock_atomic_batch_rows!(locked_company, actor, shift_ids)
      probes = TimekeepingShift.not_undone.where(company_id: locked_company.id, id: shift_ids)
        .joins(:clock_subject)
        .pluck(:id, :clock_subject_id, "timekeeping_clock_subjects.employee_id")
      employee_ids = probes.filter_map { |probe| probe[2] }.uniq.sort
      Employee.where(company_id: locked_company.id, id: employee_ids).order(:id).lock("FOR SHARE").load if employee_ids.any?

      fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
      raise ForbiddenError unless fresh_actor

      locked_company.company_assignments.where(user_id: actor.id).lock("FOR SHARE").load
      self.class.assigned_review_group_ids_for(audience: @audience, company: locked_company, actor: fresh_actor, lock: "FOR SHARE")

      subject_ids = probes.map { |probe| probe[1] }.uniq.sort
      TimekeepingClockSubject.where(company_id: locked_company.id, id: subject_ids).order(:id).lock("FOR UPDATE").load if subject_ids.any?
      TimekeepingShift.where(company_id: locked_company.id, id: probes.map(&:first).sort).order(:id).lock("FOR UPDATE").load if probes.any?
      fresh_actor
    end

    # One row of an atomic batch, in its own savepoint, so a refused row
    # leaves the transaction usable for checking the remaining rows.
    def decide_atomic_batch_row(company:, actor:, key:, status:, reason:, row:, batch:)
      result = TimekeepingShiftReviewDecision.transaction(requires_new: true) do
        decide_shift!(
          company: company, actor: actor, shift_id: row[:shift_id], action_key: bulk_row_key(key, row[:shift_id]),
          review_status: status, reason: reason,
          expected_correction_revision: row[:expected_correction_revision], expected_decision_number: row[:expected_decision_number],
          expected_revision_token: row[:expected_revision_token], bulk_action_key: key,
          review_batch_id: batch.id, decision_source: "bulk_batch", require_pending: (status == "approved")
        )
      end
      decision = result.payload["decision"]
      if result.replayed && decision&.dig("review_batch_id") != batch.id.to_s
        return {
          "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "decision_not_in_batch",
          "message" => "This shift already has a decision from an earlier action, so it is not part of this batch."
        }
      end

      {
        "shift_id" => row[:shift_id].to_s,
        "outcome" => "saved",
        "decision_id" => decision&.dig("id"),
        "decision_number" => decision&.dig("decision_number"),
        "review_status" => decision&.dig("review_status"),
        "revision_token" => result.payload.dig("shift", "source_revision", "revision_token")
      }
    rescue Error => error
      { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => error.code, "message" => error.message }
    rescue ModuleSwitch::Off
      { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "module_switched_off",
        "message" => "Phone clock is switched off for this company." }
    end

    def batch_result_payload(company:, actor:, key:, status:, rows:, results:, batch:)
      results, covered = redact_rows_outside_current_groups(company, actor, results, batch)
      Result.new(
        status_code: 200,
        payload: {
          "action" => "bulk_decide",
          "action_key" => key,
          "review_status" => status,
          # Left out (as on the legacy path) when the reviewer no longer covers every group in it.
          **(covered ? { "batch" => serialize_batch(batch) } : {}),
          "summary" => {
            "requested" => rows.size,
            "saved" => results.count { |row| row["outcome"] == "saved" },
            "replayed" => results.count { |row| row["outcome"] == "replayed" },
            "refused" => results.count { |row| row["outcome"] == "refused" }
          },
          "results" => results.map { |row| row.except("review_group_id") }
        },
        replayed: false
      )
    end

    def record_batch_created_audit!(company:, actor:, batch:, action_key:, review_status:, reason:, requested_count:, saved_rows:,
      refused_count:, group_ids:)
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_review_batch#create",
        record_type: "TimekeepingReviewBatch",
        record_id: batch.id,
        metadata: {
          batch_id: batch.id,
          action_key: action_key,
          review_status: review_status,
          actor_role: actor.role,
          reason: reason,
          requested_count: requested_count,
          saved_count: saved_rows.size,
          refused_count: refused_count,
          review_group_ids: group_ids,
          shift_ids: saved_rows.map { |row| row["shift_id"].to_i }
        }
      )
    end

    def single_batch_action_key(key, shift_id)
      "single-#{Digest::SHA256.hexdigest("#{key}/#{shift_id}")[0, 48]}"
    end

    # The 1-shift batch a single decision was saved in, if it was.
    def single_shift_batch_for(decision)
      return nil unless decision.review_batch_id && decision.metadata.is_a?(Hash) && decision.metadata["single_shift_batch"] == true

      TimekeepingReviewBatch.where(company_id: decision.company_id).includes(:actor_user, :undone_by_user).find_by(id: decision.review_batch_id)
    end

    def finalize_single_shift_batch!(batch, decision:, actor:, company:, now:)
      row = {
        "shift_id" => decision.shift_id.to_s,
        "outcome" => "saved",
        "decision_id" => decision.id.to_s,
        "decision_number" => decision.decision_number,
        "review_status" => decision.review_status
      }
      batch.update!(saved_count: 1, refused_count: 0, review_group_ids: [ decision.review_group_id ],
        results_snapshot: [ row ], finalized_at: now)
      record_batch_created_audit!(company: company, actor: actor, batch: batch, action_key: batch.action_key,
        review_status: batch.review_status, reason: batch.reason, requested_count: 1, saved_rows: [ row ], refused_count: 0,
        group_ids: [ decision.review_group_id ])
    end

    def undo_expires_at(batch)
      (batch.finalized_at || batch.created_at) + UNDO_WINDOW
    end

    def undo_window_open?(batch, now)
      return false unless batch.finalized_at || batch.created_at

      now < undo_expires_at(batch)
    end

    def process_review_batch(company:, actor:, key:, status:, reason:, rows:, fingerprint:)
      normalized_reason = reason
      batch_fingerprint = fingerprint
      batch, replayed_result = find_or_initialize_review_batch!(
        company: company,
        actor: actor,
        action_key: key,
        review_status: status,
        reason: normalized_reason,
        fingerprint: batch_fingerprint,
        requested_count: rows.size
      )
      return replayed_result if replayed_result

      # Once one row finds Phone clock, clock rules or review batches closed, every later row is
      # refused the same way, even if the switch reopens mid-loop: one batch never saves rows
      # on both sides of a switch-off.
      switched_off_message = nil
      results = rows.map do |row|
        if switched_off_message
          next { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "module_switched_off",
                 "message" => switched_off_message, "details" => {}, "review_group_id" => refused_row_group_id(company, row[:shift_id]) }
        end

        result = decide_shift!(
          company: company, actor: actor, shift_id: row[:shift_id], action_key: bulk_row_key(key, row[:shift_id]),
          review_status: status, reason: normalized_reason,
          expected_correction_revision: row[:expected_correction_revision], expected_decision_number: row[:expected_decision_number],
          expected_revision_token: row[:expected_revision_token], bulk_action_key: key,
          review_batch_id: batch.id, decision_source: "bulk_batch", require_pending: (status == "approved")
        )
        decision = result.payload["decision"]
        # A decision from an earlier, unlinked action is not part of this batch and never counts toward it.
        if result.replayed && decision&.dig("review_batch_id") != batch.id.to_s
          next {
            "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "decision_not_in_batch",
            "message" => "This shift already has a decision from an earlier action, so it is not part of this batch.",
            "details" => {}, "review_group_id" => decision&.dig("review_group_id")
          }
        end
        {
          "shift_id" => row[:shift_id].to_s,
          "outcome" => result.replayed ? "replayed" : "saved",
          "decision_id" => decision&.dig("id"),
          "decision_number" => decision&.dig("decision_number"),
          "review_status" => decision&.dig("review_status"),
          "revision_token" => result.payload.dig("shift", "source_revision", "revision_token")
        }
      rescue Error => error
        { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => error.code, "message" => error.message,
          "details" => error.details, "review_group_id" => refused_row_group_id(company, row[:shift_id]) }
      rescue ModuleSwitch::Off => error
        switched_off_message = if error.is_a?(ReviewBatchesOff)
          "Review batches were switched off for this company, so this shift was not saved."
        else
          "Phone clock is switched off for this company."
        end
        { "shift_id" => row[:shift_id].to_s, "outcome" => "refused", "code" => "module_switched_off",
          "message" => switched_off_message, "details" => {}, "review_group_id" => refused_row_group_id(company, row[:shift_id]) }
      end

      finalized_batch, already_finalized, results = finalize_review_batch!(
        company: company,
        actor: actor,
        batch_id: batch.id,
        action_key: key,
        review_status: status,
        reason: normalized_reason,
        requested_count: rows.size,
        results: results
      )
      # Another request finalized this batch first: the stored results get the same
      # check against the groups the reviewer covers now, not when this request began.
      return replay_bulk_result(finalized_batch, key, company: company, actor: actor) if already_finalized

      batch_result_payload(company: company, actor: actor, key: key, status: status, rows: rows, results: results, batch: finalized_batch)
    end

    # Serializes the row work and finalization of one batch key. The lock is held on its own
    # connection inside one open transaction (DedicatedAdvisoryLock), so it is safe behind a
    # transaction-mode pooler and its polling never reads the query cache. It is taken before any
    # Company, Employee or Shift lock and nothing else waits on it, so it cannot deadlock with them;
    # a retry that waits here re-reads the finalized batch instead of starting its own rows.
    def with_bulk_action_lock(company, key, &)
      DedicatedAdvisoryLock.with_lock(self.class.bulk_action_lock_key(company.id, key), wait_seconds: BULK_LOCK_WAIT_SECONDS, &)
    rescue DedicatedAdvisoryLock::Unavailable
      raise ConflictError.new("bulk_review_in_progress", "This bulk review is still being saved. Try again in a moment.")
    end

    # The same decimal revision read as 0 and "0" (or " 0 ") must hash alike, so a retry replays.
    def canonical_bulk_revision(raw)
      return raw unless raw.is_a?(String)

      stripped = raw.strip
      stripped.match?(/\A\d+\z/) ? stripped.to_i : stripped
    end

    def review_batch_recorded?(company, key)
      ActiveRecord::Base.uncached { TimekeepingReviewBatch.where(company_id: company.id, action_key: key).exists? }
    end

    # Bulk decisions recorded before batches existed carry the action key in their metadata only.
    def legacy_bulk_action_recorded?(company, key)
      TimekeepingShiftReviewDecision.where(company_id: company.id, review_batch_id: nil)
        .where("metadata ->> 'bulk_action_key' = ?", key).exists?
    end

    def refused_row_group_id(company, shift_id)
      shift = TimekeepingShift.find_by(company_id: company.id, id: shift_id)
      shift && self.class.resolve_shift_review_group_id(shift: shift)
    rescue StandardError
      nil
    end

    # Demo companies, and real companies opted into timekeeping.clock_rules
    # (Timekeeping::ClockRules.opted_in?); the locked batch paths also hold
    # that switch (Timekeeping::ClockRules.hold_opt_in!).
    # Holds timekeeping.clock_rules open (FOR SHARE) for the rest of the transaction. Called with
    # Phone clock already held open, so a closed switch here means review batches are off.
    def hold_review_batches!(locked_company)
      Timekeeping::ClockRules.hold_opt_in!(locked_company)
    rescue ReviewBatchesOff
      raise
    rescue ModuleSwitch::Off
      raise ReviewBatchesOff
    end

    def review_batches_available?(company)
      Timekeeping::ClockRules.opted_in?(company)
    end

    # A refused row can carry revision details of a shift in a group the reviewer has since lost;
    # on replay it keeps its code only (redact_outside: the groups the reviewer covers now).
    def build_replayed_bulk_result(batch, action_key, redact_outside: nil)
      replayed_results = Array(batch.results_snapshot).map do |row|
        row = row.merge("outcome" => "replayed") if row["outcome"] == "saved"
        if redact_outside && row["outcome"] == "refused" && !redact_outside.include?(row["review_group_id"])
          row = row.merge("message" => "You are not assigned to the review group for this shift.", "details" => {})
        end
        row.except("review_group_id")
      end

      Result.new(
        status_code: 200,
        payload: {
          "action" => "bulk_decide",
          "action_key" => action_key,
          "review_status" => batch.review_status,
          "batch" => serialize_batch(batch),
          "summary" => {
            "requested" => batch.requested_count,
            "saved" => 0,
            "replayed" => batch.saved_count,
            "refused" => batch.refused_count
          },
          "results" => replayed_results
        },
        replayed: true
      )
    end

    # Finalizes under the canonical lock order (Organization -> Company ->
    # phone clock -> clock rules -> batch), holding whichever switches are
    # still open, so a switch-off waits for it. It always finalizes: a row
    # that ran after a switch-off was refused (module_switched_off) and saved
    # nothing, and decisions saved before it stay in a batch that can be
    # undone once the switch is back on.
    #
    # Decisions already committed in this batch (by an earlier, interrupted
    # request) always count: a row this request couldn't run, refused after a
    # switch-off, is recorded as replayed when the batch holds its decision.
    # Returns [batch, already_finalized, results].
    def finalize_review_batch!(company:, actor:, batch_id:, action_key:, review_status:, reason:, requested_count:, results:)
      TimekeepingReviewBatch.transaction do
        ActiveRecord::Base.uncached do
          OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR SHARE").find(company.id)
          ModuleSwitch.with_open_or_skip(locked_company, SWITCH_KEY) { Timekeeping::ClockRules.hold_opt_in?(locked_company) }
          batch = TimekeepingReviewBatch.where(company_id: company.id)
            .includes(:actor_user, :undone_by_user)
            .lock("FOR UPDATE")
            .find(batch_id)
          next [ batch, true, results ] if batch.finalized_at.present?

          results = reconcile_committed_batch_rows(company, batch, results)

          saved_rows = results.select { |row| %w[saved replayed].include?(row["outcome"]) }
          refused_rows = results.select { |row| row["outcome"] == "refused" }
          snapshot_rows = results.map { |row| (row["outcome"] == "replayed" ? row.merge("outcome" => "saved") : row).except("reconciled") }
          group_ids = TimekeepingShiftReviewDecision
            .where(company_id: company.id, review_batch_id: batch.id, decision_source: "bulk_batch")
            .distinct
            .pluck(:review_group_id)
            .sort

          batch.update!(
            saved_count: saved_rows.size,
            refused_count: refused_rows.size,
            review_group_ids: group_ids,
            results_snapshot: snapshot_rows,
            finalized_at: Time.current.floor(6)
          )

          record_batch_created_audit!(company: company, actor: actor, batch: batch, action_key: action_key,
            review_status: review_status, reason: reason, requested_count: requested_count, saved_rows: saved_rows,
            refused_count: refused_rows.size, group_ids: group_ids)
          [ batch.reload, false, results ]
        end
      end
    end

    # The batch keeps every committed decision (counts and snapshot), but this
    # response shows a saved or replayed row's decision only to a reviewer who
    # still covers its review group, read fresh now, as a replay does
    # (replay_bulk_result): a group lost during the request, or before a
    # resumed one, reads as refused with no decision details. Returns [rows,
    # covered], covered false when any row was withheld or the reviewer no
    # longer covers every group in the batch (the response then leaves the
    # batch out). Client managers review the whole company.
    def redact_rows_outside_current_groups(company, actor, results, batch)
      return [ results.map { |row| row.except("reconciled") }, true ] if client_manager_company_scope?

      current_group_ids = ActiveRecord::Base.uncached do
        self.class.assigned_review_group_ids_for(audience: @audience, company: company, actor: actor)
      end
      covered = (batch.review_group_ids - current_group_ids).empty?
      decided = results.select { |row| %w[saved replayed].include?(row["outcome"]) }
      group_by_decision = ActiveRecord::Base.uncached do
        TimekeepingShiftReviewDecision.where(company_id: company.id, id: decided.filter_map { |row| row["decision_id"] })
          .pluck(:id, :review_group_id).to_h.transform_keys(&:to_s)
      end
      rows = results.map do |row|
        next row.except("reconciled") unless %w[saved replayed].include?(row["outcome"])

        group_id = group_by_decision[row["decision_id"].to_s]
        next row.except("reconciled") if group_id && current_group_ids.include?(group_id)

        covered = false
        {
          "shift_id" => row["shift_id"], "outcome" => "refused", "code" => "review_group_unauthorized",
          "message" => "You are not assigned to the review group for this shift.", "details" => {},
          "review_group_id" => group_id
        }
      end
      [ rows, covered ]
    end

    # A refused row whose shift already has a decision in this batch, committed
    # by an earlier request, becomes a replayed row with that decision
    # (marked "reconciled"; never stored).
    def reconcile_committed_batch_rows(company, batch, results)
      linked = TimekeepingShiftReviewDecision
        .where(company_id: company.id, review_batch_id: batch.id, decision_source: "bulk_batch")
        .order(:decision_number, :id)
        .to_a
        .index_by(&:shift_id)
      results.map do |row|
        decision = linked[row["shift_id"].to_i]
        next row unless row["outcome"] == "refused" && decision

        {
          "shift_id" => row["shift_id"],
          "outcome" => "replayed",
          "decision_id" => decision.id.to_s,
          "decision_number" => decision.decision_number,
          "review_status" => decision.review_status,
          "revision_token" => nil,
          "review_group_id" => decision.review_group_id,
          "reconciled" => true
        }
      end
    end

    def undo_single_batch_decision!(
      company:, activation:, actor:, batch:, batch_decision:, subject:,
      assigned_group_ids:, self_employee_ids:, undo_action_key:, reason:, now:
    )
      shift_id_str = batch_decision.shift_id.to_s
      if batch_decision.employee_id.present? && self_employee_ids.include?(batch_decision.employee_id)
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "self_review_forbidden",
          "message" => "A worker cannot undo a review decision on their own shift."
        }
      end

      unless subject
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "shift_not_found",
          "message" => "Shift was not found."
        }
      end

      shift = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id)
        .lock("FOR UPDATE")
        .find_by(id: batch_decision.shift_id)
      unless shift
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "shift_not_found",
          "message" => "Shift was not found."
        }
      end

      group_id = self.class.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      unless group_id ? assigned_group_ids.include?(group_id) : client_manager_company_scope?
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "review_group_unauthorized",
          "message" => "You are not assigned to the review group for this shift."
        }
      end

      # A shift with no review group keeps the archived audit group its decision was recorded under.
      review_group = TimekeepingReviewGroup.where(company_id: company.id).lock("FOR SHARE").find(group_id || batch_decision.review_group_id)
      latest_decision = shift.review_decisions.where(company_id: company.id).includes(:actor_user).latest_first.first
      latest_correction = shift.corrections.where(company_id: company.id).includes(:actor_user).latest_first.first

      if latest_decision.nil? || latest_decision.id != batch_decision.id
        actor_name = latest_decision ? decision_actor_name(latest_decision) : "another reviewer"
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "newer_decision_exists",
          "message" => "Preserved newer decision (##{latest_decision&.decision_number}: #{latest_decision&.review_status}) by #{actor_name}.",
          "newer_decision" => latest_decision ? {
            "id" => latest_decision.id.to_s,
            "decision_number" => latest_decision.decision_number,
            "review_status" => latest_decision.review_status,
            "decision_source" => latest_decision.decision_source,
            "actor_name" => actor_name,
            "decided_at" => self.class.format_precise_iso8601(latest_decision.decided_at, PayrollBusinessClock::TIME_ZONE)
          } : nil
        }.compact
      end

      if latest_correction&.id != batch_decision.shift_correction_id ||
          (latest_correction&.revision_number || 0) != batch_decision.target_source_revision
        corr_actor = latest_correction ? actor_label(latest_correction.actor_user) : "another reviewer"
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "newer_correction_exists",
          "message" => "Preserved newer shift correction (r#{latest_correction&.revision_number}) by #{corr_actor}.",
          "newer_correction" => latest_correction ? {
            "id" => latest_correction.id.to_s,
            "revision_number" => latest_correction.revision_number,
            "actor_name" => corr_actor,
            "recorded_at" => self.class.format_precise_iso8601(latest_correction.recorded_at, latest_correction.timezone)
          } : nil
        }.compact
      end

      dates = Timekeeping::PeriodLocks.shift_dates(shift, correction_dates(latest_correction))
      if Timekeeping::PeriodLocks.covering_lock(company_id: company.id, from: dates.first, to: dates.last).present?
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => Timekeeping::PeriodLocks::LOCKED_CODE,
          "message" => Timekeeping::PeriodLocks::LOCKED_MESSAGE
        }
      end

      snapshot = material_snapshot_for_shift(company: company, shift: shift, now: now)
      unless decision_covers_current_material?(
        decision: batch_decision,
        latest_correction: latest_correction,
        current_material_fingerprint: snapshot[:material_evidence_fingerprint],
        legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
        previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
      )
        return {
          "shift_id" => shift_id_str,
          "outcome" => "preserved",
          "code" => "newer_evidence_exists",
          "message" => "Newer shift evidence superseded this batch decision and was preserved."
        }
      end

      policy_facts = snapshot[:policy_facts]
      effective_calendar = snapshot[:effective_calendar]
      row_key = batch_undo_row_key(undo_action_key, batch.id, shift.id)
      row_fingerprint = build_fingerprint(
        action: "undo_batch_decision",
        company_id: company.id,
        clock_subject_id: subject.id,
        shift_id: shift.id,
        actor_user_id: actor.id,
        params: {
          review_batch_id: batch.id,
          undone_decision_id: batch_decision.id,
          reason: reason
        }
      )

      undo_decision = TimekeepingShiftReviewDecision.create!(
        company: company,
        clock_subject: subject,
        employee_id: subject.employee_id,
        shift: shift,
        module_switch: activation,
        review_group: review_group,
        actor_user: actor,
        decision_source: "batch_undo",
        review_batch: batch,
        decision_number: latest_decision.decision_number + 1,
        supersedes_decision: latest_decision,
        shift_correction: latest_correction,
        target_source_revision: snapshot[:correction_revision],
        review_status: "pending",
        overtime_authorization_status: policy_facts[:overtime_flagged] ? "pending" : "not_applicable",
        compensable_worked_seconds: effective_calendar[:worked_seconds],
        reason: reason,
        action_key: row_key,
        request_fingerprint: row_fingerprint,
        decided_at: now,
        metadata: {
          "actor_role" => actor.role,
          "decision_source" => "batch_undo",
          "review_batch_id" => batch.id.to_s,
          "undone_batch_id" => batch.id.to_s,
          "undone_decision_id" => batch_decision.id.to_s,
          "prior_review_status" => batch_decision.review_status,
          "prior_overtime_authorization_status" => batch_decision.overtime_authorization_status,
          "overtime_flagged" => policy_facts[:overtime_flagged],
          "weekly_worked_seconds" => policy_facts[:weekly_worked_seconds],
          "weekly_overtime_seconds" => policy_facts[:weekly_overtime_seconds],
          "work_profile_pay_basis" => policy_facts.dig(:work_profile, "pay_basis"),
          "work_profile_overtime_status" => policy_facts.dig(:work_profile, "overtime_status"),
          "workweek_starts_on_weekday" => policy_facts.dig(:workweek, "starts_on_weekday"),
          "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint]
        }
      )

      AuditLog.create!(
        company_id: company.id,
        user_id: actor.id,
        action: "timekeeping_shift_review#batch_undo_decision",
        record_type: "TimekeepingShiftReviewDecision",
        record_id: undo_decision.id,
        metadata: {
          "shift_id" => shift.id,
          "review_group_id" => review_group.id,
          "review_batch_id" => batch.id,
          "undone_decision_id" => batch_decision.id,
          "decision_number" => undo_decision.decision_number,
          "review_status" => undo_decision.review_status,
          "decision_source" => undo_decision.decision_source,
          "reason" => reason
        }
      )

      {
        "shift_id" => shift_id_str,
        "outcome" => "reverted",
        "decision_id" => undo_decision.id.to_s,
        "decision_number" => undo_decision.decision_number,
        "review_status" => undo_decision.review_status
      }
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      {
        "shift_id" => shift_id_str,
        "outcome" => "preserved",
        "code" => "ambiguous_cross_date_unpaid_break",
        "message" => Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
      }
    end

    # A stale-revision refusal in plain words: what changed on the shift and, for an
    # edit or a decision, who made it and when. Uses the rows the stale check already
    # loaded, so it adds no query.
    def stale_review_conflict(expected_correction_revision:, expected_decision_number:, expected_revision_token:,
                              current_correction_revision:, current_decision_number:, current_revision_token:,
                              latest_correction:, latest_decision:, timezone:)
      change, actor, changed_at =
        if expected_correction_revision != current_correction_revision && latest_correction
          [ "times_edited", conflict_actor_name(latest_correction.actor_user_id), latest_correction.created_at ]
        elsif expected_decision_number != current_decision_number && latest_decision
          actor = latest_decision.auto_approval? ? "Auto-approval" : conflict_actor_name(latest_decision.actor_user_id)
          [ latest_decision.batch_undo? ? "approval_undone" : "review_decision", actor, latest_decision.decided_at ]
        else
          [ "clock_details", nil, nil ]
        end
      zone = timezone.presence || "Pacific/Guam"
      at = changed_at ? " at #{changed_at.in_time_zone(zone).strftime('%-l:%M %p')}" : ""
      what =
        case change
        when "times_edited" then "#{actor || 'Another reviewer'} edited its times#{at}"
        when "approval_undone" then "#{actor || 'Another reviewer'} undid its approval#{at}, so it is back in Waiting"
        when "review_decision" then "#{actor || 'Another reviewer'} already reviewed it#{at}"
        else "new clock, break or alert details came in"
        end

      ConflictError.new(
        "stale_review_revision",
        "This shift changed after you opened it: #{what}. Refresh the list to see the latest before saving.",
        details: {
          "change" => change,
          "changed_by" => actor,
          "changed_at" => changed_at&.utc&.iso8601,
          "current_correction_revision" => current_correction_revision,
          "current_decision_number" => current_decision_number,
          "current_revision_token" => current_revision_token,
          "expected_correction_revision" => expected_correction_revision,
          "expected_decision_number" => expected_decision_number,
          "expected_revision_token" => expected_revision_token
        }
      )
    end

    # Names in stale-review conflicts, read once per user for this service
    # object, so a bulk refusal never looks up the same reviewer per row.
    def conflict_actor_name(user_id)
      return nil if user_id.blank?

      @conflict_actor_names ||= {}
      return @conflict_actor_names[user_id] if @conflict_actor_names.key?(user_id)

      @conflict_actor_names[user_id] = User.where(id: user_id).pick(:name).presence
    end

    def decision_actor_name(decision)
      return "System (auto-approval)" if decision.auto_approval?

      actor_label(decision.actor_user)
    end

    # Batch summary for both staff and supervisors; contains zero pay/wage fields.
    def serialize_batch(batch)
      {
        "id" => batch.id.to_s,
        "action_key" => batch.action_key,
        "review_status" => batch.review_status,
        "status" => batch.status,
        "reversible" => batch.reversible? && undo_window_open?(batch, Time.current),
        "undo_expires_at" => (self.class.format_precise_iso8601(undo_expires_at(batch), PayrollBusinessClock::TIME_ZONE) if batch.finalized_at),
        "reason" => batch.reason,
        "actor_user_id" => batch.actor_user_id,
        "actor_name" => actor_label(batch.actor_user),
        "actor_role" => batch.actor_role,
        "requested_count" => batch.requested_count,
        "saved_count" => batch.saved_count,
        "refused_count" => batch.refused_count,
        "review_group_ids" => batch.review_group_ids,
        "created_at" => self.class.format_precise_iso8601(batch.created_at, PayrollBusinessClock::TIME_ZONE),
        "finalized_at" => self.class.format_precise_iso8601(batch.finalized_at, PayrollBusinessClock::TIME_ZONE),
        "undone_at" => self.class.format_precise_iso8601(batch.undone_at, PayrollBusinessClock::TIME_ZONE),
        "undone_by_user_id" => batch.undone_by_user_id,
        "undone_by_name" => batch.undone_by_user ? actor_label(batch.undone_by_user) : nil,
        "undo_reason" => batch.undo_reason,
        "reverted_count" => batch.reverted_count,
        "preserved_count" => batch.preserved_count
      }
    end

    def parse_override_acknowledgement!(raw)
      return false if raw.nil? || raw == false || raw == "" || raw == "false"
      return true if raw == true || raw == "true"

      raise ValidationError.new("invalid_locked_period_override", "locked_period_override must be true or false.")
    end

    def handle_unique_constraint_error!(error)
      message = error.message.to_s
      if message.include?("action_key")
        raise ConflictError.new("action_key_conflict", "This action key was already used for another review action.")
      end

      raise ConflictError.new(
        "stale_review_revision",
        "This shift was updated concurrently by another reviewer. Refresh and retry."
      )
    end

    def build_decision_response(company:, shift:, decision:, actor:, assigned_group_ids:, now:)
      subject_shifts = load_effective_context_shifts_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || [ shift ]
      dated_meal_waivers = load_dated_meal_waivers_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || []
      historical_assignments_by_subject = preload_historical_assignments(company.id, [ shift.clock_subject_id ])
      self_employee_ids = Timekeeping::SelfApproval.blocked_employee_ids(company: company, actor: actor)
      review_groups_by_id = TimekeepingReviewGroup.catalog.where(company_id: company.id).index_by(&:id)

      serialized_shift = serialize_shift_review(
        company: company,
        shift: shift,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers,
        historical_assignments_by_subject: historical_assignments_by_subject,
        assigned_group_ids: assigned_group_ids,
        review_groups_by_id: review_groups_by_id,
        self_employee_ids: self_employee_ids,
        restricted_view: client_manager_company_scope? || actor.time_supervisor?,
        now: now,
        hours_alert: hours_alert_for(
          company: company, shift: shift, now: now,
          assigned_group_ids: assigned_group_ids, historical_assignments_by_subject: historical_assignments_by_subject
        ),
        clock_rules_view: clock_rules_view?(company)
      )

      attach_kiosk_unsaved_actions!(company.id, [ shift ], [ serialized_shift ])

      {
        "action" => "decide_shift",
        "decision" => serialize_decision(decision, review_groups_by_id: review_groups_by_id, restricted_view: client_manager_company_scope? || actor.time_supervisor?),
        "shift" => serialized_shift
      }
    end

    def build_correction_response(company:, shift:, correction:, actor:, assigned_group_ids:, now:)
      subject_shifts = load_effective_context_shifts_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || [ shift ]
      dated_meal_waivers = load_dated_meal_waivers_by_subject(
        company_id: company.id,
        shifts: [ shift ],
        now: now
      )[shift.clock_subject_id] || []
      historical_assignments_by_subject = preload_historical_assignments(company.id, [ shift.clock_subject_id ])
      self_employee_ids = Timekeeping::SelfApproval.blocked_employee_ids(company: company, actor: actor)
      review_groups_by_id = TimekeepingReviewGroup.catalog.where(company_id: company.id).index_by(&:id)

      serialized_shift = serialize_shift_review(
        company: company,
        shift: shift,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers,
        historical_assignments_by_subject: historical_assignments_by_subject,
        assigned_group_ids: assigned_group_ids,
        review_groups_by_id: review_groups_by_id,
        self_employee_ids: self_employee_ids,
        restricted_view: client_manager_company_scope? || actor.time_supervisor?,
        now: now,
        hours_alert: hours_alert_for(
          company: company, shift: shift, now: now,
          assigned_group_ids: assigned_group_ids, historical_assignments_by_subject: historical_assignments_by_subject
        ),
        clock_rules_view: clock_rules_view?(company)
      )
      attach_kiosk_unsaved_actions!(company.id, [ shift ], [ serialized_shift ])

      {
        "action" => "correct_shift",
        "correction" => serialize_correction(correction, review_groups_by_id),
        "shift" => serialized_shift
      }
    end

    # The shift's hours alert, with hours limited to the reviewer's groups.
    # Nil outside the clock rules view.
    def hours_alert_for(company:, shift:, now:, assigned_group_ids:, historical_assignments_by_subject:)
      return nil unless clock_rules_view?(company)

      Timekeeping::HoursAlerts.for_shifts(
        company: company, shifts: [ shift ], now: now,
        assigned_group_ids: hours_alert_group_ids(assigned_group_ids), historical_assignments_by_subject: historical_assignments_by_subject
      )[shift.id]
    end

    # A client manager reviews the whole company, shifts with no review group
    # included, so their hours alerts count all of the worker's time (nil: no
    # group limit). Staff reviewers see hours limited to their groups.
    def hours_alert_group_ids(assigned_group_ids)
      client_manager_company_scope? ? nil : assigned_group_ids
    end

    # Hours alerts and work category switches (p3.02) show wherever clock
    # rules are available (Timekeeping::ClockRules.available?), to staff
    # reviewers and to the company's client managers alike (AP-1).
    def clock_rules_view?(company)
      Timekeeping::ClockRules.available?(company)
    end

    # Kiosk punches of this worker that didn't save, on the shift's work dates
    # and not yet marked handled (kiosk spec 8.14). The list rides on rows
    # the reviewer can already see, so it opens no other path to a shift. A
    # lost clock-in usually made no shift, so Site kiosks › Didn't save is
    # where that one shows.
    def attach_kiosk_unsaved_actions!(company_id, shifts, rows)
      return if shifts.empty?

      dates_by_shift = shifts.to_h do |shift|
        [ shift.id, shift.clock_in_work_date..(shift.clock_out_work_date || shift.clock_in_work_date) ]
      end
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      from = dates_by_shift.values.map(&:begin).min
      to = dates_by_shift.values.map(&:end).max
      intents = TimekeepingKioskActionIntent.where(company_id: company_id, clock_subject_id: shifts.map(&:clock_subject_id).uniq)
        .problems
        .unreviewed
        .where(commit_due_at: zone.local(from.year, from.month, from.day)...zone.local(to.year, to.month, to.day).tomorrow)
        .order(:commit_due_at, :id)
        .to_a
      shifts.zip(rows).each do |shift, row|
        range = dates_by_shift.fetch(shift.id)
        row["kiosk_unsaved_actions"] = intents
          .select { |intent| intent.clock_subject_id == shift.clock_subject_id && range.cover?(PayrollBusinessClock.date_for(intent.commit_due_at)) }
          .map do |intent|
            {
              "id" => intent.id.to_s,
              "action_kind" => intent.action_kind,
              "at" => intent.commit_due_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
              "outcome" => intent.outcome,
              "outcome_reason" => intent.outcome_reason
            }
          end
      end
    end

    def serialize_shift_review(
      company:, shift:, subject_shifts:, historical_assignments_by_subject:,
      assigned_group_ids:, review_groups_by_id:, self_employee_ids:, now:,
      dated_meal_waivers: [], period_locks: nil, include_history: false, restricted_view: false, location_attempts_by_shift: nil,
      hours_alert: nil, clock_rules_view: false
    )
      corrections = shift.corrections.sort_by { |c| [ c.revision_number, c.id ] }
      decisions = shift.review_decisions.sort_by { |d| [ d.decision_number, d.id ] }
      latest_correction = corrections.last
      latest_decision = decisions.last
      breaks = shift.breaks.reject(&:undone?).sort_by { |b| [ b.started_at, b.id ] }
      punches = shift.punches.reject(&:undone?).sort_by { |p| [ p.occurred_at, p.id ] }
      exceptions = shift.shift_exceptions.sort_by { |e| [ e.recorded_at, e.id ] }
      recovery_events = shift.recovery_events.sort_by { |r| [ r.occurred_at, r.id ] }

      snapshot = build_material_snapshot(
        company: company,
        shift: shift,
        latest_correction: latest_correction,
        latest_decision: latest_decision,
        subject_shifts: subject_shifts,
        dated_meal_waivers: dated_meal_waivers,
        breaks: breaks,
        punches: punches,
        recovery_events: recovery_events,
        exceptions: exceptions,
        now: now
      )

      effective = snapshot[:effective_calendar]
      effective_proxy = snapshot[:effective_proxy]
      full_workday_eval = snapshot[:full_workday_eval]
      full_split = snapshot[:full_split]
      all_applicable_exceptions = snapshot[:all_applicable_exceptions]
      material_fp = snapshot[:material_evidence_fingerprint]
      full_policy_facts = snapshot[:policy_facts]

      accessible_subject_shifts = subject_shifts.select do |other|
        other.id == shift.id || self.class.shift_accessible_to_reviewer?(
          shift: other,
          assigned_group_ids: assigned_group_ids,
          allow_unassigned: client_manager_company_scope?,
          historical_assignments_by_subject: historical_assignments_by_subject
        )
      end
      accessible_shift_ids = accessible_subject_shifts.map(&:id).to_set

      accessible_dated_waivers = dated_meal_waivers.select do |exc|
        exc.shift_id == shift.id || (exc.shift.present? && self.class.shift_accessible_to_reviewer?(
          shift: exc.shift,
          assigned_group_ids: assigned_group_ids,
          allow_unassigned: client_manager_company_scope?,
          historical_assignments_by_subject: historical_assignments_by_subject
        ))
      end

      accessible_related_proxies = accessible_subject_shifts.map do |other|
        other_latest = other.id == shift.id ? latest_correction : other.corrections.max_by { |c| [ c.revision_number, c.id ] }
        self.class.effective_shift_proxy_for(other, other_latest)
      end

      employee = shift.clock_subject&.employee
      worker_inputs = policy_worker_inputs(employee: employee, policy_facts: full_policy_facts)
      full_policy_summary = Timekeeping::PolicyEvaluator.shift_policy_summary(
        shift: effective_proxy,
        breaks: breaks,
        exceptions: exceptions,
        related_shifts: snapshot[:all_subject_proxies],
        extra_exceptions: dated_meal_waivers,
        now: now,
        **worker_inputs
      )
      scoped_workday_eval = Timekeeping::PolicyEvaluator.workday_evaluation_for_shift(
        shift: effective_proxy,
        related_shifts: accessible_related_proxies,
        now: now,
        breaks: breaks
      )
      scoped_policy_summary = Timekeeping::PolicyEvaluator.shift_policy_summary(
        shift: effective_proxy,
        breaks: breaks,
        exceptions: exceptions.select { |exc| Timekeeping::ReviewVisibility.exception_accessible?(exc, accessible_shift_ids: accessible_shift_ids) },
        related_shifts: accessible_related_proxies,
        extra_exceptions: accessible_dated_waivers,
        now: now,
        **worker_inputs
      )

      has_inaccessible_day_context = Timekeeping::ReviewVisibility.inaccessible_day_context?(
        full_workday_eval: full_workday_eval,
        scoped_workday_eval: scoped_workday_eval
      )
      has_inaccessible_split_context = Timekeeping::ReviewVisibility.inaccessible_split_context?(
        full_split: full_split,
        accessible_shift_ids: accessible_shift_ids
      )
      policy_summary = Timekeeping::ReviewVisibility.project_policy_summary(
        full_summary: full_policy_summary,
        scoped_summary: scoped_policy_summary,
        has_inaccessible_day_context: has_inaccessible_day_context,
        has_inaccessible_split_context: has_inaccessible_split_context
      )

      scoped_policy_facts = compute_pay_policy_facts(
        company: company,
        employee_id: shift.clock_subject&.employee_id,
        shift: shift,
        latest_correction: latest_correction,
        subject_shifts: accessible_subject_shifts,
        now: now,
        breaks: breaks
      )
      has_inaccessible_week_context = full_policy_facts[:rationals_by_workweek] != scoped_policy_facts[:rationals_by_workweek]
      visible_policy_facts = has_inaccessible_week_context ? scoped_policy_facts : full_policy_facts
      visible_weekly_worked = visible_policy_facts[:weekly_worked_seconds]
      visible_weekly_overtime = visible_policy_facts[:weekly_overtime_seconds]
      visible_daily_overtime = visible_policy_facts[:daily_overtime_seconds]
      visible_workweek_breakdown = visible_policy_facts[:workweek_breakdown]

      group_id = self.class.resolve_shift_review_group_id(
        shift: shift,
        historical_assignments_by_subject: historical_assignments_by_subject
      )
      group = review_groups_by_id[group_id]

      decision_current = decision_covers_current_material?(
        decision: latest_decision,
        latest_correction: latest_correction,
        current_material_fingerprint: material_fp,
        legacy_material_fingerprint: snapshot[:legacy_material_evidence_fingerprint],
        previous_material_fingerprint: snapshot[:previous_material_evidence_fingerprint]
      )
      reapproval_reason = unless decision_current
        reapproval_reason_for(
          shift: shift, decision: latest_decision, latest_correction: latest_correction,
          snapshot: snapshot, accessible_shift_ids: accessible_shift_ids
        )
      end

      current_review_status = decision_current ? latest_decision.review_status : "pending"
      current_ot_status = if decision_current && latest_decision.review_status != "pending"
        latest_decision.overtime_authorization_status
      else
        full_policy_facts[:overtime_flagged] ? "pending" : "not_applicable"
      end
      auto_approved = decision_current && latest_decision.auto_approval?

      # Dated waiver evidence can remain applicable after its anchor shift moved
      # out of the interval window. Its visibility still comes from that anchor.
      accessible_waiver_ids = accessible_dated_waivers.map(&:id).to_set
      visible_exceptions = all_applicable_exceptions.select do |exc|
        if exc.exception_type == "meal_waiver" && exc.shift_id != shift.id
          accessible_waiver_ids.include?(exc.id)
        else
          (exc.shift_id == shift.id || exc.related_shift_id == shift.id) &&
            Timekeeping::ReviewVisibility.exception_accessible?(exc, accessible_shift_ids: accessible_shift_ids)
        end
      end

      location_flagged = location_flagged?(punches, recovery_events)
      has_exceptions = visible_exceptions.any? ||
        recovery_events.any? ||
        location_flagged ||
        policy_summary["meal_waiver_pending_employer_attestation"] ||
        policy_summary["split_shift_exceeds_14_hours"] ||
        (policy_summary["meal_required"] && !policy_summary["qualifying_unpaid_meal_taken"] && !policy_summary["meal_waiver_effective"]) ||
        policy_summary["minor_break_missing"] ||
        full_policy_facts[:overtime_flagged] ||
        full_policy_facts[:midweek_workweek_change]

      corr_rev = snapshot[:correction_revision]
      dec_num = snapshot[:decision_number]

      {
        "id" => shift.id.to_s,
        "clock_subject_id" => shift.clock_subject_id.to_s,
        "employee" => employee ? {
          "id" => employee.id,
          "full_name" => employee.full_name,
          "status" => employee.status
        } : nil,
        "review_group" => group ? {
          "id" => group.id,
          "name" => group.name,
          "code" => group.code,
          "status" => group.status
        } : nil,
        "status" => shift.status,
        "entry_source" => shift.entry_source,
        "self_review_blocked" => employee ? self_employee_ids.include?(employee.id) : false,
        "current_review_status" => current_review_status,
        "auto_approved" => auto_approved,
        "has_exceptions" => has_exceptions,
        "attendance" => (Timekeeping::Attendance.shift_payload(shift.attendance) if shift.respond_to?(:attendance)),
        "original" => {
          "clocked_in_at" => self.class.format_precise_iso8601(shift.clocked_in_at, shift.timezone),
          "clocked_out_at" => self.class.format_precise_iso8601(shift.clocked_out_at, shift.timezone),
          "clock_in_work_date" => shift.clock_in_work_date.iso8601,
          "clock_out_work_date" => shift.clock_out_work_date&.iso8601,
          "workweek_started_on" => shift.workweek_started_on.iso8601,
          "timezone" => shift.timezone,
          "worked_seconds" => Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: breaks),
          "paid_break_seconds" => shift.paid_break_seconds,
          "unpaid_break_seconds" => shift.unpaid_break_seconds
        },
        "effective" => {
          "corrected" => latest_correction.present?,
          "clocked_in_at" => self.class.format_precise_iso8601(effective[:clocked_in_at], effective[:timezone]),
          "clocked_out_at" => self.class.format_precise_iso8601(effective[:clocked_out_at], effective[:timezone]),
          "clock_in_work_date" => effective[:clock_in_work_date].iso8601,
          "clock_out_work_date" => effective[:clock_out_work_date]&.iso8601,
          "workweek_started_on" => effective[:workweek_started_on].iso8601,
          "timezone" => effective[:timezone],
          "worked_seconds" => effective[:worked_seconds],
          "paid_break_seconds" => effective[:paid_break_seconds],
          "unpaid_break_seconds" => effective[:unpaid_break_seconds],
          "unpaid_meal_intervals" => serialize_meal_intervals(effective_proxy.corrected_unpaid_meal_intervals),
          "worked_meal_break_ids" => effective_proxy.worked_meal_break_ids.map(&:to_s)
        },
        "compensable_time" => {
          "known_compensable_worked_seconds" => effective[:worked_seconds],
          "original_worked_seconds" => Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: breaks),
          "corrected_worked_seconds" => latest_correction&.corrected_worked_seconds,
          "weekly_worked_seconds" => visible_weekly_worked,
          "weekly_overtime_threshold_seconds" => visible_policy_facts[:weekly_overtime_threshold_seconds],
          "daily_overtime_threshold_seconds" => visible_policy_facts[:daily_overtime_threshold_seconds],
          "weekly_overtime_seconds" => visible_weekly_overtime,
          "daily_overtime_seconds" => visible_daily_overtime,
          "workweek_breakdown" => visible_workweek_breakdown,
          "weekly_totals_scope" => has_inaccessible_week_context ? Timekeeping::ReviewVisibility::SCOPE_REVIEW_GROUPS : Timekeeping::ReviewVisibility::SCOPE_COMPLETE,
          "includes_out_of_scope_shifts" => has_inaccessible_week_context,
          "daily_over_8h" => full_workday_eval[:max_workday_rational] > DAILY_ALERT_THRESHOLD_SECONDS,
          "overtime_flagged" => full_policy_facts[:overtime_flagged],
          "unconfirmed_workweek" => full_policy_facts[:unconfirmed_workweek],
          "overtime_authorization_status" => current_ot_status,
          "compensable_regardless_of_ot_authorization" => true,
          "notice" => "All time worked is paid, even if the overtime is not approved."
        },
        "pay_policy" => {
          "workweek" => visible_policy_facts[:workweek],
          "work_profile" => restricted_view ? supervisor_work_profile(full_policy_facts[:work_profile]) : full_policy_facts[:work_profile]
        },
        "policy_summary" => policy_summary,
        "work_choice" => shift.work_choice_record ? Timekeeping::Assignments.serialize_shift_work_choice(shift.work_choice_record) : nil,
        "punches" => punches.map do |punch|
          {
            "id" => punch.id.to_s,
            "punch_type" => punch.punch_type,
            "capture_channel" => punch.capture_channel,
            "entered_by" => punch_entered_by(punch),
            "occurred_at" => self.class.format_precise_iso8601(punch.occurred_at, punch.timezone),
            "work_date" => punch.work_date.iso8601,
            "timezone" => punch.timezone,
            "notes" => punch.metadata&.dig("notes"),
            "worker_entered_at" => self.class.format_precise_iso8601(worker_entered_stop_recorded_at(punch, recovery_events), punch.timezone),
            "location_check" => punch.metadata&.dig("location_check")
          }
        end,
        "location_flagged" => location_flagged,
        "location_block_attempts" => location_block_attempts(shift, recovery_events, preloaded: location_attempts_by_shift),
        "breaks" => breaks.map do |brk|
          {
            "id" => brk.id.to_s,
            "break_type" => brk.break_type,
            "minimum_unpaid_meal_seconds" => brk.minimum_unpaid_meal_seconds,
            "status" => brk.status,
            "paid" => brk.paid?,
            "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal?,
            "started_at" => self.class.format_precise_iso8601(brk.started_at, brk.timezone),
            "ended_at" => self.class.format_precise_iso8601(brk.ended_at, brk.timezone),
            "duration_seconds" => brk.duration_seconds,
            "notes" => brk.notes,
            "break_type_label" => brk.break_type_label
          }
        end,
        "exceptions" => visible_exceptions.map do |exc|
          {
            "id" => exc.id.to_s,
            "shift_id" => exc.shift_id.to_s,
            "exception_type" => exc.exception_type,
            "authority_kind" => exc.authority_kind,
            "capture_channel" => exc.capture_channel,
            "work_date" => exc.work_date.iso8601,
            "related_shift_id" => exc.related_shift_id&.to_s,
            "worker_consented" => exc.worker_consented?,
            "employer_consented" => exc.employer_consented?,
            "extraordinary_emergency" => exc.extraordinary_emergency?,
            "reason" => exc.reason,
            "evidence_summary" => exc.evidence_summary,
            "recorded_at" => self.class.format_precise_iso8601(exc.recorded_at, exc.timezone),
            "actor_user_id" => exc.actor_user_id,
            "actor_name" => exc.actor_user&.name.presence,
            "actor_label" => exc.actor_label
          }
        end,
        "recovery_events" => recovery_events.map do |ev|
          {
            "id" => ev.id.to_s,
            "recovery_kind" => ev.recovery_kind,
            "recovery_source" => ev.recovery_source,
            "reason" => ev.reason,
            "occurred_at" => self.class.format_precise_iso8601(ev.occurred_at, ev.timezone),
            "work_date" => ev.work_date.iso8601,
            "actor_user_id" => ev.actor_user_id
          }
        end,
        "corrections" => corrections.map { |c| serialize_correction(c, review_groups_by_id) },
        "long_break_corrections" => long_break_correction_sources(breaks: breaks, exceptions: exceptions),
        "lunch_paid_sources" => lunch_paid_sources(breaks: breaks, exceptions: exceptions, effective_proxy: effective_proxy),
        "decisions" => decisions.map { |d| serialize_decision(d, review_groups_by_id: review_groups_by_id, restricted_view: restricted_view) },
        "auto_closure" => serialize_auto_closure(shift, corrections, current_review_status: current_review_status),
        **(clock_rules_view ? { "hours_alert" => hours_alert, "work_category" => Timekeeping::CategorySwitches.payload(shift, now: now) } : {}),
        "stuck" => shift.active? && shift.clocked_in_at <= now - Timekeeping::StuckShifts::THRESHOLD,
        "period_lock" => period_lock_for(shift, latest_correction, period_locks),
        "history" => (build_history(shift, punches, recovery_events, corrections, decisions, clock_rules_view: clock_rules_view) if include_history),
        "current_decision" => decision_current && latest_decision.review_status != "pending" ? serialize_decision(latest_decision, review_groups_by_id: review_groups_by_id, restricted_view: restricted_view) : nil,
        "reapproval_reason" => reapproval_reason,
        "source_revision" => {
          "shift_id" => shift.id.to_s,
          "clock_subject_id" => shift.clock_subject_id.to_s,
          "correction_revision" => corr_rev,
          "latest_correction_id" => latest_correction&.id&.to_s,
          "decision_number" => dec_num,
          "latest_decision_id" => latest_decision&.id&.to_s,
          "target_source_revision" => latest_decision&.target_source_revision,
          "decision_covers_latest_correction" => decision_current,
          "decision_covers_current_material" => decision_current,
          **(client_manager_company_scope? ? {} : { "material_evidence_fingerprint" => material_fp }),
          "effective_work_date" => effective[:clock_in_work_date].iso8601,
          "effective_workweek_started_on" => effective[:workweek_started_on].iso8601,
          "timezone" => effective[:timezone],
          "revision_token" => snapshot[:revision_token]
        }
      }.then { |row| row.merge("needs_attention" => needs_attention?(row)) }
    end

    # p3.03: a phone clock-in let through but flagged by the site location
    # rules, or a shift the worker recovered because the rules refused it.
    def location_flagged?(punches, recovery_events)
      punches.any? { |punch| punch.metadata&.dig("location_check", "decision") == "allowed_flagged" } ||
        recovery_events.any? { |event| event.recovery_source == "location_blocked" }
    end

    # The refused clock-ins behind a location-blocked recovery: the worker's
    # own rejected attempts from two hours before the recovered start to the
    # recovered end. Result, distance and accuracy only, never coordinates.
    # preloaded: the batch from load_location_block_attempts_by_shift, so the
    # workspace list runs one query for the page instead of one per shift.
    def location_block_attempts(shift, recovery_events, preloaded: nil)
      return [] unless location_attempts_apply?(shift, recovery_events)
      return preloaded.fetch(shift.id, []) if preloaded

      load_location_block_attempts_by_shift([ shift ]).fetch(shift.id, [])
    end

    def location_attempts_apply?(shift, recovery_events)
      shift.clocked_out_at.present? && recovery_events.any? { |event| event.recovery_source == "location_blocked" }
    end

    def load_location_block_attempts_by_shift(shifts)
      eligible = shifts.select { |shift| location_attempts_apply?(shift, shift.recovery_events) }
      return {} if eligible.empty?

      from = eligible.map { |shift| shift.clocked_in_at - LOCATION_ATTEMPT_LOOKBACK }.min
      to = eligible.map(&:clocked_out_at).max
      actions = TimekeepingClockAction
        .where(company_id: eligible.map(&:company_id).uniq, clock_subject_id: eligible.map(&:clock_subject_id).uniq,
          action_type: "clock_in", capture_channel: "phone", outcome_kind: "rejected")
        .where(created_at: from..to)
        .where("outcome_payload->>'code' IN (?)", Timekeeping::PhoneClock::LOCATION_BLOCK_CODES.values)
        .order(:created_at, :id)
        .to_a
      actions_by_subject = actions.group_by(&:clock_subject_id)

      eligible.to_h do |shift|
        window = (shift.clocked_in_at - LOCATION_ATTEMPT_LOOKBACK)..shift.clocked_out_at
        attempts = (actions_by_subject[shift.clock_subject_id] || [])
          .select { |action| action.company_id == shift.company_id && window.cover?(action.created_at) }
          .first(LOCATION_ATTEMPTS_LIMIT)
          .map do |action|
            {
              "attempted_at" => self.class.format_precise_iso8601(action.created_at, shift.timezone),
              "code" => action.outcome_payload["code"],
              "location_check" => action.outcome_payload["location_check"]
            }
          end
        [ shift.id, attempts ]
      end
    end

    def build_material_snapshot(
      company:, shift:, latest_correction:, latest_decision:, subject_shifts:,
      breaks:, punches:, recovery_events:, exceptions:, now:, dated_meal_waivers: []
    )
      effective_calendar = effective_shift_values(shift, latest_correction, now: now, breaks: breaks)
      effective_proxy = self.class.effective_shift_proxy_for(shift, latest_correction, breaks: breaks, exceptions: exceptions)

      all_subject_proxies = subject_shifts.map do |other|
        if other.id == shift.id
          effective_proxy
        else
          other_latest = other.corrections.max_by { |c| [ c.revision_number, c.id ] }
          self.class.effective_shift_proxy_for(other, other_latest)
        end
      end

      full_workday_eval = Timekeeping::PolicyEvaluator.workday_evaluation_for_shift(
        shift: effective_proxy,
        related_shifts: all_subject_proxies,
        now: now,
        breaks: breaks
      )
      full_split = Timekeeping::PolicyEvaluator.split_shift_analysis(
        shift: effective_proxy,
        related_shifts: all_subject_proxies,
        now: now
      )
      all_applicable_exceptions = Timekeeping::PolicyEvaluator.applicable_exceptions_for_shift(
        shift: effective_proxy,
        own_exceptions: exceptions,
        related_shifts: all_subject_proxies,
        affected_dates: full_workday_eval[:dates],
        split_pairs: full_split[:pairs],
        extra_exceptions: dated_meal_waivers
      )
      policy_facts = compute_pay_policy_facts(
        company: company,
        employee_id: shift.clock_subject&.employee_id,
        shift: shift,
        latest_correction: latest_correction,
        subject_shifts: subject_shifts,
        now: now,
        breaks: breaks
      )

      touched_dates_set = full_workday_eval[:dates].to_set
      touched_workweeks_set = policy_facts[:touched_workweeks].to_set
      split_neighbor_ids = full_split[:pairs].map { |p| p[:related_shift_id] }.to_set

      workweek_for_date = {}
      resolve_ww = lambda do |date|
        workweek_for_date[date] ||= begin
          ww = policy_workweek_for(company.id, date)
          start_weekday = ww&.starts_on_weekday || 0
          date - ((date.wday - start_weekday) % 7).days
        end
      end

      workday_threshold_predicates = full_workday_eval[:dates].sort.map do |date|
        key = date.iso8601
        day_rational = full_workday_eval[:rationals].fetch(key, 0r)
        [
          key,
          day_rational > Timekeeping::PolicyEvaluator::MEAL_REQUIRED_THRESHOLD_SECONDS,
          day_rational <= Timekeeping::PolicyEvaluator::MEAL_WAIVER_MAX_WORKDAY_SECONDS,
          day_rational > DAILY_ALERT_THRESHOLD_SECONDS
        ]
      end

      threshold_predicates = {
        overtime_flagged: policy_facts[:overtime_flagged],
        workweek_overtime_crossed: policy_facts[:workweek_overtime_crossed],
        workday_predicates: workday_threshold_predicates,
        split_shift_exceeds_14_hours: full_split[:split_shift_exceeds_14_hours],
        split_exceeding_pairs: full_split[:exceeding_pairs].map { |p| [ p[:first_shift].id, p[:second_shift].id ] }.sort
      }

      # Shifts on later dates of the workweek that can't change this shift's
      # pay (nil when none; see later_neighbor_context). The week's overtime
      # flags above still count every shift, so a week crossing its threshold
      # still resets the approval.
      later_ids = later_neighbor_context(
        company: company, shift: shift, latest_correction: latest_correction, subject_shifts: subject_shifts,
        now: now, breaks: breaks, touched_dates: touched_dates_set, split_neighbor_ids: split_neighbor_ids,
        policy_facts: policy_facts
      )

      # A neighbor shift stays in the fingerprint only when it can change this
      # shift's own pay-relevant result. Everything else on the shift's day or
      # week (an ordinary Tuesday session after an approved Monday) cannot, so
      # it must not revoke the approval. The thresholds a neighbor can move are
      # already hashed above (threshold_predicates); this decides whose raw
      # evidence also counts. When in doubt a neighbor counts, so approvals fail
      # safe:
      #   * it forms an over-14-hour split shift with this shift,
      #   * it shares a workday with this shift and that day is over the
      #     5-hour meal line or the 8-hour daily alert, or it carries corrected
      #     unpaid meal intervals, or either shift runs across midnight,
      #   * it shares a workweek with this shift while overtime is active there
      #     (or the week's rules changed midweek, so overtime cannot be proven
      #     isolated), unless it falls on later dates of that workweek that
      #     can't change this shift's pay (Timekeeping::LaterWorkweekDays).
      exceeding_neighbor_ids = full_split[:exceeding_pairs].map { |p| p[:related_shift_id] }.to_set
      shift_spans_midnight = touched_dates_set.size > 1
      hot_dates = touched_dates_set.select do |date|
        day_rational = full_workday_eval[:rationals].fetch(date.iso8601, 0r)
        day_rational > Timekeeping::PolicyEvaluator::MEAL_REQUIRED_THRESHOLD_SECONDS ||
          day_rational > DAILY_ALERT_THRESHOLD_SECONDS
      end.to_set
      hot_workweeks = policy_facts[:overtime_active_workweeks]

      legacy_neighbors = []
      material_neighbors = []
      # The neighbors the rule before later-date neighbors were set aside
      # counted, less the set-aside ones recorded after the latest decision:
      # what an approval recorded under that rule hashed, so it keeps
      # covering the shift (and its worksheet day keeps its revision) when
      # only such a shift is added. Changes to the shifts it did hash still
      # reset it.
      previous_material_neighbors = []
      decided_at = latest_decision&.created_at
      subject_shifts.each do |other|
        next if other.id == shift.id

        other_latest = other.corrections.max_by { |c| [ c.revision_number, c.id ] }
        other_proxy = self.class.effective_shift_proxy_for(other, other_latest)
        other_dates = Timekeeping::PolicyEvaluator.affected_work_dates(other_proxy, now: now)
        shared_dates = other_dates.select { |d| touched_dates_set.include?(d) }
        shares_workweek = other_dates.any? { |d| touched_workweeks_set.include?(resolve_ww.call(d)) }
        next unless split_neighbor_ids.include?(other.id) || shared_dates.any? || shares_workweek

        other_unpaid_breaks = other_proxy.breaks
          .select { |b| b.completed? && !b.paid? && b.qualifying_unpaid_meal? }
          .sort_by(&:id)
          .map { |b| [ b.id, b.duration_seconds, b.started_at.utc.iso8601(6), b.ended_at&.utc&.iso8601(6) ] }

        neighbor = {
          id: other.id,
          status: other.status,
          effective_clocked_in_at: other_proxy.clocked_in_at.utc.iso8601(6),
          effective_clocked_out_at: other_proxy.clocked_out_at&.utc&.iso8601(6),
          stored_worked_seconds: other_latest ? other_latest.corrected_worked_seconds : other.worked_seconds,
          effective_unpaid_break_seconds: other_proxy.unpaid_break_seconds,
          latest_correction_id: other_latest&.id,
          latest_correction_revision: other_latest&.revision_number || 0,
          unpaid_breaks: other_unpaid_breaks
        }
        if other_proxy.corrected_unpaid_meal_intervals.any?
          neighbor[:unpaid_meal_intervals] = other_proxy.corrected_unpaid_meal_intervals.map(&:fingerprint_value)
        end

        # Every neighbor the pre-B1 rule hashed, so decisions recorded under it
        # still match until something actually changes (see
        # decision_covers_current_material?).
        legacy_neighbors << neighbor

        shares_hot_day = shared_dates.any? do |d|
          hot_dates.include?(d) || other_proxy.corrected_unpaid_meal_intervals.any? ||
            shift_spans_midnight || other_dates.size > 1
        end
        in_hot_workweek = other_dates.any? { |d| hot_workweeks.include?(resolve_ww.call(d)) }
        always_material = exceeding_neighbor_ids.include?(other.id) || shares_hot_day
        material_neighbors << neighbor if always_material || (in_hot_workweek && !later_ids&.include?(other.id))
        added_since_decision = later_ids&.include?(other.id) && decided_at && other.created_at > decided_at
        previous_material_neighbors << neighbor if (always_material || in_hot_workweek) && !added_since_decision
      end
      legacy_neighbors.sort_by! { |entry| entry[:id] }
      material_neighbors.sort_by! { |entry| entry[:id] }
      previous_material_neighbors.sort_by! { |entry| entry[:id] }

      neighbor_policy_dates = material_neighbors.flat_map { |n| policy_facts[:contributing_dates_by_shift_id].fetch(n[:id], []) }
      workweek_policy = policy_facts[:own_policy_inputs_for].call(neighbor_policy_dates)

      fingerprint_args = {
        shift: shift,
        latest_correction: latest_correction,
        breaks: breaks,
        punches: punches,
        recovery_events: recovery_events,
        applicable_exceptions: all_applicable_exceptions,
        policy_facts: policy_facts,
        threshold_predicates: threshold_predicates
      }
      material_fp = compute_material_evidence_fingerprint(
        **fingerprint_args, material_neighbors: material_neighbors, workweek_policy: workweek_policy
      )
      legacy_material_fp = compute_material_evidence_fingerprint(
        **fingerprint_args, material_neighbors: legacy_neighbors, workweek_policy: policy_facts[:workweek_policy_inputs]
      )
      previous_material_fp = if later_ids
        previous_policy_dates = previous_material_neighbors.flat_map { |n| policy_facts[:contributing_dates_by_shift_id].fetch(n[:id], []) }
        compute_material_evidence_fingerprint(
          **fingerprint_args, material_neighbors: previous_material_neighbors,
          workweek_policy: policy_facts[:own_policy_inputs_for].call(previous_policy_dates)
        )
      end
      material_components = build_material_components(
        shift: shift,
        latest_correction: latest_correction,
        breaks: breaks,
        punches: punches,
        recovery_events: recovery_events,
        applicable_exceptions: all_applicable_exceptions,
        # Explains a reset only: a later shift that pushes the week over its
        # threshold is still named as the cause.
        material_neighbors: previous_material_neighbors,
        all_neighbors: legacy_neighbors,
        policy_facts: policy_facts,
        threshold_predicates: threshold_predicates,
        timezone: effective_calendar[:timezone]
      )

      corr_rev = latest_correction&.revision_number || 0
      dec_num = latest_decision&.decision_number || 0

      {
        correction_revision: corr_rev,
        decision_number: dec_num,
        effective_calendar: effective_calendar,
        effective_proxy: effective_proxy,
        all_subject_proxies: all_subject_proxies,
        full_workday_eval: full_workday_eval,
        full_split: full_split,
        all_applicable_exceptions: all_applicable_exceptions,
        policy_facts: policy_facts,
        material_evidence_fingerprint: material_fp,
        legacy_material_evidence_fingerprint: legacy_material_fp,
        previous_material_evidence_fingerprint: previous_material_fp,
        # The fingerprint a native worksheet day hashes for this shift: the one
        # its decision recorded when that is the current one, otherwise (an
        # approval recorded before later shifts were set aside) the previous
        # rule's, so neither the deploy nor a change to a set-aside shift gives
        # an unchanged day a new revision.
        projection_material_evidence_fingerprint: projection_material_fp(latest_decision, material_fp, previous_material_fp),
        material_components: material_components,
        revision_token: "s#{shift.id}:c#{corr_rev}:d#{dec_num}:e#{material_fp[0, 32]}"
      }
    end

    COMPONENT_CHANGE_TEXT = {
      "shift" => "this shift's own clock times or punches changed",
      "breaks" => "a meal or rest break on this shift changed",
      "correction" => "this shift was corrected",
      "exceptions" => "a meal waiver or attestation that covers this shift changed",
      "workweek_rules" => "the workweek, overtime rule, or this worker's pay setup changed",
      "overtime" => {
        now: "the week's hours now cross the overtime line",
        no_longer: "the week's hours no longer cross the overtime line",
        # Neither then nor now: a time edit moved the shift into another workweek.
        neither: "the workweek this shift counts in changed"
      },
      "meal" => "the day's total hours crossed a meal-break line (5 hours, the 6-hour waiver limit, or the 8-hour daily alert)",
      "split" => {
        now: "the time between this shift and another shift on the same day now exceeds the 14-hour split-shift limit",
        no_longer: "the time between this shift and another shift on the same day no longer exceeds the 14-hour split-shift limit"
      }
    }.freeze

    def digest_of(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end

    # Compact, per-topic digests of the evidence behind material_fp, stored on
    # each decision. When an approval later stops covering the shift, comparing
    # them says plainly what changed and which neighbor shift caused it.
    def build_material_components(
      shift:, latest_correction:, breaks:, punches:, recovery_events:,
      applicable_exceptions:, material_neighbors:, all_neighbors:, policy_facts:, threshold_predicates:, timezone:
    )
      material_ids = material_neighbors.map { |entry| entry[:id] }.to_set
      neighbors = all_neighbors.to_h do |entry|
        [
          entry[:id].to_s,
          {
            "digest" => digest_of(entry),
            "material" => material_ids.include?(entry[:id]),
            "clocked_in_at" => entry[:effective_clocked_in_at],
            "clocked_out_at" => entry[:effective_clocked_out_at]
          }
        ]
      end
      {
        "version" => 1,
        "timezone" => timezone,
        "topics" => {
          "shift" => digest_of([
            shift.status, shift.clocked_in_at.utc.iso8601(6), shift.clocked_out_at&.utc&.iso8601(6),
            shift.worked_seconds, shift.paid_break_seconds, shift.unpaid_break_seconds,
            punches.sort_by(&:id).map { |pn| [ pn.id, pn.punch_type, pn.occurred_at.utc.iso8601(6) ] },
            recovery_events.sort_by(&:id).map { |r| [ r.id, r.recovery_kind, r.occurred_at.utc.iso8601(6) ] }
          ]),
          "breaks" => digest_of(breaks.sort_by(&:id).map do |b|
            [ b.id, b.break_type, b.status, b.paid?, b.qualifying_unpaid_meal?, b.duration_seconds, b.started_at.utc.iso8601(6), b.ended_at&.utc&.iso8601(6) ]
          end),
          "correction" => digest_of(latest_correction ? material_correction_evidence(latest_correction) : nil),
          "exceptions" => digest_of(applicable_exceptions.sort_by(&:id).map do |e|
            [ e.id, e.shift_id, e.related_shift_id, e.exception_type, e.authority_kind, e.work_date.iso8601, e.worker_consented?, e.employer_consented?, e.extraordinary_emergency? ]
          end),
          # Rule rows for the shift's own dates, not neighbor dates: a punch that only adds hours
          # must report overtime, never "the workweek rules changed".
          "workweek_rules" => digest_of([
            policy_facts[:own_policy_inputs_for].call([]), policy_facts[:work_profile],
            policy_facts[:midweek_workweek_change], policy_facts[:unconfirmed_workweek]
          ]),
          "overtime" => digest_of([ threshold_predicates[:overtime_flagged], threshold_predicates[:workweek_overtime_crossed] ]),
          "meal" => digest_of(threshold_predicates[:workday_predicates]),
          "split" => digest_of([ threshold_predicates[:split_shift_exceeds_14_hours], threshold_predicates[:split_exceeding_pairs] ])
        },
        "neighbors" => neighbors
      }
    end

    # Plain-English account of why an earlier approval no longer covers the
    # shift: what changed and which shift caused it. Nil unless the latest
    # decision was an approval. Decisions recorded before components were
    # stored only have a hash, so they get a general explanation.
    def reapproval_reason_for(shift:, decision:, latest_correction:, snapshot:, accessible_shift_ids:)
      return nil unless decision&.review_status == "approved"

      changes = []
      caused_by = []
      recorded = decision.metadata&.dig("material_components")
      current = snapshot[:material_components]
      zone = ActiveSupport::TimeZone[current["timezone"].to_s] || ActiveSupport::TimeZone["UTC"]

      corrected_since = decision.target_source_revision != (latest_correction&.revision_number || 0) ||
        decision.shift_correction_id != latest_correction&.id

      if recorded.is_a?(Hash) && recorded["topics"].is_a?(Hash)
        COMPONENT_CHANGE_TEXT.each_key do |topic|
          changes << topic if recorded["topics"][topic] != current["topics"][topic]
        end
        changes |= [ "correction" ] if corrected_since

        old_neighbors = recorded["neighbors"] || {}
        new_neighbors = current["neighbors"]
        (old_neighbors.keys | new_neighbors.keys).sort_by(&:to_i).each do |id|
          before = old_neighbors[id]
          after = new_neighbors[id]
          next if before && after && before["digest"] == after["digest"]
          # A shift only counts as a cause if it counts toward this shift's pay now or did when approved.
          next unless before&.dig("material") || after&.dig("material")

          caused_by << reapproval_neighbor_label(id.to_i, after || before, zone, accessible_shift_ids)
        end
        changes << "neighbors" if changes.empty? && caused_by.any?
      else
        changes << "correction" if corrected_since
      end

      sentences = changes.filter_map do |topic|
        if topic == "neighbors"
          "another shift on the same day or week that counts toward this shift changed"
        else
          component_change_text(topic, decision: decision, snapshot: snapshot)
        end
      end

      detail = if sentences.any?
        "#{sentences.to_sentence.upcase_first}."
      else
        "Something that counts toward this shift's hours, meal break, or overtime changed after it was approved."
      end
      shown = caused_by.uniq
      detail += " Caused by: #{shown.first(3).join('; ')}#{shown.size > 3 ? "; and #{shown.size - 3} more" : ''}." if shown.any?

      {
        "summary" => "Approved earlier, but it needs a new look. #{detail} Review and approve again.",
        "changes" => changes,
        "caused_by" => caused_by.uniq
      }
    end

    # Overtime and the split-shift span change in one direction or the other, so
    # say which one applies to the shift as it is now.
    def component_change_text(topic, decision:, snapshot:)
      text = COMPONENT_CHANGE_TEXT[topic]
      return text if text.is_a?(String)

      if topic == "split"
        text[snapshot.dig(:full_split, :split_shift_exceeds_14_hours) ? :now : :no_longer]
      elsif snapshot.dig(:policy_facts, :overtime_flagged)
        text[:now]
      else
        text[decision.metadata&.dig("overtime_flagged") == false ? :neither : :no_longer]
      end
    end

    def reapproval_neighbor_label(shift_id, info, zone, accessible_shift_ids)
      return "another shift outside your review group" unless accessible_shift_ids.include?(shift_id)

      started = Time.iso8601(info["clocked_in_at"]).in_time_zone(zone)
      ended = info["clocked_out_at"] ? Time.iso8601(info["clocked_out_at"]).in_time_zone(zone) : nil
      range = "#{started.strftime('%a %b %-d, %-l:%M %p')} to #{ended ? ended.strftime('%-l:%M %p') : 'still open'}"
      "the shift on #{range}"
    end

    # legacy_material_fingerprint: the same evidence hashed with every
    # same-day/same-week neighbor (the rule before B1). Approvals recorded
    # under it keep covering the shift until something really changes, so the
    # narrower rule does not revoke approvals on deploy.
    # previous_material_fingerprint: the same for the rule before shifts on
    # later dates that can't change this shift's pay were set aside, less such
    # shifts recorded after the decision (see build_material_snapshot).
    def decision_covers_current_material?(decision:, latest_correction:, current_material_fingerprint:,
      legacy_material_fingerprint: nil, previous_material_fingerprint: nil)
      return false unless decision
      return false unless decision.target_source_revision == (latest_correction&.revision_number || 0)
      return false unless decision.shift_correction_id == latest_correction&.id

      recorded_fp = decision.metadata&.dig("material_evidence_fingerprint")
      return true if recorded_fp.blank?

      [ current_material_fingerprint, legacy_material_fingerprint, previous_material_fingerprint ].compact.include?(recorded_fp)
    end

    def projection_material_fp(decision, material_fp, previous_material_fp)
      return material_fp if previous_material_fp.nil? || decision&.metadata&.dig("material_evidence_fingerprint") == material_fp

      previous_material_fp
    end

    def compute_material_evidence_fingerprint(
      shift:, latest_correction:, breaks:, punches:, recovery_events:,
      applicable_exceptions:, material_neighbors:, policy_facts:, threshold_predicates:, workweek_policy: nil
    )
      canonical = JSON.generate(
        shift_id: shift.id,
        status: shift.status,
        clocked_in_at: shift.clocked_in_at.utc.iso8601(6),
        clocked_out_at: shift.clocked_out_at&.utc&.iso8601(6),
        clock_in_work_date: shift.clock_in_work_date.iso8601,
        clock_out_work_date: shift.clock_out_work_date&.iso8601,
        workweek_started_on: shift.workweek_started_on.iso8601,
        worked_seconds: shift.worked_seconds,
        paid_break_seconds: shift.paid_break_seconds,
        unpaid_break_seconds: shift.unpaid_break_seconds,
        correction: latest_correction ? material_correction_evidence(latest_correction) : nil,
        punches: punches.sort_by(&:id).map { |p| [ p.id, p.punch_type, p.occurred_at.utc.iso8601(6) ] },
        breaks: breaks.sort_by(&:id).map do |b|
          [ b.id, b.break_type, b.status, b.paid?, b.qualifying_unpaid_meal?, b.duration_seconds, b.started_at.utc.iso8601(6), b.ended_at&.utc&.iso8601(6) ]
        end,
        recovery_events: recovery_events.sort_by(&:id).map { |r| [ r.id, r.recovery_kind, r.occurred_at.utc.iso8601(6) ] },
        exceptions: applicable_exceptions.sort_by(&:id).map do |e|
          [ e.id, e.shift_id, e.related_shift_id, e.exception_type, e.authority_kind, e.work_date.iso8601, e.worker_consented?, e.employer_consented?, e.extraordinary_emergency? ]
        end,
        material_neighbors: material_neighbors,
        workweek_policy: workweek_policy || policy_facts[:workweek_policy_inputs],
        work_profile: policy_facts[:work_profile],
        threshold_predicates: threshold_predicates
      )
      Digest::SHA256.hexdigest(canonical)
    end

    def material_correction_evidence(correction)
      evidence = {
        id: correction.id,
        revision_number: correction.revision_number,
        clocked_in_at: correction.corrected_clocked_in_at.utc.iso8601(6),
        clocked_out_at: correction.corrected_clocked_out_at.utc.iso8601(6),
        worked_seconds: correction.corrected_worked_seconds,
        paid_break_seconds: correction.corrected_paid_break_seconds,
        unpaid_break_seconds: correction.corrected_unpaid_break_seconds
      }
      # Added only when present, so fingerprints recorded before M9 still match.
      intervals = self.class.meal_intervals_from(correction)
      evidence[:unpaid_meal_intervals] = intervals.map(&:fingerprint_value) if intervals.any?
      evidence
    end

    def serialize_correction(correction, review_groups_by_id)
      {
        "id" => correction.id.to_s,
        "shift_id" => correction.shift_id.to_s,
        "revision_number" => correction.revision_number,
        "supersedes_correction_id" => correction.supersedes_correction_id&.to_s,
        "review_group_id" => review_groups_by_id[correction.review_group_id]&.id,
        "actor_user_id" => correction.actor_user_id,
        "actor_name" => correction.actor_user&.name,
        "corrected_clocked_in_at" => self.class.format_precise_iso8601(correction.corrected_clocked_in_at, correction.timezone),
        "corrected_clocked_out_at" => self.class.format_precise_iso8601(correction.corrected_clocked_out_at, correction.timezone),
        "corrected_clock_in_work_date" => correction.corrected_clock_in_work_date.iso8601,
        "corrected_clock_out_work_date" => correction.corrected_clock_out_work_date.iso8601,
        "corrected_workweek_started_on" => correction.corrected_workweek_started_on.iso8601,
        "timezone" => correction.timezone,
        "corrected_paid_break_seconds" => correction.corrected_paid_break_seconds,
        "corrected_unpaid_break_seconds" => correction.corrected_unpaid_break_seconds,
        "corrected_worked_seconds" => correction.corrected_worked_seconds,
        "unpaid_meal_intervals" => serialize_meal_intervals(self.class.meal_intervals_from(correction)),
        "worked_meal_break_ids" => self.class.worked_meal_break_ids_from(correction).map(&:to_s),
        "kept_paid_breaks" => self.class.kept_paid_breaks_payload(correction),
        "reason" => correction.reason,
        "recorded_at" => self.class.format_precise_iso8601(correction.recorded_at, correction.timezone),
        "metadata" => client_manager_company_scope? ? correction.metadata.slice("locked_period_override", "self_review") : correction.metadata
      }
    end

    # A time supervisor reviews hours, not pay: the audience payload says only
    # whether overtime review applies, never the pay basis, the standard
    # weekly hours or the exempt/nonexempt label behind it.
    def supervisor_work_profile(work_profile)
      profile = work_profile.is_a?(Hash) ? work_profile : {}
      exempt = profile["overtime_status"] == "exempt" && profile["confirmation_status"] == "confirmed"
      {
        "overtime_review_applies" => !exempt,
        "confirmation_status" => profile["confirmation_status"]
      }
    end

    def serialize_decision(decision, review_groups_by_id:, restricted_view: false)
      metadata = Timekeeping::ReviewVisibility.project_decision_metadata(metadata: decision.metadata)
      SUPERVISOR_HIDDEN_DECISION_METADATA_KEYS.each { |key| metadata.delete(key) } if restricted_view
      # Server-side diff state for reapproval_reason: it holds every same-week shift's id and
      # times, in or out of the reviewer's group, so it is never serialized.
      metadata.delete("material_components")
      metadata = metadata.slice("prior_review_status", "overtime_flagged", "locked_period_override", "self_review") if client_manager_company_scope?
      {
        "id" => decision.id.to_s,
        "shift_id" => decision.shift_id.to_s,
        "decision_number" => decision.decision_number,
        "supersedes_decision_id" => decision.supersedes_decision_id&.to_s,
        "shift_correction_id" => decision.shift_correction_id&.to_s,
        "target_source_revision" => decision.target_source_revision,
        "review_group_id" => review_groups_by_id[decision.review_group_id]&.id,
        "review_batch_id" => decision.review_batch_id&.to_s,
        "decision_source" => decision.decision_source,
        "actor_user_id" => decision.actor_user_id,
        "actor_name" => decision.auto_approval? ? "System (auto-approval)" : decision.actor_user&.name,
        "review_status" => decision.review_status,
        "overtime_authorization_status" => decision.overtime_authorization_status,
        "compensable_worked_seconds" => decision.compensable_worked_seconds,
        "reason" => decision.reason,
        "decided_at" => self.class.format_precise_iso8601(decision.decided_at, PayrollBusinessClock::TIME_ZONE),
        "metadata" => metadata
      }
    end

    def effective_shift_values(shift, latest_correction, now:, breaks: nil)
      if latest_correction
        {
          clocked_in_at: latest_correction.corrected_clocked_in_at,
          clocked_out_at: latest_correction.corrected_clocked_out_at,
          clock_in_work_date: latest_correction.corrected_clock_in_work_date,
          clock_out_work_date: latest_correction.corrected_clock_out_work_date,
          workweek_started_on: latest_correction.corrected_workweek_started_on,
          timezone: latest_correction.timezone,
          worked_seconds: latest_correction.corrected_worked_seconds,
          paid_break_seconds: latest_correction.corrected_paid_break_seconds,
          unpaid_break_seconds: latest_correction.corrected_unpaid_break_seconds
        }
      else
        {
          clocked_in_at: shift.clocked_in_at,
          clocked_out_at: shift.clocked_out_at,
          clock_in_work_date: shift.clock_in_work_date,
          clock_out_work_date: shift.clock_out_work_date,
          workweek_started_on: shift.workweek_started_on,
          timezone: shift.timezone,
          worked_seconds: Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: breaks),
          paid_break_seconds: shift.paid_break_seconds,
          unpaid_break_seconds: shift.unpaid_break_seconds
        }
      end
    end

    # Neighbor shifts that fall only on dates after this shift's last day in
    # its workweek (not its split-shift partners), when that later time can't
    # change this shift's pay (Timekeeping::LaterWorkweekDays): the worker
    # has no overtime through this shift's last day, is paid straight time
    # all week, or is paid one rate all week. Overtime is allocated in date
    # order, so those shifts can't change this shift's overtime either.
    # Returns their ids, or nil when no such shift exists.
    def later_neighbor_context(company:, shift:, latest_correction:, subject_shifts:, now:, breaks:, touched_dates:,
      split_neighbor_ids:, policy_facts:)
      employee_id = shift.clock_subject&.employee_id
      last_date = touched_dates.max
      return unless employee_id && last_date

      candidate_ids = subject_shifts.filter_map do |other|
        next if other.id == shift.id || split_neighbor_ids.include?(other.id)

        other_latest = other.corrections.max_by { |c| [ c.revision_number, c.id ] }
        other_dates = Timekeeping::PolicyEvaluator.affected_work_dates(self.class.effective_shift_proxy_for(other, other_latest), now: now)
        other.id if other_dates.any? && other_dates.all? { |d| d > last_date }
      end.to_set
      return if candidate_ids.empty?

      facts = compute_pay_policy_facts(
        company: company, employee_id: employee_id, shift: shift, latest_correction: latest_correction,
        subject_shifts: subject_shifts.reject { |other| candidate_ids.include?(other.id) }, now: now, breaks: breaks
      )
      employee = policy_rate_employee(company.id, employee_id)
      inert = policy_facts[:touched_workweeks].all? do |ww_start|
        breakdown = facts[:workweek_breakdown].fetch(ww_start.iso8601, {})
        next false if breakdown["unconfirmed_workweek"]

        dates = ww_start..(ww_start + 6.days)
        straight_time = dates.all? do |date|
          profile = policy_work_profile_for(company.id, employee_id, date)
          profile&.confirmed? && profile.overtime_status != "needs_review" && (profile.exempt? || profile.pay_basis == "contractor")
        end
        overtime = straight_time ? 0 : breakdown["overtime_seconds"]
        !Timekeeping::LaterWorkweekDays.change_earlier_pay?(employee: employee, dates: dates, overtime_seconds: overtime)
      end
      candidate_ids if inert
    end

    # The worker with the wage rates that price their time, once per review.
    def policy_rate_employee(company_id, employee_id)
      (@policy_rate_employees ||= {})[[ company_id, employee_id ]] ||=
        Employee.where(company_id: company_id, id: employee_id)
          .preload(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).first
    end

    def compute_pay_policy_facts(company:, employee_id:, shift:, latest_correction:, subject_shifts:, now:, breaks: nil)
      effective = effective_shift_values(shift, latest_correction, now: now, breaks: breaks)
      effective_proxy = self.class.effective_shift_proxy_for(shift, latest_correction, breaks: breaks)

      workweek_cache = {}
      workweek_for = lambda do |work_date|
        workweek_cache[work_date] ||= begin
          ww = policy_workweek_for(company.id, work_date)
          start_weekday = ww&.starts_on_weekday || 0
          {
            row: ww,
            started_on: work_date - ((work_date.wday - start_weekday) % 7).days
          }
        end
      end

      # Determine all Guam calendar dates and Guam workweeks touched by this shift.
      shift_dates = Timekeeping::PolicyEvaluator.affected_work_dates(effective_proxy, now: now, breaks: breaks)
      touched_workweeks = shift_dates.map { |d| workweek_for.call(d)[:started_on] }.uniq

      # Split every subject shift across its Guam calendar days so overnight
      # shifts spanning a Guam workweek boundary allocate hours to the exact
      # workweek in which each portion was worked.
      rationals_by_workweek = Hash.new(0r)
      reported_by_workweek = Hash.new(0r)
      day_exact_by_ww = Hash.new { |h, k| h[k] = Hash.new(0r) }
      day_reported_by_ww = Hash.new { |h, k| h[k] = Hash.new(0r) }
      contributing_dates = []
      contributing_dates_by_shift_id = Hash.new { |h, k| h[k] = [] }
      subject_shifts.each do |other|
        other_latest = other.id == shift.id ? latest_correction : other.corrections.max_by { |c| [ c.revision_number, c.id ] }
        other_breaks = other.id == shift.id ? breaks : nil
        other_proxy = self.class.effective_shift_proxy_for(other, other_latest, breaks: other_breaks)
        other_dates = Timekeeping::PolicyEvaluator.affected_work_dates(other_proxy, now: now, breaks: other_breaks)
        other_dates.each do |date|
          ww_start = workweek_for.call(date)[:started_on]
          next unless touched_workweeks.include?(ww_start)

          contributing_dates << date
          contributing_dates_by_shift_id[other.id] << date
          slice = Timekeeping::PolicyEvaluator.shift_compensable_time_on_day(
            other_proxy,
            work_date: date,
            now: now,
            breaks: other_breaks
          )
          rationals_by_workweek[ww_start] += slice.exact_seconds
          reported_by_workweek[ww_start] += slice.reported_seconds
          day_exact_by_ww[ww_start][date] += slice.exact_seconds
          day_reported_by_ww[ww_start][date] += slice.reported_seconds
        end
      end

      work_profile = employee_id ? policy_work_profile_for(company.id, employee_id, effective[:clock_in_work_date]) : nil
      # Only a confirmed exempt work profile may suppress overtime evidence.
      exempt = work_profile&.confirmed? == true && work_profile.exempt? == true

      allocations_by_ww = {}
      midweek_change_by_ww = {}
      effective_row_by_ww = {}
      earliest_ww_effective_on = policy_earliest_workweek_effective_on(company.id)
      touched_workweeks.each do |ww_start|
        ww_rows = (ww_start..(ww_start + 6.days)).each_with_object([]) do |d, acc|
          row = workweek_for.call(d)[:row]
          next if row.nil? && earliest_ww_effective_on && d < earliest_ww_effective_on

          acc << row
        end
        first_ww_row = ww_rows.first
        effective_row_by_ww[ww_start] = first_ww_row
        first_thresholds = CompanyWorkweek.overtime_thresholds_for(first_ww_row)
        ww_midweek_change = ww_rows.map { |r| r&.starts_on_weekday || 0 }.uniq.size > 1 ||
          ww_rows.any? { |r| CompanyWorkweek.overtime_thresholds_for(r) != first_thresholds }
        midweek_change_by_ww[ww_start] = ww_midweek_change

        if ww_midweek_change
          allocations_by_ww[ww_start] = {
            days: {},
            worked_seconds: reported_by_workweek[ww_start].round,
            regular_seconds: nil,
            overtime_seconds: nil,
            daily_overtime_seconds: nil,
            weekly_overtime_seconds: nil,
            exact_overtime: false,
            exact_overtime_seconds: 0r
          }
        else
          ww_weekly_threshold_r = first_thresholds[:weekly_overtime_threshold_hours].to_r * 3600
          ww_daily_threshold_r = first_thresholds[:daily_overtime_threshold_hours] ? (first_thresholds[:daily_overtime_threshold_hours].to_r * 3600) : nil
          day_entries = day_exact_by_ww[ww_start].keys.sort.map do |work_date|
            {
              work_date: work_date,
              exact_seconds: day_exact_by_ww[ww_start][work_date],
              reported_seconds: day_reported_by_ww[ww_start][work_date]
            }
          end
          allocations_by_ww[ww_start] = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
            day_entries: day_entries,
            weekly_threshold_seconds: ww_weekly_threshold_r,
            daily_threshold_seconds: ww_daily_threshold_r,
            exempt: exempt
          )
        end
      end

      starting_workweek = effective[:workweek_started_on]
      governing_ww = touched_workweeks.max_by do |ww_start|
        exact_ot = allocations_by_ww.fetch(ww_start)[:exact_overtime_seconds]
        [ exact_ot, ww_start == starting_workweek ? 1 : 0 ]
      end || starting_workweek

      governing_ww_row = effective_row_by_ww[governing_ww] || workweek_for.call(governing_ww)[:row]
      governing_ww_midweek_change = midweek_change_by_ww.fetch(governing_ww, false)
      any_midweek_change = midweek_change_by_ww.values.any?
      governing_thresholds = CompanyWorkweek.overtime_thresholds_for(governing_ww_row)

      weekly_threshold = if exempt || governing_ww_midweek_change
        nil
      else
        (governing_thresholds[:weekly_overtime_threshold_hours].to_r * 3600).round
      end
      daily_threshold = if exempt || governing_ww_midweek_change || governing_thresholds[:daily_overtime_threshold_hours].nil?
        nil
      else
        (governing_thresholds[:daily_overtime_threshold_hours].to_r * 3600).round
      end

      workweek_breakdown = touched_workweeks.each_with_object({}) do |ww_start, breakdown|
        alloc = allocations_by_ww.fetch(ww_start)
        entry = {
          "worked_seconds" => reported_by_workweek[ww_start].round,
          "overtime_seconds" => alloc[:overtime_seconds],
          "daily_overtime_seconds" => alloc[:daily_overtime_seconds],
          "weekly_overtime_seconds" => alloc[:weekly_overtime_seconds]
        }
        entry["unconfirmed_workweek"] = true if midweek_change_by_ww[ww_start]
        breakdown[ww_start.iso8601] = entry
      end
      governing_totals = workweek_breakdown.fetch(governing_ww.iso8601, {})

      workweek_row = workweek_for.call(effective[:clock_in_work_date])[:row]
      effective_confirmation_status = if any_midweek_change
        "needs_confirmation"
      else
        workweek_row&.confirmation_status || "needs_confirmation"
      end
      unconfirmed_workweek = effective_confirmation_status != "confirmed"

      own_policy_dates = (shift_dates + [ effective[:clock_in_work_date] ] + touched_workweeks).uniq
      policy_dates = (own_policy_dates + contributing_dates).uniq
      if any_midweek_change
        touched_workweeks.each do |ww_start|
          if midweek_change_by_ww[ww_start]
            week_dates = (ww_start..(ww_start + 6.days)).to_a
            own_policy_dates.concat(week_dates)
            policy_dates.concat(week_dates)
          end
        end
        own_policy_dates.uniq!
        policy_dates.uniq!
      end
      own_policy_dates.sort!
      policy_dates.sort!

      # Keep default-threshold workweek_policy_inputs byte-identical to pre-threshold
      # fingerprints so existing approved review decisions do not invalidate on deploy.
      policy_tuple = lambda do |date|
        entry = workweek_for.call(date)
        row = entry[:row]
        tuple = [
          date.iso8601,
          entry[:started_on].iso8601,
          row&.id,
          row&.starts_on_weekday || 0,
          row&.confirmation_status || "needs_confirmation"
        ]
        if (custom_thresholds = CompanyWorkweek.overtime_thresholds_evidence(row))
          tuple << custom_thresholds["weekly_overtime_threshold_hours"]
          tuple << custom_thresholds["daily_overtime_threshold_hours"]
        end
        tuple
      end
      workweek_policy_inputs = policy_dates.map(&policy_tuple)
      # Policy rows for the shift's own dates, plus any neighbor dates the
      # caller decides are material (see build_material_snapshot).
      own_policy_inputs_for = lambda do |extra_dates|
        (own_policy_dates + extra_dates).uniq.sort.map(&policy_tuple)
      end
      # Workweeks where overtime is active, or where it cannot be proven isolated
      # because the rules changed midweek. Neighbors in other workweeks the shift
      # touches cannot change this shift's overtime.
      overtime_active_workweeks = touched_workweeks.select do |ww_start|
        midweek_change_by_ww[ww_start] || (!exempt && allocations_by_ww.fetch(ww_start)[:exact_overtime])
      end.to_set
      workweek_overtime_crossed = touched_workweeks.sort.map do |ww_start|
        [ ww_start.iso8601, !exempt && !midweek_change_by_ww[ww_start] && allocations_by_ww.fetch(ww_start)[:exact_overtime] ]
      end

      workweek_payload = {
        "starts_on_weekday" => governing_ww_row&.starts_on_weekday || 0,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "confirmation_status" => effective_confirmation_status,
        "workweek_started_on" => governing_ww.iso8601,
        "weekly_overtime_threshold_hours" => governing_ww_midweek_change ? nil : governing_thresholds[:weekly_overtime_threshold_hours].to_f,
        "daily_overtime_threshold_hours" => governing_ww_midweek_change ? nil : governing_thresholds[:daily_overtime_threshold_hours]&.to_f
      }
      workweek_payload["unconfirmed_workweek"] = true if unconfirmed_workweek

      {
        weekly_worked_seconds: governing_totals.fetch("worked_seconds", 0),
        weekly_overtime_threshold_seconds: weekly_threshold,
        daily_overtime_threshold_seconds: daily_threshold,
        weekly_overtime_seconds: governing_totals.fetch("overtime_seconds", 0),
        daily_overtime_seconds: governing_totals.fetch("daily_overtime_seconds", 0),
        overtime_flagged: workweek_overtime_crossed.any?(&:last),
        midweek_workweek_change: any_midweek_change,
        unconfirmed_workweek: unconfirmed_workweek,
        workweek_breakdown: workweek_breakdown,
        touched_workweeks: touched_workweeks,
        rationals_by_workweek: touched_workweeks.each_with_object({}) { |ww, acc| acc[ww.iso8601] = rationals_by_workweek[ww] },
        workweek_policy_inputs: workweek_policy_inputs,
        own_policy_inputs_for: own_policy_inputs_for,
        overtime_active_workweeks: overtime_active_workweeks,
        contributing_dates_by_shift_id: contributing_dates_by_shift_id,
        workweek_overtime_crossed: workweek_overtime_crossed,
        workweek: workweek_payload,
        work_profile: work_profile ? {
          "pay_basis" => work_profile.pay_basis,
          "overtime_status" => work_profile.overtime_status,
          "confirmation_status" => work_profile.confirmation_status,
          "standard_weekly_hours" => work_profile.standard_weekly_hours&.to_f
        } : {
          "pay_basis" => nil,
          "overtime_status" => "needs_review",
          "confirmation_status" => "needs_confirmation",
          "standard_weekly_hours" => nil
        }
      }
    end

    def normalize_unpaid_meal_intervals!(raw)
      return nil if raw.nil?

      unless raw.is_a?(Array) && raw.length <= MAX_UNPAID_MEAL_INTERVALS
        raise ValidationError.new(
          "invalid_meal_intervals",
          "unpaid_meal_intervals must be a list of at most #{MAX_UNPAID_MEAL_INTERVALS} intervals."
        )
      end

      raw.map do |entry|
        entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
        unless entry.is_a?(Hash)
          raise ValidationError.new("invalid_meal_intervals", "Each meal interval needs started_at, ended_at, source_break_id and relief_basis.")
        end

        entry = entry.stringify_keys
        started_at = parse_required_timestamp!(entry["started_at"], code: "invalid_meal_intervals", message: "Each meal interval needs a valid ISO-8601 started_at.")
        ended_at = parse_required_timestamp!(entry["ended_at"], code: "invalid_meal_intervals", message: "Each meal interval needs a valid ISO-8601 ended_at.")
        source_break_id = parse_required_positive_id(entry["source_break_id"], code: "invalid_meal_intervals", message: "Each meal interval needs the source_break_id of the long break it corrects.")
        relief_basis = entry["relief_basis"].is_a?(String) ? entry["relief_basis"].strip : ""
        unless MEAL_RELIEF_BASES.include?(relief_basis)
          raise ValidationError.new("invalid_meal_intervals", "relief_basis must be one of: #{MEAL_RELIEF_BASES.join(', ')}.")
        end
        unless ended_at > started_at
          raise ValidationError.new("invalid_meal_intervals", "Each meal interval must end after it starts.")
        end

        MealInterval.build(started_at: started_at, ended_at: ended_at, source_break_id: source_break_id, relief_basis: relief_basis)
      end.sort_by { |interval| [ interval.started_at, interval.ended_at, interval.source_break_id ] }
    end

    # Spec 8.13: an interval corrects a completed, flagged long break of this shift, sits inside that
    # break and the corrected shift, meets its recorded minimum unrounded, and overlaps no other meal.
    def validate_unpaid_meal_intervals!(meal_intervals, breaks:, exceptions:, in_at:, out_at:)
      return if meal_intervals.empty?

      breaks_by_id = breaks.index_by(&:id)
      reviews_by_break_id = long_break_reviews_by_break_id(exceptions)
      recorded_meals = breaks.select { |brk| brk.completed? && brk.qualifying_unpaid_meal? && brk.started_at && brk.ended_at }

      meal_intervals.each_with_index do |interval, index|
        details = {
          "source_break_id" => interval.source_break_id.to_s,
          "started_at" => MealInterval.format_utc(interval.started_at),
          "ended_at" => MealInterval.format_utc(interval.ended_at)
        }
        brk = breaks_by_id[interval.source_break_id]
        unless brk&.completed? && brk.started_at && brk.ended_at && !brk.qualifying_unpaid_meal?
          raise ValidationError.new(
            "meal_interval_source_invalid",
            "A meal interval must name a completed break of this shift that isn't already an unpaid meal.",
            details: details
          )
        end

        reviews = reviews_by_break_id[brk.id.to_s] || []
        if reviews.empty?
          raise ValidationError.new(
            "meal_interval_review_required",
            "Only a break flagged for long-break review can be corrected with a real meal interval.",
            details: details
          )
        end
        if interval.started_at < brk.started_at || interval.ended_at > brk.ended_at
          raise ValidationError.new(
            "meal_interval_outside_break",
            "The real meal must fall inside the recorded break.",
            details: details
          )
        end
        if interval.started_at < in_at || interval.ended_at > out_at
          raise ValidationError.new(
            "meal_interval_outside_shift",
            "The real meal must fall inside the corrected shift.",
            details: details
          )
        end
        if interval.duration_seconds < brk.minimum_unpaid_meal_seconds
          raise ValidationError.new(
            "meal_interval_too_short",
            "A meal under #{brk.minimum_unpaid_meal_seconds / 60} minutes stays paid, so it can't be deducted.",
            details: details.merge("duration_seconds" => interval.duration_seconds, "minimum_unpaid_meal_seconds" => brk.minimum_unpaid_meal_seconds)
          )
        end
        previous = index.positive? ? meal_intervals[index - 1] : nil
        overlaps_meal = recorded_meals.any? { |meal| interval.started_at < meal.ended_at && meal.started_at < interval.ended_at }
        if overlaps_meal || (previous && interval.started_at < previous.ended_at)
          raise ValidationError.new(
            "meal_interval_overlap",
            "Real meal intervals can't overlap each other or a recorded unpaid meal.",
            details: details
          )
        end
        if interval.relief_basis == "worker_answer_at_kiosk" && reviews.none? { |exc| exc.metadata.to_h["worker_said_relieved"] == true }
          raise ValidationError.new(
            "meal_interval_relief_basis_invalid",
            "The worker didn't say they did no work during this break. Confirm the meal with the worker instead.",
            details: details
          )
        end
      end
    end

    def normalize_worked_meal_break_ids!(raw)
      return nil if raw.nil?
      unless raw.is_a?(Array) && raw.size <= 20
        raise ValidationError.new("invalid_worked_meal_break_ids", "Send the lunches marked worked as a list of break IDs.")
      end

      raw.map do |value|
        id = Integer(value.to_s, 10, exception: false)
        raise ValidationError.new("invalid_worked_meal_break_ids", "Each lunch marked worked must be a break ID.") unless id&.positive? && id <= 2**63 - 1

        id
      end.uniq.sort
    end

    # W-B: a lunch marked worked is a completed, unpaid (qualifying) meal of
    # this shift, inside the corrected shift, and not also the source of a
    # real meal interval.
    def validate_worked_meal_break_ids!(ids, breaks:, meal_intervals:, in_at:, out_at:)
      return if ids.empty?

      by_id = breaks.index_by(&:id)
      interval_sources = meal_intervals.map(&:source_break_id)
      ids.each do |id|
        brk = by_id[id]
        details = { "break_id" => id.to_s }
        unless brk&.completed? && brk.unpaid_meal? && brk.qualifying_unpaid_meal? && !brk.paid? && brk.started_at && brk.ended_at
          raise ValidationError.new("worked_meal_break_invalid",
            "Only a finished unpaid lunch of this shift can be marked paid.", details: details)
        end
        if brk.started_at < in_at || brk.ended_at > out_at
          raise ValidationError.new("worked_meal_break_outside_shift",
            "The lunch marked paid must fall inside the corrected shift.", details: details)
        end
        if interval_sources.include?(id)
          raise ValidationError.new("worked_meal_break_invalid",
            "A lunch can't be both marked paid and replaced by a real meal interval.", details: details)
        end
      end
    end

    def normalize_kept_paid_break_ids!(raw)
      return nil if raw.nil?
      unless raw.is_a?(Array) && raw.size <= 20
        raise ValidationError.new("invalid_kept_paid_break_ids", "Send the breaks kept paid as a list of break IDs.")
      end

      raw.map do |value|
        id = Integer(value.to_s, 10, exception: false)
        raise ValidationError.new("invalid_kept_paid_break_ids", "Each break kept paid must be a break ID.") unless id&.positive? && id <= 2**63 - 1

        id
      end.uniq.sort
    end

    # The "Keep this break paid" answers this correction records: only a
    # flagged long break of this shift, never one that also gets a real lunch
    # time in the same correction. Left out, the answers that still stand
    # carry forward (standing_kept_paid_answers, which also turns an old
    # correction's one-break answer into an explicit one, dated when that
    # correction was saved); a break that now has a real lunch time drops
    # out. Sent, an answer that still stands keeps when it was first given;
    # a new one, or one given again after a newer flag, is given now.
    def resolve_kept_paid_breaks!(requested_ids, company:, shift:, latest_correction:, sources:, exceptions:, meal_intervals:, now:)
      flagged = sources.map { |row| row["source_break_id"].to_i }
      with_lunch = meal_intervals.map(&:source_break_id)
      standing = if sources.any? && latest_correction
        self.class.standing_kept_paid_answers(
          long_break_review_payload(company: company, shift: shift, latest_correction: latest_correction,
            sources: sources, exceptions: exceptions)
        )
      else
        {}
      end

      if requested_ids.nil?
        return standing
          .select { |id, _at| flagged.include?(id.to_i) && !with_lunch.include?(id.to_i) }
          .map { |id, at| { "break_id" => id.to_s, "answered_at" => at } }
          .sort_by { |row| row["break_id"].to_i }
      end

      requested_ids.map do |id|
        details = { "break_id" => id.to_s }
        unless flagged.include?(id)
          raise ValidationError.new("kept_paid_break_invalid",
            "Only a flagged long break of this shift can be kept paid.", details: details)
        end
        if with_lunch.include?(id)
          raise ValidationError.new("kept_paid_break_invalid",
            "A break can't both get a real lunch time and be kept paid. Choose one.", details: details)
        end

        { "break_id" => id.to_s,
          "answered_at" => standing[id.to_s] || self.class.format_precise_iso8601(now, PayrollBusinessClock::TIME_ZONE) }
      end
    end

    # Every correction on a shift with a flagged long break records its
    # answers, even none, so the rule can tell it from one saved before.
    def kept_paid_correction_metadata(kept_paid, carried_forward:, flagged:)
      return {} if !flagged && kept_paid.empty?

      {
        "kept_paid_break_ids" => kept_paid.map { |row| row["break_id"] },
        "kept_paid_break_answered_at" => kept_paid.to_h { |row| [ row["break_id"], row["answered_at"] ] },
        "kept_paid_break_ids_source" => carried_forward ? "carried_forward" : "request"
      }
    end

    def worked_meal_correction_metadata(ids, carried_forward:, latest_correction:)
      return {} if ids.empty? && (carried_forward || self.class.worked_meal_break_ids_from(latest_correction).empty?)

      { "worked_meal_break_ids" => ids.map(&:to_s), "worked_meal_break_ids_source" => carried_forward ? "carried_forward" : "request" }
    end

    def long_break_reviews_by_break_id(exceptions)
      exceptions
        .select { |exc| exc.exception_type == LONG_BREAK_REVIEW_TYPE }
        .group_by { |exc| exc.metadata.to_h["break_id"].to_s }
    end

    # Recorded seconds of the breaks these intervals replace: they stop counting as breaks at all.
    def replaced_break_seconds(breaks:, meal_intervals:)
      durations = breaks.to_h { |brk| [ brk.id, brk.duration_seconds.to_i ] }
      meal_intervals.map(&:source_break_id).uniq.sum { |id| durations.fetch(id, 0) }
    end

    # Paid break seconds before any replaced break is taken out. Each interval correction stores it,
    # so every later revision subtracts its own replaced breaks from the same base: a carried-forward
    # revision keeps its paid total, and a swapped or dropped break never adds back more than an
    # earlier revision actually deducted (a clamped or overridden total stays clamped).
    def paid_break_base_seconds(shift:, latest_correction:, breaks:)
      return shift.paid_break_seconds unless latest_correction

      stored = latest_correction.metadata.to_h["paid_break_base_seconds"]
      return stored if stored.is_a?(Integer)

      prior_intervals = self.class.meal_intervals_from(latest_correction)
      latest_correction.corrected_paid_break_seconds + replaced_break_seconds(breaks: breaks, meal_intervals: prior_intervals)
    end

    def meal_interval_correction_metadata(meal_intervals, carried_forward:, cleared:, paid_break_base:)
      if cleared
        { "unpaid_meal_intervals_source" => "cleared" }
      elsif meal_intervals.any?
        {
          "unpaid_meal_intervals_source" => carried_forward ? "carried_forward" : "request",
          "paid_break_base_seconds" => paid_break_base
        }
      else
        {}
      end
    end

    # The long breaks a manager can fix with a real meal interval, for the ShiftReview correction form.
    # The unpaid lunches a reviewer can mark paid in one tap (W-B), with any
    # worker "I worked during lunch" report on each and whether a correction
    # already marked it worked (the report then reads as resolved).
    def lunch_paid_sources(breaks:, exceptions:, effective_proxy:)
      reports = exceptions.select { |exc| exc.exception_type == TimekeepingShiftException::MEAL_INTERRUPTION_REPORT }
        .index_by { |exc| exc.metadata.to_h["break_id"].to_s }
      worked = effective_proxy.worked_meal_break_ids
      breaks.filter_map do |brk|
        next unless brk.completed? && brk.unpaid_meal? && brk.qualifying_unpaid_meal? && !brk.paid? && brk.started_at && brk.ended_at

        report = reports[brk.id.to_s]
        marked = worked.include?(brk.id)
        {
          "break_id" => brk.id.to_s,
          "label" => brk.break_type_label.presence || "Lunch",
          "started_at" => self.class.format_precise_iso8601(brk.started_at, brk.timezone),
          "ended_at" => self.class.format_precise_iso8601(brk.ended_at, brk.timezone),
          "duration_seconds" => brk.duration_seconds,
          "meal_relief_source" => brk.meal_relief_source || (brk.fully_relieved ? "worker" : nil),
          "marked_paid" => marked,
          "worker_report" => report && {
            "id" => report.id.to_s,
            "recorded_at" => self.class.format_precise_iso8601(report.recorded_at, report.timezone),
            "capture_channel" => report.capture_channel,
            "status" => marked ? "resolved_paid" : "waiting"
          }
        }
      end
    end

    # Approving needs a real clock-out on a shift the system closed, and every
    # flagged long break settled (ShiftReview.unsettled_long_break_ids). It
    # refuses before anything is written, and changes no hours or punch.
    def refuse_unsettled_approval!(company:, shift:, latest_correction:, breaks:, exceptions:)
      if latest_correction.nil? && (closure = TimekeepingShiftAutoClosure.find_by(company_id: company.id, shift_id: shift.id))
        hours = (closure.threshold_seconds / 3600.0).round(2).to_s.delete_suffix(".0")
        raise ConflictError.new(
          "uncorrected_auto_closure",
          "Nobody clocked this shift out, so the system closed it at the #{hours}-hour mark. " \
          "Open the shift, enter the real clock-out time, then approve it."
        )
      end

      sources = long_break_correction_sources(breaks: breaks, exceptions: exceptions)
      return if sources.empty?

      unsettled = self.class.unsettled_long_break_ids(
        long_break_review_payload(company: company, shift: shift, latest_correction: latest_correction,
          sources: sources, exceptions: exceptions)
      )
      return if unsettled.empty?

      message = if unsettled.length == 1
        "This shift has a long break nobody has settled. Open the shift and either enter the real lunch time " \
          "or choose Keep this break paid, then approve it."
      else
        "This shift has #{unsettled.length} long breaks nobody has settled. Open the shift and, for each one, " \
          "enter the real lunch time or keep it paid, then approve it."
      end
      raise ConflictError.new("unsettled_long_break", message, details: { "unsettled_break_ids" => unsettled })
    end

    # The part of a shift's review payload the long-break rule reads, built
    # from the records (ShiftReview.unsettled_long_break_ids and
    # standing_kept_paid_answers read the page's payload the same way).
    def long_break_review_payload(company:, shift:, latest_correction:, sources:, exceptions:)
      corrections = shift.corrections.where(company_id: company.id).order(:revision_number, :id).to_a
      {
        "long_break_corrections" => sources,
        "corrections" => corrections.map do |correction|
          {
            "revision_number" => correction.revision_number,
            "worked_meal_break_ids" => self.class.worked_meal_break_ids_from(correction).map(&:to_s),
            "kept_paid_breaks" => self.class.kept_paid_breaks_payload(correction),
            "recorded_at" => self.class.format_precise_iso8601(correction.recorded_at, correction.timezone)
          }
        end,
        "effective" => { "unpaid_meal_intervals" => serialize_meal_intervals(self.class.meal_intervals_from(latest_correction)) },
        "exceptions" => exceptions.map { |exc| { "id" => exc.id.to_s, "recorded_at" => self.class.format_precise_iso8601(exc.recorded_at, exc.timezone) } }
      }
    end

    def long_break_correction_sources(breaks:, exceptions:)
      reviews_by_break_id = long_break_reviews_by_break_id(exceptions)
      breaks.filter_map do |brk|
        reviews = reviews_by_break_id[brk.id.to_s]
        next if reviews.blank?
        next unless brk.completed? && brk.started_at && brk.ended_at && !brk.qualifying_unpaid_meal?

        {
          "source_break_id" => brk.id.to_s,
          "exception_ids" => reviews.map { |exc| exc.id.to_s },
          "break_type" => brk.break_type,
          "started_at" => self.class.format_precise_iso8601(brk.started_at, brk.timezone),
          "ended_at" => self.class.format_precise_iso8601(brk.ended_at, brk.timezone),
          "duration_seconds" => brk.duration_seconds,
          "worker_said_relieved" => reviews.any? { |exc| exc.metadata.to_h["worker_said_relieved"] == true }
        }
      end
    end

    def serialize_meal_intervals(meal_intervals)
      meal_intervals.map(&:as_stored)
    end

    def resolve_calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      workweek = CompanyWorkweek.for_date(company_id, work_date)
      start_weekday = workweek&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: workweek_started_on
      }
    end

    def build_fingerprint(action:, company_id:, clock_subject_id:, shift_id:, actor_user_id:, params:)
      canonical = JSON.generate(
        action: action,
        company_id: company_id,
        clock_subject_id: clock_subject_id,
        shift_id: shift_id,
        actor_user_id: actor_user_id,
        params: params
      )
      Digest::SHA256.hexdigest(canonical)
    end

    def normalize_action_key!(raw)
      key = raw.is_a?(String) ? raw.strip : ""
      unless key.match?(Timekeeping::PhoneClock::ACTION_KEY_PATTERN)
        raise ValidationError.new("invalid_action_key", "Supply a valid action_key or Idempotency-Key.")
      end

      key
    end

    def normalize_revision_token!(raw)
      token = raw.is_a?(String) ? raw.strip : ""
      if token.empty? || token.length > 160
        raise ValidationError.new(
          "invalid_expected_revision",
          "Supply expected_revision_token from the current shift source_revision."
        )
      end

      token
    end

    def normalize_review_status!(raw)
      value = raw.to_s.strip
      unless TimekeepingShiftReviewDecision::MANUAL_REVIEW_STATUSES.include?(value)
        raise ValidationError.new(
          "invalid_review_status",
          "review_status must be one of: #{TimekeepingShiftReviewDecision::MANUAL_REVIEW_STATUSES.join(', ')}."
        )
      end

      value
    end

    def normalize_optional_ot_status!(raw)
      return nil if raw.nil? || raw.to_s.strip.empty?

      value = raw.to_s.strip
      unless TimekeepingShiftReviewDecision::OVERTIME_AUTHORIZATION_STATUSES.include?(value)
        raise ValidationError.new(
          "invalid_overtime_authorization_status",
          "overtime_authorization_status must be one of: #{TimekeepingShiftReviewDecision::OVERTIME_AUTHORIZATION_STATUSES.join(', ')}."
        )
      end

      value
    end

    def normalize_required_text!(raw, code:, message:)
      text = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new(code, message) if text.empty? || text.length > MAX_REASON_LENGTH

      text
    end

    def normalize_decision_reason!(raw, review_status:, overtime_authorization_status:, required:)
      if !raw.nil? && !raw.is_a?(String)
        raise ValidationError.new("invalid_reason", "Decision reason must be text (#{MAX_REASON_LENGTH} characters or fewer).")
      end

      text = raw.is_a?(String) ? raw.strip : ""
      if text.empty?
        if required
          raise ValidationError.new(
            "invalid_reason",
            decision_reason_required_message(
              review_status: review_status,
              overtime_authorization_status: overtime_authorization_status
            )
          )
        end

        return nil
      end

      if text.length > MAX_REASON_LENGTH
        raise ValidationError.new(
          "invalid_reason",
          "Decision reason must be #{MAX_REASON_LENGTH} characters or fewer."
        )
      end

      text
    end

    def decision_reason_required_message(review_status:, overtime_authorization_status:)
      return "Provide a reason for Needs correction so the worker and payroll team know what to fix." if review_status == "needs_correction"
      return "Provide a reason when denying a shift so the audit record shows why." if review_status == "denied"
      return "Provide a reason when denying overtime authorization so the audit record shows why." if overtime_authorization_status == "denied_unauthorized"

      "Provide a reason for this review decision."
    end

    def parse_required_positive_id(raw, code:, message:)
      text = raw.to_s.strip
      unless text.match?(Timekeeping::PhoneClock::POSITIVE_ID_PATTERN)
        raise ValidationError.new(code, message)
      end

      id = text.to_i
      raise ValidationError.new(code, message) if id > (2**63 - 1)

      id
    end

    def parse_optional_positive_id(raw, code:, message:)
      return nil if raw.nil? || raw.to_s.strip.empty?

      parse_required_positive_id(raw, code: code, message: message)
    end

    def parse_non_negative_int!(raw, code:, message:)
      if raw.is_a?(Integer) && raw >= 0
        raw
      elsif raw.is_a?(String) && raw.strip.match?(/\A\d+\z/)
        raw.strip.to_i
      else
        raise ValidationError.new(code, message)
      end
    end

    def parse_optional_non_negative_int!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      parse_non_negative_int!(raw, code: code, message: message)
    end

    def parse_required_timestamp!(raw, code:, message:)
      raise ValidationError.new(code, message) unless raw.is_a?(String) && raw.strip.present?

      Time.iso8601(raw.strip).utc.floor(6)
    rescue ArgumentError
      raise ValidationError.new(code, message)
    end

    # Only the words: Rails' own cast reads "no" and "off" as true or false by its own list.
    def parse_optional_flag(raw, code:, message:)
      case raw.to_s.strip.downcase
      when "", "false", "0" then false
      when "true", "1" then true
      else raise ValidationError.new(code, message)
      end
    end

    def parse_optional_date(raw, code:, message:)
      return nil if raw.nil? || raw.to_s.strip.empty?

      Date.iso8601(raw.to_s.strip)
    rescue ArgumentError
      raise ValidationError.new(code, message)
    end
  end
end
