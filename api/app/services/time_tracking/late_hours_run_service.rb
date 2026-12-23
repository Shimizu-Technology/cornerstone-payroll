# frozen_string_literal: true

module TimeTracking
  class LateHoursRunService
    class Error < StandardError; end

    def initialize(pay_period:, source:, actor:)
      @origin = pay_period
      @source = source
      @actor = actor
    end

    def review
      validate_source!
      payload = client.payroll_cockpit_late_hours(external_pay_period_id: external_id)
      unresolved = runs.where(applied_at: nil).where.not(state: %w[rejected cancelled]).to_a
      blocked = reopen_block_reason
      payload.merge("cases" => Array(payload["cases"]).map { |row| block_conflicting_case(payroll_case(row), unresolved) },
        "runs" => runs.order(:id).map { |run| present(run) },
        "can_pay" => allowed?, "blocked_reason" => blocked)
    rescue Client::Error => e
      blocked = reopen_block_reason
      { "cases" => [], "period_version" => nil, "runs" => runs.order(:id).map { |run| present(run) },
        "can_pay" => allowed?, "blocked_reason" => blocked, "source_error" => e.message }
    end

    def create!(command_id:, cases:, pay_date:, expected_version:)
      authorize!
      request = normalize_request(cases, pay_date, expected_version)
      raise Error, "Use a valid request ID" unless command_id.to_s.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i)

      run = source.with_lock do
        authorize!
        # After authorize! (User -> Fence lock order, and an unauthorized caller
        # never sees fence state), in the transaction that records the claim.
        Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: origin)
        existing = source.time_tracking_late_hours_runs.find_by(command_id: command_id)
        if existing
          raise Error, "This request ID already names a different late-hours selection" unless existing.origin_pay_period_id == origin.id && existing.request_payload == request
          next existing
        end
        # Under the source lock a lock reopen also takes, so neither can start
        # while the other is deciding.
        blocked = reopen_block_reason
        raise Error, blocked if blocked
        create_intent!(command_id, request)
      end
      resume!(run)
    rescue Error, Client::Error, ArgumentError, ActiveRecord::RecordInvalid, PayrollGoLiveGate::BlockedError => e
      run&.update!(last_error: e.message)
      raise
    end

    def retry!(id)
      authorize!
      run = runs.find(id)
      resume!(run)
    rescue Error, Client::Error, ArgumentError, ActiveRecord::RecordInvalid, PayrollGoLiveGate::BlockedError => e
      run&.update!(last_error: e.message)
      raise
    end

    def cancel!(id, reason:)
      authorize!
      raise Error, "Enter a review reason before canceling this unpaid claim" if reason.to_s.strip.length < 10
      run = runs.find(id)
      failure = nil
      # Organization then Company before the run's row lock (p4.02, #893).
      with_live_company_lock do
        run.with_lock do
          authorize!
          return run if run.closed?
          run.adjustment_pay_period.with_lock do
            begin
              validate_unapplied!(run)
              if run.batch_payload.blank?
                recover_claim!(run)
                next if run.closed?
              end
              response = client.cancel_payroll_late_hours(**resolution_request(run, reason),
                expected_batch_id: run.batch_payload.fetch("batch_id"), confirm_unapplied: true)
              raise Error, "The source did not confirm cancellation. Keep this adjustment reserved and retry" unless response["status"] == "canceled"
              with_cutover_cancellation(run) do
                run.transition!("cancelled", actor: actor, reason: reason, evidence: response)
                run.update!(last_error: nil)
                run
              end
            rescue Error, Client::Error, KeyError => e
              failure = e
              run.update!(last_error: e.message)
            end
          end
        end
      end
      raise failure if failure
      run
    rescue Error, Client::Error, KeyError => e
      run&.update!(last_error: e.message)
      raise
    end

    def present(run)
      { id: run.id, pay_period_id: run.adjustment_pay_period_id, pay_date: run.adjustment_pay_period.pay_date.iso8601,
        applied: run.applied_at.present?, state: run.state, closed: run.closed?, last_error: run.last_error }
    end

    private

    attr_reader :origin, :source, :actor

    def runs
      TimeTrackingLateHoursRun.where(origin_pay_period: origin, time_tracking_source: source)
    end

    def allowed?
      StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: origin.company)
    end

    def authorize!
      actor.reload
      raise Error, "Client management access is required to pay late hours" unless allowed? && actor.can_access_company?(origin.company_id)
      validate_source!
    end

    def validate_source!
      unless source&.active? && source.company_id == origin.company_id && source.supports?(:finalized_batch_v2) &&
          origin.aire_payroll_calendar_period&.time_tracking_source_id == source.id
        raise Error, "Open the original connected payroll to pay its late hours"
      end
      raise Error, "Complete historical reconciliation before paying new source hours" unless source.historical_reconciliation_complete?
    end

    def external_id
      origin.aire_payroll_calendar_period.external_pay_period_id
    end

    # A reopen still waiting on time tracking (or one that couldn't finish) may
    # have replaced the locked hours there. Paying late hours now could pay them
    # twice, and would stop the reopen from ever being sent.
    def reopen_block_reason
      calendar_period = origin.aire_payroll_calendar_period
      states = calendar_period.lock_reopens.map(&:reopen_state)
      if states.include?("pending")
        return "A reopen of this period's lock is still on its way to time tracking. Pay late hours once it's confirmed or refused."
      end
      return "The last reopen of this lock couldn't finish. Ask Cornerstone to check it with time tracking." if states.include?("blocked")
      # A reopen replaced the batch and the new lock hasn't arrived. (Periods
      # never reopened keep working whatever events Payroll has for them.)
      if states.include?("applied") && calendar_period.latest_live_event.nil?
        return "Time tracking is locking this period again after a reopen. Pay late hours after the new lock arrives."
      end

      nil
    end

    def client
      @client ||= Client.for_payroll_actor(source, actor: actor)
    end

    def normalize_request(cases, pay_date, expected_version)
      selected = Array(cases).map do |row|
        data = row.to_h.stringify_keys
        { "id" => data.fetch("id").to_s, "version" => Integer(data.fetch("version").to_s, 10) }
      end.sort_by { |row| row.fetch("id") }
      unless selected.any? && selected.size <= 250 && selected.map { |row| row["id"] }.uniq.size == selected.size
        raise Error, "Choose each late-hours case once (up to 250)"
      end
      date = Date.iso8601(pay_date.to_s)
      raise Error, "Pay date cannot be before the source work period" if date < origin.end_date
      { "cases" => selected, "pay_date" => date.iso8601, "expected_version" => Integer(expected_version.to_s, 10) }
    rescue KeyError, ArgumentError, TypeError
      raise Error, "Refresh late hours and choose valid cases, versions and pay date"
    end

    def payroll_case(row)
      candidate = row.deep_dup
      uuid = TimeTrackingEmployeeMapping.normalize_uuid(row.dig("employee", "payroll_integration_id"))
      mapping = source.time_tracking_employee_mappings.find_by(source_user_uuid: uuid) if uuid.present?
      employee = mapping&.employee
      reasons = []
      reasons << "Link this AIRE employee to an active Payroll employee first" unless employee&.active? && employee.company_id == origin.company_id
      reasons << "These hours require an hourly payroll employee" if employee && !employee.payroll_compensation_on(origin.end_date).hourly_pay_basis?
      # Late hours pay at the rates in effect at the end of their origin period (M3-4).
      rates = employee ? employee.wage_rates_on(origin.end_date).reject { |rate| rate.rate.nil? } : []
      lines = Array(row["adjustments"]).map do |line|
        category = line["category"] || {}
        rate, _method, mapping_error = employee ? rate_matcher.call(category, rates, employee_id: employee.id) : nil
        reasons << (mapping_error || "Set up one matching Payroll earning type for #{category['name'] || 'this category'}") if employee && !rate
        line.merge("payroll_rate" => rate&.rate&.to_f, "employee_wage_rate_id" => rate&.id)
      end
      reasons << "No approved positive source hours are available" if lines.empty? || lines.any? { |line| BigDecimal(line.fetch("total_hours").to_s) <= 0 }
      candidate.merge("adjustments" => lines, "payroll_employee_id" => employee&.id,
        "payroll_employment_type" => employee&.employment_type, "payroll_contractor_pay_type" => employee&.contractor_pay_type,
        "blocked_reason" => reasons.uniq.presence&.join(". "))
    end

    def rate_matcher
      @rate_matcher ||= CategoryRateMatcher.new(source: source)
    end

    def block_conflicting_case(row, unresolved)
      entry_ids = Array(row["adjustments"]).pluck("source_time_entry_id").map(&:to_s)
      conflict = unresolved.detect do |run|
        run.selection_snapshot.any? do |selected|
          selected["id"] == row["id"] || Array(selected["adjustments"]).any? { |line| entry_ids.include?(line["source_time_entry_id"].to_s) }
        end
      end
      return row unless conflict

      row.merge("blocked_reason" => "These hours belong to saved adjustment ##{conflict.adjustment_pay_period_id}. Resume or cancel that claim first.")
    end

    def create_intent!(command_id, request)
      payload = review
      raise Error, "The source period changed. Refresh late hours" unless payload["period_version"] == request["expected_version"]
      available = payload.fetch("cases").index_by { |row| row.fetch("id") }
      selected = request.fetch("cases").map do |selection|
        row = available[selection.fetch("id")]
        raise Error, "These hours are no longer available. Refresh late hours" unless row
        raise Error, "These hours changed. Refresh late hours" unless row.fetch("version") == selection.fetch("version")
        raise Error, row.fetch("blocked_reason") if row["blocked_reason"].present?
        row
      end
      rate_ids = selected.flat_map { |row| row.fetch("adjustments").pluck("employee_wage_rate_id") }.uniq
      captured_rates = EmployeeWageRate.where(id: rate_ids).lock.includes(:employee).map do |row|
        (row.employee.wage_rates_on(origin.end_date, include_inactive: true).find { |rate| rate.id == row.id } || row).attributes.except("company_id")
      end
      workweek = origin.resolved_company_workweek
      raise Error, "Confirm the legal workweek before paying late hours" unless workweek&.confirmed?
      PayrollGoLiveGate.new(company: origin.company, pay_date: request.fetch("pay_date")).require_live_payroll!(parallel_run: false)
      adjustment = PayPeriod.create!(company: origin.company, company_workweek: workweek,
        created_by: actor,
        start_date: origin.start_date, end_date: origin.end_date, pay_date: request.fetch("pay_date"),
        run_purpose: "adjustment", run_purpose_source: "operator_selected", status: "draft",
        includes_base_salary: false, includes_recurring_items: false)
      TimeTrackingLateHoursRun.create!(company: origin.company, time_tracking_source: source,
        origin_pay_period: origin, adjustment_pay_period: adjustment, created_by: actor,
        command_id: command_id, request_payload: request, rate_snapshot: captured_rates, selection_snapshot: selected)
    end

    def verify_selection!(run)
      expected = run.selection_snapshot.flat_map do |row|
        row.fetch("adjustments").map { |line| line_identity(line, row.dig("employee", "payroll_integration_id")) }
      end.sort_by(&:to_s)
      actual = Array(run.batch_payload["employees"]).flat_map do |employee|
        Array(employee["adjustments"]).map { |line| line_identity(line, employee["source_user_uuid"]) }
      end.sort_by(&:to_s)
      raise Error, "The source returned different hours than the selected cases. Review the saved adjustment" unless expected == actual
    end

    def line_identity(line, uuid)
      [ uuid.to_s.downcase, *line.values_at("source_time_entry_id", "source_time_entry_version", "line_key", "original_work_date", "source_category_id"),
        *line.values_at("regular_hours", "overtime_hours").map { |value| BigDecimal(value.to_s) } ]
    end

    def validate_payroll_setup!(run)
      run.selection_snapshot.each do |row|
        employee = Employee.lock.find_by(id: row.fetch("payroll_employee_id"), company_id: origin.company_id)
        mapping = source.time_tracking_employee_mappings.find_by(source_user_uuid: row.dig("employee", "payroll_integration_id"))
        unless employee&.active? && mapping&.employee_id == employee.id &&
            employee.payroll_compensation_on(origin.end_date).employment_type == row.fetch("payroll_employment_type") &&
            employee.payroll_compensation_on(origin.end_date).contractor_pay_type == row["payroll_contractor_pay_type"]
          raise Error, "The selected employee's mapping or pay basis changed. Review the saved late-hours adjustment before resuming"
        end
      end
    end

    def validate_unapplied!(run)
      unless run.applied_at.nil? && run.adjustment_pay_period.draft? &&
          run.adjustment_pay_period.payroll_items.empty? && run.adjustment_pay_period.time_tracking_imports.empty?
        raise Error, "Only an unapplied empty adjustment can cancel its source claim. Use the normal payroll correction flow after import"
      end
    end

    # Under a native_active period ownership fence a late-hours payment is
    # late legacy work on its origin period (p4.02, #893): prior periods
    # only, the run's request ID is its idempotency key, the saved selection
    # and claimed batch are its evidence, and the clock must be left as it
    # was. The run is the obligation, so one live payment per run. Without
    # that fence the block runs as before.
    def with_cutover_guard(run, &)
      Timekeeping::Cutover::LiveLegacyWork.call(company: origin.company, period: origin, action_type: "correction",
        obligation_key: "late_hours_run:#{run.id}", key_parts: cutover_payment_parts(run),
        evidence_sha256: cutover_evidence(run), error_class: Error,
        outcome: ->(applied) { { "status" => "applied", "pay_period_id" => applied.adjustment_pay_period_id, "line_count" => applied.selection_snapshot.size } },
        replay: ->(_outcome) { run.reload },
        &)
    end

    # A source-confirmed cancellation retires the run's payment key, but only
    # when the guard saw that payment start; a claim that never reached the
    # import has nothing to retire and cancels as before.
    def with_cutover_cancellation(run, &)
      guard = Timekeeping::Cutover::LegacyContinuityGuard.for_active_cutover(origin.company, lock: "FOR SHARE")
      return yield unless guard&.payment_started?("late_hours_run:#{run.id}", Timekeeping::Cutover::LiveLegacyWork.payment_key(cutover_payment_parts(run)))

      Timekeeping::Cutover::LiveLegacyWork.call(company: origin.company, period: origin, action_type: "cancellation",
        obligation_key: "late_hours_run:#{run.id}", key_parts: cutover_payment_parts(run),
        payment_key_parts: cutover_payment_parts(run), error_class: Error,
        evidence_sha256: TimeTracking::CanonicalPayload.checksum({ "cancels" => cutover_evidence(run) }),
        outcome: ->(cancelled) { { "status" => "cancelled", "pay_period_id" => cancelled.adjustment_pay_period_id, "result_code" => "cancelled_in_full" } },
        replay: ->(_outcome) { run.reload },
        &)
    end

    def with_live_company_lock(organization_mode: "FOR SHARE", company_mode: "FOR SHARE", &)
      Timekeeping::Cutover::LiveLegacyWork.with_company_lock(origin.company, organization_mode: organization_mode, company_mode: company_mode, &)
    end

    def cutover_payment_parts(run)
      [ "late_hours_run", run.id, run.command_id ]
    end

    def cutover_evidence(run)
      TimeTracking::CanonicalPayload.checksum({ "command_id" => run.command_id, "origin_pay_period_id" => origin.id,
        "adjustment_pay_period_id" => run.adjustment_pay_period_id, "request" => run.request_payload,
        "selection" => run.selection_snapshot, "batch" => run.batch_payload })
    end

    def resolution_request(run, reason)
      version = client.payroll_cockpit_late_hours(external_pay_period_id: external_id).fetch("period_version")
      authorize!
      { external_pay_period_id: external_id, source_command_id: run.command_id,
        command_id: SecureRandom.uuid, expected_version: version,
        reason: reason, target_external_pay_period_id: run.adjustment_pay_period_id.to_s }
    end

    def recover_claim!(run)
      response = client.recover_payroll_late_hours(**resolution_request(run, "Recover saved late-hours adjustment #{run.adjustment_pay_period_id}"))
      case response["status"]
      when "no_claim"
        run.transition!("rejected", actor: actor, reason: "AIRE durably fenced the unclaimed command; choose current hours in a new adjustment", evidence: response)
      when "claimed"
        save_claim!(run, response)
      when "canceled"
        run.transition!("cancelled", actor: actor, reason: "AIRE confirmed the original claim is cancelled", evidence: response)
      else
        raise Error, "AIRE could not confirm the saved claim. Keep this adjustment reserved and retry"
      end
    end

    def save_claim!(run, response)
      raise Error, "AIRE did not return the saved supplemental batch. Resume this adjustment" unless response.is_a?(Hash) && response["payroll_batch"].is_a?(Hash)
      run.update!(batch_payload: response.fetch("payroll_batch"))
    end

    def claim!(run)
      return recover_claim!(run) unless run.state == "pending"

      run.transition!("ambiguous", actor: actor, reason: "Source claim requested; outcome must be reconciled before release")
      response = client.create_payroll_late_hours(external_pay_period_id: external_id,
        command_id: run.command_id, expected_version: run.request_payload.fetch("expected_version"),
        reason: "Pay approved late hours in Cornerstone adjustment #{run.adjustment_pay_period_id}",
        target_external_pay_period_id: run.adjustment_pay_period_id.to_s,
        pay_date: run.request_payload.fetch("pay_date"), cases: run.request_payload.fetch("cases"))
      save_claim!(run, response)
    rescue Client::Error => e
      # A conflict alone is not proof of no claim: durably fence the original
      # command under AIRE's cutoff lock before allowing a fresh selection.
      if e.response_status.in?([ 409, 422 ])
        begin
          recover_claim!(run)
        rescue Client::Error, Error
          # The original outcome remains ambiguous. Never release it locally.
        end
      end
      raise e
    end

    def resume!(run)
      failure = nil
      # Organization FOR SHARE then Company FOR NO KEY UPDATE before the run's
      # row lock: the modes PayPeriodWorksheetDrafts.with_lock takes inside,
      # so nothing upgrades, and the fence transitions wait (p4.02, #893).
      with_live_company_lock(organization_mode: "FOR SHARE", company_mode: "FOR NO KEY UPDATE") do
        run.with_lock do
          authorize!
          raise Error, "This late-hours operation is closed. Choose current hours for a new adjustment" if run.closed?
          return run if run.applied_at
          begin
            # The payroll.firm_ops switch lock comes before the pay run, as in
            # ApplyImportService, so the nested apply never takes it late.
            PayPeriodWorksheetDrafts.with_lock(run.adjustment_pay_period, actor: actor, lock: "FOR NO KEY UPDATE") do
              validate_unapplied!(run)
              if run.batch_payload.blank?
                # Never send a claim to the source for a period native timekeeping
                # now owns: a retry or resume can outlive the handoff (p3.16, #889).
                Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: origin)
                claim!(run)
              end
              next if run.closed?
              # Save the remote snapshot in the outer transaction even when
              # validation/import fails. Never orphan an accepted reservation.
              # The cutover guard wraps only the import, after the claim is saved.
              with_cutover_guard(run) do
                ApplicationRecord.transaction(requires_new: true) do
                  verify_selection!(run)
                  validate_payroll_setup!(run)
                  authorize!
                  import = BatchImportPreviewService.new(pay_period: run.adjustment_pay_period, source: source,
                    supplemental_payload: run.batch_payload).call
                  result = ApplyImportService.new(import: import, mappings: [], applied_by: actor).call
                  raise Error, result.fetch(:errors).map { |error| error.fetch(:error) }.join(". ") if result.fetch(:errors).any?
                  run.update!(applied_at: Time.current, last_error: nil)
                  run.transition!("applied", actor: actor, reason: "Recovered exact source hours imported", evidence: { "batch_id" => run.batch_payload["batch_id"] })
                end
                run
              end
            end
          rescue Error, Client::Error, ArgumentError, ActiveRecord::RecordInvalid, PayrollGoLiveGate::BlockedError => e
            failure = e
            run.reload
            run.update!(last_error: e.message)
            run.transition!("reconciliation_required", actor: actor, reason: e.message) if run.batch_payload.present? && !run.closed?
          end
        end
      end
      raise failure if failure
      run
    end
  end
end
