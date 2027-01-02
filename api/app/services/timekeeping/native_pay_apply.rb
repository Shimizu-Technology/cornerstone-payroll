# frozen_string_literal: true

require "digest"

module Timekeeping
  # Applies reviewed native time ("Payroll time") to a payable run (p2.11).
  #
  # Only a company with the phone clock on and an active, dated
  # NativeTimePayAuthorization covering every date of the pay period can apply:
  # a demo, or an active real company running live payroll that has opted in
  # with Cutoff notices (Timekeeping::RealCompanyRollout) and whose period
  # ownership fence, where one is recorded, is native_active. Everyone else
  # keeps Payroll time preview-only and every other hours source on its
  # existing path.
  #
  # The apply re-reads the Native Hours Preview under the payroll locks and
  # writes only when its manifest digest still matches the one the operator
  # reviewed. Hours go through HoursSources::Write, so a run already holding
  # hours from another source gets the existing keep-or-replace choice, and
  # Payroll time hours can only be changed by applying Payroll time again.
  # Each paid day keeps a PayrollTimeAllocation pointing at its exact native
  # DailyTimeRecord revision, which PayrollSourceFreshness (p2.10) then binds
  # to approval and commit.
  #
  # Lock order: Organization (FOR SHARE) -> Company (FOR UPDATE) ->
  # module switches (FOR SHARE, sorted; then a real company's cutoff switch)
  # -> ownership fence, else active external sources (FOR SHARE) ->
  # PayPeriod (FOR UPDATE) ->
  # authorization (FOR SHARE) -> the preview's Employee, User and clock
  # subject locks -> PayrollItem (FOR UPDATE).
  class NativePayApply
    SOURCE_KEY = "payroll_time"
    TIMEKEEPING_SOURCE = "native_time"
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    LOCK_KEYS = (ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS + [ SWITCH_KEY ]).freeze
    FENCE_NATIVE_STATE = "native_active"
    OPEN_STATUSES = %w[draft calculated].freeze
    IDEMPOTENCY_KEY_PATTERN = /\A[A-Za-z0-9_.:-]{8,128}\z/
    DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
    REPLACEMENT_HOLD = "These hours came from Payroll time. Apply Payroll time again to change them, " \
      "or remove the worker from this run."
    RECALCULATE_REASON = "Payroll time was applied. Recalculate payroll before approval."

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_entity, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    Result = Data.define(:application, :replayed)

    # Read-only: whether this company may apply Payroll time to this run.
    # Display only; apply! checks everything again under its locks.
    def self.availability(pay_period)
      company = pay_period.company
      return { "enabled" => false, "reason" => "phone_clock_off" } unless company_eligible?(company) &&
        ModuleSwitch.on?(company, SWITCH_KEY)

      authorization = NativeTimePayAuthorization.covering(company.id, pay_period.start_date, pay_period.end_date)
      return { "enabled" => false, "reason" => "not_authorized_for_period" } unless authorization

      run_problem = fence_problem(company, pay_period: pay_period) || run_problem(pay_period)
      latest = NativeTimePayApplication.where(pay_period_id: pay_period.id).order(:id).last
      {
        "enabled" => run_problem.nil?,
        "reason" => run_problem&.first,
        "message" => run_problem&.last,
        "authorization" => {
          "id" => authorization.id,
          "starts_on" => authorization.starts_on.iso8601,
          "ends_on" => authorization.ends_on&.iso8601
        },
        "latest_application" => latest && present(latest)
      }
    end

    # A demo, or an active real company running live payroll that has opted in.
    # Practice copies never: ModuleSwitch keeps their switches off as well.
    def self.company_eligible?(company, activations: nil)
      return false unless company.is_a?(Company) && !company.practice_copy? && company.test_workspace_archived_at.nil?
      return true if company.demo?

      company.active? && company.operating? && Timekeeping::RealCompanyRollout.opted_in?(company, activations: activations)
    end

    # The period ownership fence (p3.16) where it is deployed: native time
    # pays only while the company's fence says native_active. With no fence
    # row yet, a company that still has an active external time source (AIRE
    # before cutover) is refused, and one without (a demo, a native-only
    # client) may pay. The fence counts as not deployed only when its model
    # isn't loaded at all; once it is, any lookup error propagates, so a broken
    # read refuses instead of passing. apply! passes lock: "FOR SHARE" so an
    # ownership or source change waits for the apply, and the apply sees the
    # state it commits under. Given a pay_period or starts_on, ownership is
    # also dated: a native_active fence covers only dates on or after its
    # native_effective_on, never a legacy period or one spanning the boundary.
    def self.fence_problem(company, lock: nil, pay_period: nil, starts_on: nil)
      return unless defined?(::TimekeepingPeriodOwnershipFence)

      scope = ::TimekeepingPeriodOwnershipFence.where(company_id: company.id)
      scope = scope.lock(lock) if lock
      fence = scope.first
      if fence.nil?
        return unless external_source_active?(company, lock: lock)
      elsif fence.state.to_s == FENCE_NATIVE_STATE
        if fence.respond_to?(:native_effective_on) && (pay_period || starts_on)
          effective_on = fence.native_effective_on
          owned = if pay_period
            effective_on && pay_period.start_date >= effective_on && pay_period.end_date >= effective_on
          else
            effective_on && starts_on >= effective_on
          end
          return if owned

          return [ "period_not_native_owned", "This payroll covers dates the external time source still owns, so Payroll time can't be applied." ]
        end
        return
      end

      [ "ownership_fence_not_native", "This company's time ownership isn't on Payroll time, so Payroll time can't be applied." ]
    end

    def self.external_source_active?(company, lock: nil)
      sources = TimeTrackingSource.active.where(company_id: company.id)
      sources = sources.lock(lock) if lock
      sources.exists?
    end

    def self.run_problem(pay_period)
      if pay_period.committed?
        [ "payroll_committed", "This payroll is committed. Payroll time can no longer be applied to it." ]
      elsif pay_period.approved?
        [ "payroll_approved", "Unapprove this payroll before applying Payroll time." ]
      elsif !pay_period.status.in?(OPEN_STATUSES) || !pay_period.can_edit? || pay_period.voided? ||
          pay_period.correction_run? || pay_period.correction_status.present? || pay_period.parallel_run? ||
          pay_period.test_workspace_role.present? || pay_period.supplemental?
        [ "run_not_eligible", "Payroll time can be applied only to an open regular or final payroll." ]
      elsif !(pay_period.regular_cycle? && (pay_period.regular_run? || final_run?(pay_period)))
        [ "run_not_eligible", "Payroll time can be applied only to an open regular or final payroll." ]
      end
    end

    def self.final_run?(pay_period)
      pay_period.run_purpose == "final"
    end

    def self.present(application)
      {
        "id" => application.id,
        "manifest_digest" => application.manifest_digest,
        "source_digest" => application.source_digest,
        "employee_count" => application.employee_count,
        "day_count" => application.day_count,
        "applied_at" => application.applied_at.iso8601,
        "applied_by_name" => application.applied_by&.name,
        "lines" => application.lines.map do |line|
          line.slice("employee_id", "employee_name", "outcome", "regular_hours", "overtime_hours", "pay_rate",
            "previous_source", "day_count")
        end
      }
    end

    # The paycheck is priced by wage rate bucket when the preview priced the
    # time by work category (even if all of it landed on one rate, such as a
    # secondary rate) or at more than one wage rate. The preview and apply
    # share this rule through the preview's rate_source. A contractor is
    # always priced by bucket, so the paycheck keeps the preview's exact
    # cents (ContractorPayrollCalculator honors them like the hourly one). The
    # old clock's hours in a split workweek aren't on this paycheck, so their
    # rates need no bucket, but when they set a weighted rate its exact cents do.
    def self.rate_bucket_pay?(pay_preview)
      all_segments = Array(pay_preview.to_h["rate_segments"])
      segments = all_segments.reject { |segment| segment["old_clock"] }
      return false if segments.empty? || segments.any? { |segment| segment["employee_wage_rate_id"].nil? }

      pay_preview["pay_basis"] == "contractor" || pay_preview["rate_source"] == "work_category" ||
        segments.map { |segment| segment["employee_wage_rate_id"] }.uniq.many? ||
        (segments.size < all_segments.size && pay_preview["calculation_method"] == Timekeeping::WorkweekRegularRate::WEIGHTED_METHOD)
    end

    # The rate buckets as approval compares them (PayrollSourceFreshness):
    # each rate with its hours and exact pay. A missing or unreadable amount
    # stays distinct from zero, because the calculator prices a bucket that
    # lacks either amount at hours x rate.
    def self.saved_buckets(entries)
      Array(entries).map do |entry|
        amounts = Timekeeping::NativeExactPay::KEYS.map do |key|
          next "missing" unless entry.key?(key)

          value = BigDecimal(entry[key].to_s, exception: false)
          value&.finite? ? value.round(2).to_s("F") : "invalid"
        end
        [ entry["employee_wage_rate_id"].to_i, entry["rate"].to_d.round(2).to_s("F"),
          *entry.values_at("regular_hours", "overtime_hours", "holiday_hours", "pto_hours").map { |value| value.to_d.round(2).to_s("F") },
          *amounts ]
      end.sort
    end

    def initialize(pay_period:, actor:, hours_write:, preview: Timekeeping::NativeHoursWorksheetPreview.new)
      @pay_period = pay_period
      @actor = actor
      @hours_write = hours_write
      @preview = preview
    end

    def apply!(idempotency_key:, expected_manifest_digest:)
      Current.prevent_view_as_side_effects!
      key = idempotency_key.to_s
      expected = expected_manifest_digest.to_s
      unless key.match?(IDEMPOTENCY_KEY_PATTERN)
        raise Error.new("invalid_idempotency_key", "Reload the page and try again.")
      end
      unless expected.match?(DIGEST_PATTERN)
        raise Error.new("invalid_manifest_digest", "Load the Payroll time preview before applying it.")
      end
      fingerprint = Digest::SHA256.hexdigest(JSON.generate([ "native_time_pay_v1", @pay_period.id, expected ]))

      result = nil
      ModuleSwitch.with_open_locks(@pay_period.company, LOCK_KEYS, organization_lock: "FOR SHARE") do |locked|
        company = locked.fetch(:company)
        unless self.class.company_eligible?(company) && locked.fetch(:activations).key?(SWITCH_KEY)
          raise Error.new("module_switched_off", "Payroll time isn't available for this company.", status: :not_found)
        end

        # A real company's cutoff switch, FOR SHARE after the phone clock, so a
        # switch-off waits for this apply.
        Timekeeping::RealCompanyRollout.with_opt_in!(company) do
          result = apply_with_locks!(company: company, key: key, expected: expected, fingerprint: fingerprint)
        end
      end
      result
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("apply_in_progress", "Payroll time was just applied by another request. Reload and review it.",
        status: :conflict)
    end

    private

    # Lock order inside: ownership fence (FOR SHARE) -> PayPeriod (FOR UPDATE).
    def apply_with_locks!(company:, key:, expected:, fingerprint:)
      if (problem = self.class.fence_problem(company, lock: "FOR SHARE", pay_period: @pay_period))
        raise Error.new(problem.first, problem.last, status: :conflict)
      end

      @pay_period.lock!
      existing = NativeTimePayApplication.find_by(pay_period_id: @pay_period.id, idempotency_key: key)
      if existing
        unless ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
          raise Error.new("idempotency_key_reused", "This request was already used for different Payroll time. " \
            "Reload the page and review it again.", status: :conflict)
        end
        return Result.new(application: existing, replayed: true)
      end

      if (problem = self.class.run_problem(@pay_period))
        status = problem.first.in?(%w[payroll_committed payroll_approved]) ? :conflict : :unprocessable_entity
        raise Error.new(problem.first, problem.last, status: status)
      end

      if (waiting = PayrollSubmissions::Raises.import_refusal(@pay_period))
        raise Error.new("raises_waiting", waiting, status: :conflict)
      end

      authorization = NativeTimePayAuthorization.covering(company.id, @pay_period.start_date, @pay_period.end_date,
        lock: "FOR SHARE")
      unless authorization
        raise Error.new("not_authorized_for_period", "Payroll time is not authorized to pay #{period_label}. " \
          "Its hours stay preview-only, and the other hours sources work as usual.", status: :forbidden)
      end

      manifest = @preview.preview(company: company, actor: @actor, pay_period_id: @pay_period.id,
        persist: false, request_method: "POST", action_name: "create")
      current_digest = manifest.dig("manifest", "manifest_digest").to_s
      unless ActiveSupport::SecurityUtils.secure_compare(current_digest, expected)
        raise Error.new("stale_manifest", "Payroll time changed since you reviewed it. Refresh the preview and review it again.",
          status: :conflict, details: { "current_manifest_digest" => current_digest })
      end

      apply_locked!(company: company, authorization: authorization, manifest: manifest,
        key: key, fingerprint: fingerprint)
    end

    def apply_locked!(company:, authorization:, manifest:, key:, fingerprint:)
      employees = Array(manifest["employees"])
      excluded_ids = @pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
      verify_old_clock_final!(manifest, employees, excluded_ids)
      verify_complete_manifest!(manifest, employees, excluded_ids)
      employee_records = Employee.where(company_id: company.id, id: employees.map { |row| row["employee_id"] })
        .preload(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).index_by(&:id)
      revisions_by_employee = Array(manifest.dig("manifest", "daily_time_record_revisions")).group_by { |row| row["employee_id"] }

      # Deterministic lock order, whatever order the manifest lists workers in.
      locked_items = @pay_period.payroll_items.order(:id).lock.index_by(&:employee_id)

      plans = []
      blockers = []
      employees.each do |row|
        employee = employee_records[row["employee_id"]]
        name = row["employee_name"]
        if employee.nil?
          blockers << blocker(row, "employee_not_found", "#{name} is not an employee of this client.")
          next
        end
        if excluded_ids.include?(employee.id)
          plans << { row: row, employee: employee, outcome: "skipped_excluded" }
          next
        end
        item = locked_items[employee.id]
        final_run = self.class.final_run?(@pay_period)
        if final_run && item.nil?
          plans << { row: row, employee: employee, outcome: "skipped_not_on_final_run" }
          next
        end
        # Every reviewed day is complete and adds no time (its shifts were
        # denied or corrected away): nothing to pay, and
        # remove_stale_payroll_time! zeroes any Payroll time hours they held.
        next if no_time_to_pay?(row)
        # A separated worker is paid on their final payroll, not a regular one.
        if !final_run && !employee.active?
          blockers << blocker(row, "employee_inactive", "#{name} is no longer active. Pay their time on a final payroll " \
            "and leave them out of this run.")
          next
        end
        # Time earned on or before the separation date is paid after separation.
        # A later work date needs an authorized rehire first (p3.11, demo only
        # until final pay leaves rehearsal).
        late_dates = post_separation_dates(company, employee, revisions_by_employee[row["employee_id"]])
        if late_dates.any?
          blockers << blocker(row, "post_separation_time", "#{name} has time after the separation date " \
            "(#{late_dates.map { |date| date.strftime('%b %-d') }.join(', ')}). Deny or correct those days in Time review, " \
            "or rehire the worker, before paying it.")
          next
        end
        # Checked before either pricing path, so neither the buckets nor the
        # paycheck totals are dropped when they disagree.
        if (problem = saved_leave_problem(item, name))
          blockers << blocker(row, *problem)
          next
        end
        rate_plan = rate_plan(row, employee, item) if multi_rate?(row)
        problem = row_problem(row, employee, item, rate_plan)
        if problem
          blockers << blocker(row, *problem)
          next
        end
        plans << { row: row, employee: employee, item: item, outcome: "apply",
          revisions: Array(revisions_by_employee[row["employee_id"]]), rate_plan: rate_plan }
      end
      raise Error.new("apply_blocked", blocked_message(blockers), details: { "blockers" => blockers }) if blockers.any?

      verify_not_on_another_run!(plans)

      changed = false
      lines = []
      plans.each do |plan|
        line, line_changed = write_plan!(company, authorization, manifest, plan)
        changed ||= line_changed
        lines << line
      end
      applied_ids = plans.select { |plan| plan[:outcome] == "apply" }.map { |plan| plan[:employee].id }
      lines.concat(remove_stale_payroll_time!(applied_ids).tap { |removed| changed ||= removed.any? })

      latest = NativeTimePayApplication.where(pay_period_id: @pay_period.id).order(:id).last
      current_digest = manifest.dig("manifest", "manifest_digest")
      @pay_period.invalidate_calculation!(reason: RECALCULATE_REASON) if changed && @pay_period.calculated?
      evidence = PayrollSourceFreshness.new(@pay_period.reload).evidence(lock: true)
      verify_old_clock_unchanged!(employees, evidence)
      # Approval refuses Payroll time whose application evidence no longer
      # matches the current time or the authorization it recorded, so a repeat
      # must record a fresh application when anything outside the hours (a
      # break, a roster change, a new authorization) moved. So does pay the
      # paycheck already held but the last application didn't record, such
      # as holiday or PTO hours saved against a rate since then.
      if !changed && latest&.manifest_digest == current_digest && latest.source_digest == evidence.source_digest &&
          latest.native_time_pay_authorization_id == authorization.id && recorded_pay?(latest, lines)
        return Result.new(application: latest, replayed: true)
      end

      paid_lines = lines.select { |line| line["outcome"].in?(%w[applied unchanged]) }
      application = NativeTimePayApplication.create!(
        company_id: company.id,
        pay_period: @pay_period,
        native_time_pay_authorization: authorization,
        idempotency_key: key,
        request_fingerprint: fingerprint,
        manifest_digest: current_digest,
        source_digest: evidence.source_digest,
        payable_revision_digest: evidence.payable_revision_digest,
        employee_count: paid_lines.size,
        day_count: paid_lines.sum { |line| line["day_count"] },
        evidence: {
          "version" => 1,
          # Which source evidence source_digest covers (PayrollSourceFreshness).
          "source_evidence_version" => PayrollSourceFreshness::EVIDENCE_VERSION,
          "manifest_version" => manifest.dig("manifest", "manifest_version"),
          "pay_period_start_date" => @pay_period.start_date.iso8601,
          "pay_period_end_date" => @pay_period.end_date.iso8601,
          "run_purpose" => @pay_period.run_purpose,
          "authorization_starts_on" => authorization.starts_on.iso8601,
          "authorization_ends_on" => authorization.ends_on&.iso8601,
          "boundary_workweek_revisions" => manifest.dig("manifest", "boundary_workweek_revisions"),
          "lines" => lines
        }.merge(old_clock_evidence(employees, lines)),
        applied_by: @actor,
        applied_at: Time.current
      )
      AuditLog.record!(user: @actor, company_id: company.id, organization_id: company.organization_id,
        action: "payroll_time.apply", event_category: "payroll",
        record_type: "NativeTimePayApplication", record_id: application.id,
        metadata: { pay_period_id: @pay_period.id, authorization_id: authorization.id, manifest_digest: current_digest,
          source_digest: evidence.source_digest, employee_count: application.employee_count,
          day_count: application.day_count, run_purpose: @pay_period.run_purpose,
          outcomes: lines.map { |line| line.slice("employee_id", "outcome") } })
      Result.new(application: application, replayed: false)
    end

    # The old clock's final hours decide this run's overtime in the workweek
    # the clock changed in. Until they are final nobody's pay there is known,
    # so the whole apply waits with the one thing to finish first.
    def verify_old_clock_final!(manifest, employees, excluded_ids)
      old_clock = manifest["old_clock_hours"]
      return unless old_clock && old_clock["status"] != "final"
      on_final_run = (@pay_period.payroll_items.pluck(:employee_id).to_set if self.class.final_run?(@pay_period))
      return if employees.all? do |row|
        id = row["employee_id"]
        excluded_ids.include?(id) || (on_final_run && !on_final_run.include?(id)) || old_clock_week(row).nil?
      end

      raise Error.new("old_clock_hours_not_final", old_clock["message"], status: :conflict,
        details: old_clock.slice("reason", "from", "to"))
    end

    # Linking old hours to a past paycheck locks that paycheck, not the company,
    # so it can land between the preview above and the evidence this run is
    # sealed with. The overtime written here would then rest on the older hours.
    def verify_old_clock_unchanged!(employees, evidence)
      sealed = evidence.entries.select { |entry| entry["kind"] == "old_clock_hours" }.to_h { |entry| [ entry["employee_id"], entry["fingerprint"] ] }
      return if sealed.empty?

      changed = employees.any? do |row|
        facts = old_clock_week(row)&.dig("old_clock", "evidence")
        facts && sealed.key?(row["employee_id"]) && sealed[row["employee_id"]] != PayrollSourceFreshness.old_clock_fingerprint(facts)
      end
      return unless changed

      raise Error.new("stale_manifest", "The old clock's hours changed since you reviewed them. Refresh the preview and review it again.",
        status: :conflict)
    end

    def old_clock_week(row)
      Array(row["workweeks"]).find { |week| week["old_clock"] }
    end

    # What each paid worker's overtime in the split workweek was worked out from.
    def old_clock_evidence(employees, lines)
      paid = lines.select { |line| line["outcome"].in?(%w[applied unchanged]) }.to_set { |line| line["employee_id"] }
      weeks = employees.select { |row| paid.include?(row["employee_id"]) }.filter_map do |row|
        week = old_clock_week(row)
        { "employee_id" => row["employee_id"], **week["old_clock"].slice("from", "to", "hours", "evidence") } if week
      end
      weeks.empty? ? {} : { "old_clock_hours" => weeks }
    end

    # The manifest must hold every worker this run pays from native time, and
    # each of their days must already be approved and on the worksheet. A
    # worker left out of the run, or not on a final run, does not block it.
    def verify_complete_manifest!(manifest, employees, excluded_ids)
      if manifest.dig("manifest", "pending_projection_day_count").to_i.positive?
        raise Error.new("projection_pending", "Some approved days are not on the worksheet yet. " \
          "Select Refresh preview, review the hours, then apply.", status: :conflict)
      end

      on_final_run = (@pay_period.payroll_items.pluck(:employee_id).to_set if self.class.final_run?(@pay_period))
      paid_here = ->(employee_id) { !excluded_ids.include?(employee_id) && (on_final_run.nil? || on_final_run.include?(employee_id)) }
      held = Array(manifest.dig("manifest", "held_days")).select { |row| paid_here.call(row["employee_id"]) }
      if held.any?
        names = employees.to_h { |row| [ row["employee_id"], row["employee_name"] ] }
        blockers = held.group_by { |row| row["employee_id"] }.map do |employee_id, days|
          dates = days.map { |day| Date.iso8601(day["work_date"]).strftime("%b %-d") }.join(", ")
          { "employee_id" => employee_id, "employee_name" => names[employee_id], "code" => "unreviewed_time",
            "message" => "#{names[employee_id]} has time that is not approved yet (#{dates}). " \
              "Approve or correct it in Time review first." }
        end
        raise Error.new("apply_blocked", blocked_message(blockers), details: { "blockers" => blockers })
      end

      in_manifest = employees.map { |row| row["employee_id"] }.to_set
      # The shifts the approval evidence tracks that pay time in the period:
      # dated in it, an overnight shift that began the day before, or one a
      # correction moved in. A shift ending at the opening midnight pays none.
      subjects = TimekeepingClockSubject.where(company_id: @pay_period.company_id).where.not(employee_id: nil)
      shifts = PayrollSourceFreshness.shifts_touching_dates(@pay_period.company_id, subjects.select(:id),
        @pay_period.start_date, @pay_period.end_date, with_work_only: true)
      with_time = subjects.where(id: shifts.reorder(nil).select(:clock_subject_id)).distinct.pluck(:employee_id)
      with_projected_time = DailyTimeRecord.current.native_clock
        .where(company_id: @pay_period.company_id, work_date: @pay_period.start_date..@pay_period.end_date)
        .where("actual_worked_hours > 0").distinct.pluck(:employee_id)
      with_time |= with_projected_time
      missing = with_time.reject { |id| in_manifest.include?(id) || !paid_here.call(id) }
      missing -= denied_only_employee_ids(missing - with_projected_time, shifts)
      return if missing.empty?

      count = missing.size
      raise Error.new("outside_review_scope", "Payroll time for #{count} #{count == 1 ? 'worker is' : 'workers are'} " \
        "not in your preview. Ask an admin who reviews every time group to apply it, so nobody is left out.",
        status: :forbidden, details: { "missing_employee_count" => count })
    end

    # Workers whose every shift touching the period was denied by a current
    # decision: that time is settled as unpaid, so they have nothing to pay.
    def denied_only_employee_ids(employee_ids, shifts)
      return [] if employee_ids.empty?

      company = @pay_period.company
      review = Timekeeping::ShiftReview.new
      now = Time.current.floor(6)
      subject_employee_ids = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee_ids)
        .pluck(:id, :employee_id).to_h
      period_shifts = shifts.reorder(nil).where(clock_subject_id: subject_employee_ids.keys).order(:id).to_a
      period_shifts.group_by { |shift| subject_employee_ids.fetch(shift.clock_subject_id) }.filter_map do |employee_id, rows|
        denied = rows.all? do |shift|
          snapshot = review.effective_review_snapshot_for_shift(company: company, shift: shift, now: now)
          shift.completed? && snapshot[:decision_current] && snapshot[:latest_decision]&.review_status == "denied"
        end
        employee_id if denied
      end
    end

    def post_separation_dates(company, employee, revisions)
      return [] unless Timekeeping::FinalPayRehearsal.demo_gate?(company)
      return [] unless employee.status == "terminated" && employee.termination_date

      Array(revisions).map { |rev| Date.iso8601(rev["work_date"]) }.select { |date| date > employee.termination_date }.sort
    end

    def row_problem(row, employee, item, rate_plan = nil)
      name = row["employee_name"]
      hours = row["compensable_hours"].to_h
      pay = row["pay_preview"].to_h
      # docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 7: native clock
      # time and certified hours can't share a paycheck yet. Entries are found
      # by run and employee, so a run with no paycheck yet is caught too.
      if item&.certified_calculated_at.present? ||
          CertifiedPayrollTimeEntry.where(pay_period_id: @pay_period.id, employee_id: employee.id).exists?
        return [ "certified_hours", "#{name} has certified hours on this payroll. Native and certified hours can't be combined yet." ]
      end
      if (week = old_clock_week(row)) && week["incomplete_reason"] == Timekeeping::NativeHoursWorksheetPreview::OLD_CLOCK_UNSETTLED
        return [ "old_clock_hours_unsettled", "#{name}: #{week.dig('old_clock', 'message')} Or leave them out of this run." ]
      end
      unless row.dig("review_disposition", "all_days_approved") && hours["allocation_complete"]
        return [ "incomplete_workweek", "#{name}'s regular and overtime split is not complete. " \
          "#{pay['suppression_reason'] || 'Confirm the workweek and work profile first.'}" ]
      end
      unless pay["supported"]
        return [ pay["rate_profile_status"].presence || "unsupported_pay", "#{name}: #{pay['suppression_reason']}" ]
      end
      multi_rate = !rate_plan.nil?
      rates = Array(pay["rate_segments"]).map { |segment| segment["rate"] }.uniq
      if !multi_rate && (pay["calculation_method"] != "single_rate" || rates.size > 1 || pay["pay_rate"].nil?)
        return [ "unsupported_mixed_rate", "#{name} has more than one pay rate in this period. " \
          "Payroll time pays one verified rate for now. Enter these hours another way." ]
      end
      # Hourly employees, and 1099 contractors paid by the hour: the contractor
      # calculator pays every hour at its rate with no withholding.
      compensation = employee.payroll_compensation_on(@pay_period.end_date)
      pay_basis = compensation.employment_type
      unless (pay_basis == "hourly" || (pay_basis == "contractor" && compensation.contractor_pay_type == "hourly")) &&
          (item.nil? || item.new_record? || item.employment_type == pay_basis)
        return [ "unsupported_pay_basis", "#{name} is not paid hourly in Payroll. Payroll time pays hourly workers " \
          "and hourly contractors only." ]
      end
      # The paycheck takes the period-end pay basis, so it must be the one the
      # worked days were reviewed and priced under (the manifest digest pins it).
      unless pay["pay_basis"] == pay_basis
        return [ "pay_basis_changed", "#{name}'s time was worked as #{pay_basis_label(pay['pay_basis'])} but " \
          "Payroll pays them as #{pay_basis_label(pay_basis)} at the end of this period. Pay this time another way." ]
      end
      if multi_rate
        return rate_plan.problem if rate_plan.problem
      else
        rate = employee.default_payroll_rate_on(@pay_period.end_date).to_d
        unless rate == pay["pay_rate"].to_d
          return [ "rate_mismatch", "#{name}'s Payroll rate (#{format_rate(rate)}) does not match the rate in Payroll time " \
            "(#{format_rate(pay['pay_rate'])}). Check the pay rate, refresh the preview, then apply." ]
        end
        if (bucket = repriced_leave_bucket(item, rate))
          return [ "unsupported_mixed_rate", "#{name} has holiday or PTO hours saved at #{format_rate(bucket)}, not " \
            "#{format_rate(rate)}. Payroll time prices them at one rate and would change that pay. " \
            "Enter these hours another way." ]
        end
      end
      if (readiness = PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee, payroll_item: item))
        return [ "employee_readiness_incomplete", "#{name}: #{readiness.reason}" ]
      end
      nil
    end

    def no_time_to_pay?(row)
      hours = row["compensable_hours"].to_h
      row.dig("review_disposition", "all_days_approved") == true && hours["allocation_complete"] == true &&
        hours["total_seconds"] == 0
    end

    def pay_basis_label(pay_basis)
      pay_basis == "contractor" ? "a contractor" : "#{pay_basis || 'an unknown'} worker"
    end

    def multi_rate?(row)
      self.class.rate_bucket_pay?(row["pay_preview"])
    end

    # A multi-rate worker's paycheck buckets, one per wage rate, or why not.
    RatePlan = Data.define(:buckets, :pay_rate, :problem)

    # One paycheck bucket per wage rate, for the payroll calculator's existing
    # multi-rate path. Each bucket keeps the in-period hours worked at its
    # rate, regular and overtime as the preview split them, plus their pay in
    # exact cents: straight time at the rate, and each overtime hour at the
    # rate plus half the workweek's weighted regular rate (29 CFR 778.115:
    # straight time over every hour of the workweek). That premium does not
    # depend on which rate an overtime hour fell on, so either half of a
    # workweek that spans two payrolls prices cleanly. Each workweek's cents
    # are apportioned to the preview's own rounded workweek pay, so the
    # paycheck, the preview and the comparator agree to the cent. Holiday and
    # PTO hours already saved stay with the rate they were saved at.
    def rate_plan(row, employee, item)
      name = row["employee_name"]
      pay = row["pay_preview"]
      segments = Array(pay["rate_segments"])
      current = employee.wage_rates_on(@pay_period.end_date).index_by(&:id)
      segments.each do |segment|
        next if segment["old_clock"]

        rate = current[segment["employee_wage_rate_id"]]
        next if rate && rate.rate.to_d.round(2) == rate.rate.to_d && rate.rate.to_d == BigDecimal(segment["rate"].to_s)

        label = segment["label"] || "pay"
        return RatePlan.new(buckets: nil, pay_rate: nil, problem: [ "rate_mismatch", "#{name}'s #{label} rate " \
          "(#{format_rate(segment['rate'])}) in Payroll time is not one of their current Payroll rates. " \
          "Check the pay rates, refresh the preview, then apply." ])
      end

      calculations = Array(pay["workweek_rate_calculations"]).index_by { |calc| calc["workweek_started_on"] }
      seconds = Hash.new { |hash, id| hash[id] = { regular: 0, overtime: 0 } }
      cents = Hash.new { |hash, id| hash[id] = { regular: 0, overtime: 0 } }
      segments.group_by { |segment| segment["workweek_started_on"] }.each do |week, week_segments|
        calc = calculations.fetch(week)
        week_seconds = week_segments.sum { |segment| segment["workweek_worked_seconds"].to_i }
        # The old payroll's hours count at the rate it paid them, current or not.
        straight = week_segments.sum(0r) { |segment| segment["workweek_worked_seconds"].to_i * BigDecimal(segment["rate"].to_s).to_r }
        regular_rate = week_seconds.positive? ? straight / week_seconds : 0r
        parts = week_segments.reject { |segment| segment["old_clock"] }.flat_map do |segment|
          id = segment["employee_wage_rate_id"]
          rate = current.fetch(id).rate.to_r
          overtime = segment["period_overtime_seconds"].to_i
          regular = segment["period_worked_seconds"].to_i - overtime
          seconds[id][:regular] += regular
          seconds[id][:overtime] += overtime
          [ [ id, :regular, regular * rate / 3600 ], [ id, :overtime, overtime * (rate + regular_rate / 2) / 3600 ] ]
        end
        target = (BigDecimal(calc["period_gross_pay"].to_s) * 100).round.to_i
        placed = apportion(target, parts.map(&:last))
        unless placed
          return RatePlan.new(buckets: nil, pay_rate: nil, problem: [ "unsupported_mixed_rate", "#{name}'s pay for the " \
            "workweek of #{Date.iso8601(week).strftime('%b %-d')} can't be split across their rates to the cent. " \
            "Enter these hours another way." ])
        end
        placed.each_with_index do |part_cents, index|
          id, kind, = parts[index]
          cents[id][kind] += part_cents
        end
      end

      # A rate worked only in the other half of a spanning workweek sets the
      # regular rate but has no time on this paycheck.
      ids = seconds.keys.select { |id| (seconds[id].values + cents[id].values).any?(&:nonzero?) }.sort
      hours = row["compensable_hours"]
      regular = hundredths(hours["regular_hours"].to_d.round(2), ids.map { |id| Rational(seconds[id][:regular], 3600) })
      overtime = hundredths(hours["overtime_hours"].to_d.round(2), ids.map { |id| Rational(seconds[id][:overtime], 3600) })
      buckets = ids.each_with_index.map do |id, index|
        rate = current.fetch(id)
        bucket(rate).merge("regular_hours" => regular[index], "overtime_hours" => overtime[index],
          "regular_pay" => (cents[id][:regular].to_d / 100).to_s("F"), "overtime_pay" => (cents[id][:overtime].to_d / 100).to_s("F"))
      end
      pay_rate = employee.default_payroll_rate_on(@pay_period.end_date).to_d
      problem = carry_saved_leave!(buckets, item, current, pay_rate, name)
      RatePlan.new(buckets: buckets, pay_rate: pay_rate, problem: problem)
    end

    def bucket(rate)
      { "employee_wage_rate_id" => rate.id, "label" => rate.label, "rate" => rate.rate.to_d, "is_primary" => rate.is_primary,
        "active" => true, "regular_hours" => 0.to_d, "overtime_hours" => 0.to_d, "holiday_hours" => 0.to_d, "pto_hours" => 0.to_d,
        "regular_pay" => "0.0", "overtime_pay" => "0.0", "exact_rate" => rate.rate.to_d.to_s("F") }
    end

    # Whole cents summing to `target`, in proportion to exact dollar parts:
    # floors first, then the largest remainders take the difference, or the
    # smallest give it back. Only parts with work take part, and a part never
    # gives back below zero, so no rate shows a negative earning. Nil when the
    # cents can't be placed that way (the caller holds the worker).
    def apportion(target, exacts)
      cents = exacts.map { |value| value * 100 }
      parts = cents.map(&:floor)
      remainder = target - parts.sum
      worked = cents.each_index.select { |index| exacts[index].positive? }
      order = worked.sort_by { |index| [ -(cents[index] - cents[index].floor), index ] }
      if remainder.positive?
        return nil if order.empty?

        remainder.times { |step| parts[order[step % order.size]] += 1 }
      elsif remainder.negative?
        order.reverse.cycle.first(order.size * remainder.abs).each do |index|
          break if remainder.zero?
          next unless parts[index].positive?

          parts[index] -= 1
          remainder += 1
        end
        return nil unless remainder.zero?
      end
      parts
    end

    # Paycheck holiday or PTO totals that disagree with its rate buckets'
    # own leave: pricing by bucket would keep the buckets' hours, and pricing
    # at one rate the larger total, so either way the difference would go.
    # On a manual paycheck, a zero total with leave only in the buckets loses
    # nothing: both paths carry the buckets' hours. A paycheck Payroll time
    # already applied kept its totals in step with its buckets, so a zero
    # there may be leave an operator cleared, and any difference holds.
    def saved_leave_problem(item, name)
      return unless item&.persisted? && item.wage_rate_hours.any?

      applied = item.hours_source_key == SOURCE_KEY
      mismatched = %w[holiday_hours pto_hours].any? do |field|
        total = item[field].to_d.round(2)
        (applied || total.nonzero?) && total != item.wage_rate_hours.sum { |entry| entry[field].to_d }.round(2)
      end
      return unless mismatched

      [ "unsupported_mixed_rate", "#{name}'s saved holiday or PTO hours don't match the hours saved against their " \
        "pay rates. Payroll time would drop the difference. Enter their holiday or PTO hours against one of their " \
        "rates, then apply again." ]
    end

    # Holiday and PTO hours already on the paycheck move into the buckets at
    # the rate they were saved at, so Payroll time never reprices them. Leave
    # saved at a rate that is no longer active can't be carried
    # (saved_leave_problem has already held totals that disagree).
    def carry_saved_leave!(buckets, item, current, pay_rate, name)
      return unless item&.persisted?

      saved = item.wage_rate_hours
      leave = if saved.any?
        saved.select { |entry| entry["holiday_hours"].to_d.positive? || entry["pto_hours"].to_d.positive? }
      elsif item.holiday_hours.to_d.positive? || item.pto_hours.to_d.positive?
        primary = current.values.find(&:is_primary) || current.values.first
        unless primary && primary.rate.to_d == item.pay_rate.to_d
          return [ "unsupported_mixed_rate", "#{name} has holiday or PTO hours saved at #{format_rate(item.pay_rate)}, " \
            "which is not their primary pay rate. Payroll time would change that pay. Enter these hours another way." ]
        end
        [ { "employee_wage_rate_id" => primary.id, "rate" => primary.rate.to_d,
          "holiday_hours" => item.holiday_hours.to_d, "pto_hours" => item.pto_hours.to_d } ]
      else
        []
      end
      leave.each do |entry|
        rate = current[entry["employee_wage_rate_id"].to_i]
        unless rate && rate.rate.to_d == BigDecimal(entry["rate"].to_s)
          return [ "unsupported_mixed_rate", "#{name} has holiday or PTO hours saved at #{format_rate(entry['rate'])}, " \
            "which is not one of their current pay rates. Payroll time would change that pay. Enter these hours another way." ]
        end

        target = buckets.find { |row| row["employee_wage_rate_id"] == rate.id }
        target ||= bucket(rate).tap { |row| buckets << row }
        target["holiday_hours"] += entry["holiday_hours"].to_d
        target["pto_hours"] += entry["pto_hours"].to_d
      end
      buckets.sort_by! { |bucket| bucket["employee_wage_rate_id"] }
      nil
    end

    # Splits a total of hundredths of an hour across exact parts by largest
    # remainder, in order, so the parts add back to the paid total.
    def hundredths(total, exacts)
      cents = exacts.map { |value| value * 100 }
      parts = cents.map(&:floor)
      remainder = (total * 100).to_i - parts.sum
      cents.each_with_index.sort_by { |value, index| [ -(value - value.floor), index ] }.first(remainder.clamp(0, parts.size))
        .each { |_value, index| parts[index] += 1 }
      parts.map { |part| part.to_d / 100 }
    end

    # Holiday and PTO hours saved in a job's own hours move onto the paycheck,
    # which prices them at the one Payroll time rate. The rate of a saved job
    # bucket that carries them, when it differs from that rate; nil when none do.
    def repriced_leave_bucket(item, rate)
      return unless item&.persisted?

      item.wage_rate_hours.each do |entry|
        next unless entry["holiday_hours"].to_d.positive? || entry["pto_hours"].to_d.positive?

        bucket_rate = entry["rate"].presence ? entry["rate"].to_d : item.pay_rate.to_d
        return bucket_rate unless bucket_rate == rate
      end
      nil
    end

    # A native day revision can be paid by one run only. Another run that still
    # pays the same day blocks this apply. A paper-check void leaves wages owed,
    # so it still claims the day; a financially reversed paycheck releases it.
    # A voided payroll releases its days too, unless a correction run replacing
    # it still holds a paycheck for the worker (void and redo), so a third run
    # can never pay those days a second time.
    def verify_not_on_another_run!(plans)
      dates_by_employee = plans.select { |plan| plan[:outcome] == "apply" }.to_h do |plan|
        [ plan[:employee].id, plan[:revisions].map { |rev| Date.iso8601(rev["work_date"]) } ]
      end
      return if dates_by_employee.empty?

      clashes = []
      dates_by_employee.each do |employee_id, dates|
        next if dates.empty?

        rows = PayrollTimeAllocation.native_clock.joins(payroll_item: :pay_period)
          .where(company_id: @pay_period.company_id, employee_id: employee_id, work_date: dates)
          .where.not(payroll_items: { pay_period_id: @pay_period.id })
          .where(payroll_items: { payroll_reversed_at: nil })
          .where(pay_periods: { parallel_run: false })
          .where.not(pay_periods: { status: "retired_history" })
          .pluck("pay_periods.id", :work_date, "pay_periods.correction_status")
        holders = {}
        rows.each do |period_id, date, correction_status|
          holder_id = if correction_status == "voided"
            holders.fetch(period_id) { holders[period_id] = live_correction_holder(period_id, employee_id) }
          else
            period_id
          end
          clashes << [ employee_id, holder_id, date ] if holder_id
        end
      end
      return if clashes.empty?

      names = plans.to_h { |plan| [ plan[:employee].id, plan[:row]["employee_name"] ] }
      blockers = clashes.group_by(&:first).map do |employee_id, rows|
        dates = rows.map(&:last).uniq.sort.map { |date| date.strftime("%b %-d") }.join(", ")
        runs = rows.map(&:second).uniq.sort.map { |id| "##{id}" }.join(", ")
        { "employee_id" => employee_id, "employee_name" => names[employee_id], "code" => "already_on_another_run",
          "message" => "#{names[employee_id]}'s Payroll time for #{dates} is already on payroll #{runs}. " \
            "Remove the worker from one of the runs so the time is paid once." }
      end
      raise Error.new("already_on_another_run", blocked_message(blockers), status: :conflict,
        details: { "blockers" => blockers })
    end

    # The id of the live correction run that replaces a voided payroll (directly
    # or through earlier voided corrections) and still holds a paycheck for the
    # worker, or nil when the voided payroll's days are free.
    def live_correction_holder(voided_period_id, employee_id)
      seen = Set[voided_period_id, @pay_period.id]
      frontier = [ voided_period_id ]
      while frontier.any?
        superseding = PayPeriod.where(id: frontier).where.not(superseded_by_id: nil).select(:superseded_by_id)
        children = PayPeriod.where(company_id: @pay_period.company_id)
          .where("source_pay_period_id IN (:ids) OR id IN (:superseding)", ids: frontier, superseding: superseding)
          .where.not(id: seen.to_a).order(:id).to_a
        live = children.select { |child| child.correction_status == "correction" && !child.parallel_run? && !child.retired_history? }
        holder = live.find do |child|
          PayrollItem.where(pay_period_id: child.id, employee_id: employee_id, payroll_reversed_at: nil).exists?
        end
        return holder.id if holder

        seen.merge(children.map(&:id))
        frontier = children.select(&:voided?).map(&:id)
      end
      nil
    end

    def write_plan!(company, authorization, manifest, plan)
      row = plan[:row]
      employee = plan[:employee]
      base = { "employee_id" => employee.id, "employee_name" => row["employee_name"], "outcome" => plan[:outcome],
        "day_count" => 0 }
      return [ base, false ] unless plan[:outcome] == "apply"

      hours = row["compensable_hours"]
      # Paycheck hours are numeric(8,2). The preview keeps exact seconds, so the
      # saved hours are that figure rounded to hundredths of an hour; the
      # application evidence records the rounded hours that were paid.
      regular = hours["regular_hours"].to_d.round(2)
      overtime = hours["overtime_hours"].to_d.round(2)
      rate_plan = plan[:rate_plan]
      rate = rate_plan ? rate_plan.pay_rate : row.dig("pay_preview", "pay_rate").to_d
      buckets = rate_plan&.buckets
      days = native_days(row, plan[:revisions])
      item = plan[:item] || @pay_period.payroll_items.build(employee_id: employee.id, company_id: company.id)
      previous = { "previous_source" => (HoursSources::Write.source_for(item) if item.persisted?),
        "previous_regular_hours" => item.hours_worked.to_d.to_s("F"),
        "previous_overtime_hours" => item.overtime_hours.to_d.to_s("F") }
      pay_basis = employee.payroll_compensation_on(@pay_period.end_date).employment_type
      line = base.merge(previous).merge(
        "regular_hours" => regular.to_s("F"), "overtime_hours" => overtime.to_s("F"), "pay_rate" => rate.to_s("F"),
        "day_count" => days.size, "days" => days
      )
      # Recorded only off the hourly default, so hourly lines keep their shape.
      line["employment_type"] = pay_basis unless pay_basis == "hourly"
      if buckets
        line["calculation_method"] = row.dig("pay_preview", "calculation_method")
        line["wage_rate_hours"] = buckets.map do |bucket|
          bucket.slice("employee_wage_rate_id", "label", "regular_pay", "overtime_pay", "exact_rate").merge(
            bucket.slice("rate", "regular_hours", "overtime_hours", "holiday_hours", "pto_hours").transform_values { |value| value.to_s("F") }
          )
        end
      end

      if unchanged?(item, regular, overtime, rate, days, buckets)
        return [ line.merge("outcome" => "unchanged", "payroll_item_id" => item.id), false ]
      end

      if item.new_record?
        item.employment_type = pay_basis
        item.pay_rate = rate
      end
      # Payroll time carries no holiday or PTO hours. Read any that sit only in a
      # job's saved hours before the source choice clears those buckets.
      bucket_holiday = item.wage_rate_hours.sum { |entry| entry["holiday_hours"].to_d }
      bucket_pto = item.wage_rate_hours.sum { |entry| entry["pto_hours"].to_d }
      unless @hours_write.accept?(item, source: SOURCE_KEY)
        return [ line.merge("outcome" => "kept_saved_hours", "payroll_item_id" => item.id, "day_count" => 0), false ]
      end

      item.sync_default_payroll_adjustments!(employee) if item.new_record?
      if buckets
        # The calculator's multi-rate path prices each rate's hours, saved
        # leave included (rate_plan carried it into its bucket).
        item.wage_rate_hours = buckets
        item.holiday_hours = buckets.sum { |bucket| bucket["holiday_hours"] }
        item.pto_hours = buckets.sum { |bucket| bucket["pto_hours"] }
      else
        # Keep them on the paycheck, so clearing those buckets never drops pay.
        item.holiday_hours = [ item.holiday_hours.to_d, bucket_holiday ].max if bucket_holiday.positive?
        item.pto_hours = [ item.pto_hours.to_d, bucket_pto ].max if bucket_pto.positive?
        item.clear_wage_rate_hours!
      end
      item.hours_worked = regular
      item.overtime_hours = overtime
      item.pay_rate = rate
      item.timekeeping_source = TIMEKEEPING_SOURCE
      item.hours_source_key = SOURCE_KEY
      item.timekeeping_context_snapshot = {
        "hours_source" => SOURCE_KEY,
        "native_time_pay_authorization_id" => authorization.id,
        "manifest_digest" => manifest.dig("manifest", "manifest_digest"),
        "manifest_version" => manifest.dig("manifest", "manifest_version"),
        "day_count" => days.size,
        "applied_at" => Time.current.utc.iso8601(6)
      }
      item.save!
      item.payroll_time_allocations.native_clock.delete_all
      days.each do |day|
        item.payroll_time_allocations.create!(
          company_id: company.id, employee: employee, daily_time_record_id: day["daily_time_record_id"],
          work_date: Date.iso8601(day["work_date"]), regular_hours: day["regular_hours"],
          overtime_hours: day["overtime_hours"], ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE
        )
      end
      [ line.merge("outcome" => "applied", "payroll_item_id" => item.id), true ]
    end

    # Each approved in-period day with its exact revision and its split.
    def native_days(row, revisions)
      split_by_date = Array(row["days"]).index_by { |day| day["work_date"] }
      revisions.sort_by { |rev| rev["work_date"] }.map do |rev|
        day = split_by_date[rev["work_date"]]
        unless day && day["daily_time_record_id"] == rev["daily_time_record_id"] && day["revision"] == rev["revision"]
          raise Error.new("stale_manifest", "Payroll time changed since you reviewed it. Refresh the preview and review it again.",
            status: :conflict)
        end
        {
          "work_date" => rev["work_date"],
          "daily_time_record_id" => rev["daily_time_record_id"],
          "revision" => rev["revision"],
          "supersedes_id" => rev["supersedes_id"],
          "projection_fingerprint" => rev["projection_fingerprint"],
          "regular_hours" => seconds_to_hours(day["regular_seconds"]).to_s("F"),
          "overtime_hours" => seconds_to_hours(day["overtime_seconds"]).to_s("F")
        }
      end
    end

    def unchanged?(item, regular, overtime, rate, days, buckets)
      return false unless item.persisted? && item.hours_source_key == SOURCE_KEY &&
        item.timekeeping_source == TIMEKEEPING_SOURCE
      return false unless item.hours_worked.to_d == regular && item.overtime_hours.to_d == overtime &&
        item.pay_rate.to_d == rate && saved_buckets(item.wage_rate_hours) == saved_buckets(buckets)

      saved = item.payroll_time_allocations.native_clock.order(:work_date)
        .pluck(:daily_time_record_id, :regular_hours, :overtime_hours)
        .map { |id, reg, ot| [ id, reg.to_d, ot.to_d ] }
      saved == days.map { |day| [ day["daily_time_record_id"], day["regular_hours"].to_d, day["overtime_hours"].to_d ] }
    end

    def saved_buckets(entries) = self.class.saved_buckets(entries)

    # Every paid line's rate and buckets are the ones `application` recorded.
    def recorded_pay?(application, lines)
      recorded = application.lines.index_by { |line| line["employee_id"] }
      lines.select { |line| line["outcome"].in?(%w[applied unchanged]) }.all? do |line|
        previous = recorded[line["employee_id"]]
        previous && previous["outcome"].in?(%w[applied unchanged]) && previous["pay_rate"].to_d == line["pay_rate"].to_d &&
          saved_buckets(previous["wage_rate_hours"]) == saved_buckets(line["wage_rate_hours"])
      end
    end

    # A worker whose Payroll time hours are no longer in the native time (for
    # example, every shift was corrected away) goes back to zero hours here, so
    # the run never keeps hours Payroll time no longer supports.
    def remove_stale_payroll_time!(applied_ids)
      @pay_period.payroll_items.lock.where(hours_source_key: SOURCE_KEY).where.not(employee_id: applied_ids)
        .order(:id).map do |item|
          line = { "employee_id" => item.employee_id, "employee_name" => item.employee.full_name, "outcome" => "removed",
            "payroll_item_id" => item.id, "previous_source" => SOURCE_KEY,
            "previous_regular_hours" => item.hours_worked.to_d.to_s("F"),
            "previous_overtime_hours" => item.overtime_hours.to_d.to_s("F"), "regular_hours" => "0.0",
            "overtime_hours" => "0.0", "day_count" => 0 }
          # The native allocations go first: the database refuses to move an item
          # off Payroll time while they exist. The row then holds no source, so
          # manual entry and the next calculation treat it as an empty paycheck.
          item.payroll_time_allocations.native_clock.delete_all
          item.hours_worked = 0
          item.overtime_hours = 0
          # A multi-rate paycheck keeps only the leave saved in its rate buckets.
          if item.wage_rate_hours.any?
            leave = item.wage_rate_hours.select { |entry| entry["holiday_hours"].positive? || entry["pto_hours"].positive? }
            leave.empty? ? item.clear_wage_rate_hours! : item.wage_rate_hours = leave.map { |entry| entry.merge("regular_hours" => 0, "overtime_hours" => 0).except("regular_pay", "overtime_pay") }
          end
          item.hours_source_key = nil
          item.timekeeping_source = nil
          item.timekeeping_context_snapshot = {}
          item.save!
          line
        end
    end

    def blocker(row, code, message)
      { "employee_id" => row["employee_id"], "employee_name" => row["employee_name"], "code" => code, "message" => message }
    end

    def blocked_message(blockers)
      count = blockers.size
      "Payroll time was not applied. Fix #{count == 1 ? 'this item' : "these #{count} items"} first, then apply again."
    end

    def period_label
      "#{@pay_period.start_date.strftime('%b %-d')} to #{@pay_period.end_date.strftime('%b %-d, %Y')}"
    end

    def format_rate(rate)
      format("$%.2f/hr", rate.to_d)
    end

    def seconds_to_hours(seconds)
      (seconds.to_d / 3600).round(2)
    end
  end
end
