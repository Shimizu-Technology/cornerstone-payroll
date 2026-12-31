# frozen_string_literal: true

# Owns state transitions that change whether a payroll run is editable or
# financially final. Every public operation locks and reloads the pay-period row
# before validating state. Child mutation/import paths acquire the same row lock
# first, so commit cannot observe or finalize a partially-mutated payroll.
class PayPeriodLifecycleService
  class Error < StandardError; end
  class InvalidTransitionError < Error; end
  class EmptyPayPeriodError < Error; end
  class DocumentsBlockedError < InvalidTransitionError
    attr_reader :employees

    def initialize(message = nil, employees: [])
      @employees = employees
      super(message)
    end
  end
  class CommitConflict < Error
    attr_reader :code, :details

    def initialize(code, message, details = {})
      @code = code
      @details = details
      super(message)
    end
  end

  def initialize(pay_period:, actor:, ip_address: nil)
    @pay_period = pay_period
    @actor = actor
    @ip_address = ip_address
  end

  def approve!
    with_financial_pay_period_lock do
      CompanyFeatures.with_cache do
        validate_prior_provider_source!
        validate_current_intake!
        unless pay_period.calculated?
          raise InvalidTransitionError, "Can only approve a calculated pay period"
        end
        worksheet_drafts.guard_pending!("Approval")

        validate_go_live_gate!
        validate_run_eligibility!
        validate_expected_entries!
        validate_loan_schedule_lines!
        validate_certified_payroll!
        validate_payroll_participation!
        validate_variable_period_pay!
        validate_employee_readiness!
        validate_paycheck_input_freshness!(stage: :approve)
        validate_supplemental_withholding!
        validate_w4_review_deadlines!
        validate_employee_document_readiness!
        validate_annual_fica_context!
        validate_employer_contribution_tracking!
        validate_payment_delivery!
        validate_source_earnings!
        validate_applied_payroll_time!
        materialize_scoped_payment_delivery_methods!
        pay_period.update!(
          status: "approved",
          approved_by_id: actor&.id,
          approved_at: Time.current
        )
        source_freshness.seal!(stage: "staff_approval", actor: actor, at: pay_period.approved_at)
        PayrollReview::RevisionService.new(pay_period: pay_period, actor: actor).publish!
      end
    end

    pay_period
  rescue PayrollReview::RevisionService::Error => e
    raise InvalidTransitionError, e.message
  end

  def unapprove!(reason:, change_request_revision_id: nil)
    reason = AdminOverrideService.reason!(reason)
    with_financial_pay_period_lock do
      unless pay_period.approved?
        raise InvalidTransitionError, "Can only unapprove an approved pay period"
      end
      PayrollReview::RevisionService.new(pay_period: pay_period).verify_change_request_open!(change_request_revision_id) if change_request_revision_id.present?
      # Unapprove writes no worksheet inputs, so saved draft edits never overlap.
      worksheet_drafts.preserve_through_change!(touched: {})

      PayrollReview::RevisionService.new(pay_period: pay_period, actor: actor).withdraw!
      pay_period.update!(
        status: "calculated",
        approved_by_id: nil,
        approved_at: nil,
        unapproved_at: Time.current,
        unapproved_by_id: actor&.id
      )
      AuditLog.record!(user: actor, actor: Current.actor || AuditActor.system_job(self.class.name),
        company_id: pay_period.company_id, action: "pay_periods#unapprove",
        record_type: "PayPeriod", record_id: pay_period.id, subject_name: AuditRecordSnapshot.subject_name(pay_period),
        metadata: { reason: reason, changed_fields: [ "status" ],
          before_values: { status: "approved" }, after_values: { status: "calculated" } })
    end

    pay_period
  end

  # The commit came without file request states (an older open tab), unlike a null value.
  STATES_NOT_SENT = Object.new.freeze

  attr_reader :acknowledged_outstanding_file_requests, :acknowledged_verification_items

  def commit!(acknowledged_outstanding_file_request_ids: nil, expected_next_check_number: nil, acknowledged_verification_items: nil,
              acknowledged_outstanding_file_request_states: STATES_NOT_SENT, expected_reused_check_numbers: nil)
    acknowledgement_ids = { batch: [], entries: [] }
    created_receipt = nil
    with_financial_pay_period_lock do
      CompanyFeatures.with_cache do
        validate_prior_provider_source!
        validate_current_intake!
        unless pay_period.approved?
          raise InvalidTransitionError, "Can only commit an approved pay period"
        end
        worksheet_drafts.guard_pending!("Commit")
        if pay_period.parallel_run? || pay_period.payroll_parallel_run_review.present?
          raise InvalidTransitionError, "Parallel comparison payroll cannot be committed. Create a new live payroll after go-live approval."
        end
        validate_run_eligibility!
        validate_expected_entries!
        validate_loan_schedule_cards!
        validate_certified_payroll!
        unless pay_period.payroll_items.exists?
          raise EmptyPayPeriodError, "Cannot commit pay period with no payroll items"
        end

        validate_go_live_gate!
        validate_payroll_participation!
        validate_variable_period_pay!
        validate_employee_readiness!
        validate_paycheck_input_freshness!(stage: :commit)
        validate_supplemental_withholding!
        validate_w4_review_deadlines!
        validate_employee_document_readiness!
        validate_annual_fica_context!
        validate_employer_contribution_tracking!
        validate_client_approval!
        link_error = pay_period.client_file_link_error
        raise InvalidTransitionError, link_error if link_error

        requests = pay_period.outstanding_client_file_requests.lock.to_a
        validate_file_request_snapshot!(requests, acknowledged_outstanding_file_request_ids)
        validate_file_request_states!(requests, acknowledged_outstanding_file_request_states)
        required_verification_items = validate_verification_acknowledgements!(acknowledged_verification_items)
        PayrollSubmissions::LinkPayPeriod.for_commit!(pay_period)
        @acknowledged_outstanding_file_requests = requests.map { |request| { id: request.id, title: request.title, status: request.status } }
        validate_payment_delivery!
        validate_source_earnings!
        validate_source_freshness!
        validate_applied_payroll_time!(conflict: true)
        committed_items = pay_period.payroll_items.includes(
          :employee,
          payroll_item_deductions: :deduction_type,
          employee: { employee_loans: :loan_transactions }
        ).to_a.sort_by { |item| [ item.employee_id, item.id ] }
        reused_check_numbers = confirm_check_number_snapshot!(committed_items, expected_next_check_number, expected_reused_check_numbers)

        committed_items.each do |item|
          item.update!(payment_delivery_method: item.effective_payment_delivery_method)
        end

        validate_financial_source_correction!
        pay_period.update!(
          status: "committed",
          committed_at: Time.current,
          committed_by_id: actor&.id
        )
        source_freshness.seal!(stage: "commit", actor: actor, at: pay_period.committed_at)
        record_verification_acknowledgements!(required_verification_items)

        PortalNotifications.payroll_committed!(pay_period, actor: actor)

        apply_ytd_and_loan_effects!(committed_items)
        # A run paid before already-committed runs adds to their YTD.
        PayrollYtdSnapshotRefresh.after(pay_period: pay_period, employee_ids: committed_items.map(&:employee_id).uniq)
        PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)
        assign_check_numbers!(committed_items, reused: reused_check_numbers)
        created_receipt = create_commit_receipt! if @open_module_switches&.key?(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
        create_fit_tax_deposit_check!(committed_items) if pay_period.company.auto_create_fit_check?
        record_correction_commit! if pay_period.correction_run?
        CloseoutChecklists::RunGenerator.generate!(pay_period: pay_period, company: @locked_company, actor: actor)
        FulfillmentSteps::Generator.generate!(pay_period: pay_period, company: @locked_company,
          activations: @open_module_switches, actor: actor)
        recorded_acknowledgements = record_aire_processing_acknowledgements
        acknowledgement_ids[:batch].concat(recorded_acknowledgements[:batch])
        acknowledgement_ids[:entries].concat(recorded_acknowledgements[:entries])
      end
    end

    PortalNotifications.enqueue_commit_receipt_after_commit!(created_receipt, actor: actor) if created_receipt
    AirePayrollAcknowledgement.dispatch_pending!(ids: acknowledgement_ids[:batch]) if acknowledgement_ids[:batch].any?
    # p5.04: an empty list would sweep every pending acknowledgement, so a
    # detached-gated commit that recorded none dispatches none.
    gate = Timekeeping::Retirement::DetachedCheckCorrectionGate
    unless acknowledgement_ids[:entries].empty? && gate.flag_on? && gate.enabled_for?(pay_period.company)
      AirePayrollEntryAcknowledgement.dispatch_pending!(ids: acknowledgement_ids[:entries])
    end

    pay_period
  end

  private

  attr_reader :pay_period, :actor, :ip_address

  def validate_file_request_snapshot!(requests, acknowledged_ids)
    if acknowledged_ids.nil? && requests.any?
      raise InvalidTransitionError, "Acknowledge the outstanding client file requests by ID before committing payroll."
    end
    unless acknowledged_ids.nil? || (acknowledged_ids.is_a?(Array) && acknowledged_ids.all? { |id| id.to_s.match?(/\A[1-9]\d*\z/) })
      raise InvalidTransitionError, "Choose the outstanding client file request IDs you reviewed."
    end
    return if Array(acknowledged_ids).map(&:to_i).uniq.sort == requests.map(&:id).sort

    raise CommitConflict.new("outstanding_file_requests_changed", "The outstanding client file requests changed. Review the updated list and confirm again.")
  end

  # The state each request was shown in: its status and its version
  # (lock_version, bumped on every change to the request, including a file
  # replaced while it stays File sent, or marked wrong and sent again). An
  # older open tab sends no states and is checked by ID only, as before.
  # Anything malformed gets the same refusal as a changed list, never a 500.
  def validate_file_request_states!(requests, acknowledged_states)
    return if acknowledged_states.equal?(STATES_NOT_SENT)

    shown = parse_file_request_states(acknowledged_states)
    unchanged = shown && shown.size == requests.size && requests.all? do |request|
      state = shown[request.id]
      state && state[:status] == request.status.to_s && state[:version] == request.lock_version
    end
    return if unchanged

    raise CommitConflict.new("outstanding_file_requests_changed", "The outstanding client file requests changed. Review the updated list and confirm again.")
  end

  # { id => { status:, version: } }, or nil when any entry isn't an object
  # with a positive id, a status and a whole-number version, or an id repeats.
  def parse_file_request_states(raw)
    return nil unless raw.is_a?(Array)

    raw.each_with_object({}) do |entry, states|
      entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
      return nil unless entry.is_a?(Hash)

      entry = entry.stringify_keys
      id, status, version = entry.values_at("id", "status", "version").map(&:to_s)
      return nil unless id.match?(/\A[1-9]\d*\z/) && status.present? && version.match?(/\A\d+\z/)
      return nil if states.key?(id.to_i)

      states[id.to_i] = { status: status, version: version.to_i }
    end
  end

  def confirm_check_number_snapshot!(items, expected_next_number, expected_reuse)
    if !expected_next_number.nil? && !expected_next_number.to_s.match?(/\A[1-9]\d*\z/)
      raise InvalidTransitionError, "Choose the next check number you reviewed."
    end
    counter_changed = expected_next_number && expected_next_number.to_i != @locked_company.next_check_number
    plan = check_number_reuse_plan(items)
    reuse_changed = pay_period.correction_run? && plan != reviewed_check_number_reuse(expected_reuse)
    return plan unless counter_changed || reuse_changed

    message = if counter_changed && reuse_changed
      "The next check number and the numbers this payroll can reuse changed. Review the updated numbers and confirm again."
    elsif reuse_changed
      "The check numbers this payroll can reuse changed. Review the updated numbers and confirm again."
    else
      "The next check number changed. Review the updated number and confirm again."
    end
    details = reuse_changed ? { reused_check_numbers_changed: true } : {}
    raise CommitConflict.new("check_number_changed", message, details)
  end

  def check_number_reuse_plan(items)
    return {} unless pay_period.correction_run?

    CheckWriteLock.lock!(company_id: pay_period.company_id, pay_period_ids: [ pay_period.id ])
    ActiveRecord::Base.uncached { CheckNumberReleaseReuse.plan(pay_period, items) }
  end

  def reviewed_check_number_reuse(raw)
    return {} if raw.nil?
    return nil unless raw.is_a?(Array)

    raw.each_with_object({}) do |row, numbers|
      row = row.to_unsafe_h if row.respond_to?(:to_unsafe_h)
      return nil unless row.is_a?(Hash)

      id, number = row.stringify_keys.values_at("payroll_item_id", "check_number")
      return nil unless id.to_s.match?(/\A[1-9]\d*\z/) && number.is_a?(String) && number.present? && !numbers.key?(id.to_i)

      numbers[id.to_i] = number
    end
  end

  def validate_run_eligibility!
    workers = PayrollRunEligibility.new(pay_period).payload
    return if workers.empty?

    raise InvalidTransitionError, "Resolve ineligible workers before approval or commit: #{workers.pluck(:reason).join('; ')}. Remove them from this run or reactivate them."
  end

  def validate_expected_entries!
    outstanding = PayrollExpectedEntries.new(pay_period).payload[:outstanding]
    return if outstanding.empty?

    raise InvalidTransitionError, "Resolve expected entries before approval or commit: #{outstanding.join('; ')}."
  end

  # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5: approve refuses a run with
  # a scheduled-loan question or hard blocker, then checks the saved lines
  # against a fresh computation (commit step 1, without the loan locks).
  def validate_loan_schedule_lines!
    validate_loan_schedule_cards!
    LoanSchedules::CommitEffects.new(pay_period).validate!
  rescue LoanSchedules::CommitEffects::Changed, ArgumentError => e
    raise InvalidTransitionError, e.message
  end

  # docs/certified-payroll/CALCULATION_DESIGN.md §5.4: the certified money
  # gate, under the lifecycle locks. Not a readiness item, so no override
  # lifts it. Runs of companies without certified data return at once.
  def validate_certified_payroll!
    CertifiedPayroll::FinalGate.new(pay_period: pay_period, error_class: InvalidTransitionError).check!
  end

  def validate_loan_schedule_cards!
    blocked = PayrollItemLoanScheduleLine.where(pay_period_id: pay_period.id, slot_status: %w[needs_review blocked])
    return unless blocked.exists?

    messages = LoanSchedules::RunBoard.new(pay_period).blocking_messages
    messages = [ "Scheduled loan deductions need review on this payroll." ] if messages.empty?
    raise InvalidTransitionError, "Resolve scheduled loan deductions before approval or commit: #{messages.join(' ')}"
  end

  def validate_employer_contribution_tracking!
    pay_period.payroll_items.financially_reportable.each do |item|
      if item.payroll_item_field_entries.any? { |row| row.active? && row.employer_contribution? && row.amount.to_d.nonzero? && row.metadata.to_h.dig(PayrollComponentMirrors::IDENTITY_KEY, "version") != 1 }
        raise PayrollComponentMirrors::AmbiguousHistoryError
      end
      PayrollEmployerContributions.sources(item)
      PayrollInsuranceComponents.scalar_amount(item)
    end
  rescue PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError
    raise InvalidTransitionError, "Recalculate this payroll — it was calculated before employer contribution tracking was added"
  end

  def validate_annual_fica_context!
    items = pay_period.payroll_items.financially_reportable.includes(:employee).reject { |item| item.employment_type == "contractor" }
    contexts = EmployeeYearFicaContext.batch(company: pay_period.company, employees: items.map(&:employee),
      year: pay_period.pay_date.year, excluding_pay_period_id: pay_period.id)
    items.each do |item|
      stored = item.tax_rule_snapshot.to_h["annual_fica_context"]
      raise InvalidTransitionError, EmployeeYearFicaContext::MISSING_MESSAGE unless stored
      next if stored == contexts.fetch(item.employee_id).snapshot_for(item, lock_rules: true)

      raise InvalidTransitionError, EmployeeYearFicaContext::STALE_MESSAGE
    end
  rescue EmployeeYearFicaContext::UnreconciledLedgerError
    raise InvalidTransitionError, EmployeeYearFicaContext::STALE_MESSAGE
  end

  def validate_source_earnings!
    pay_period.payroll_items.financially_reportable.preload(employee: :employee_compensation_changes).each do |item|
      TimeTracking::SourceEarningsConservation.validate!(item, calculated: true, employee: item.employee)
    end
  rescue ArgumentError => e
    raise InvalidTransitionError, e.message
  end

  def validate_payroll_participation!
    items = pay_period.payroll_items.financially_reportable.includes(:employee).to_a
    raise EmptyPayPeriodError, "Cannot finalize a pay period with no payroll items" if items.empty?

    invalid = items.reject { |item| PayrollItemActivity.classify(item) == :active }
    return if invalid.empty?

    names = invalid.map(&:employee_full_name).sort.to_sentence
    verb = invalid.one? ? "has" : "have"
    raise InvalidTransitionError,
          "#{names} #{verb} no confirmed payroll activity. Remove these rows or enter their pay before approval."
  end

  def validate_payment_delivery!
    items = pay_period.payroll_items.includes(:employee).to_a
    numbered_direct_deposits = items.select do |item|
      !item.voided? && item.net_pay.to_d.positive? &&
        item.effective_payment_delivery_method == "direct_deposit" && item.check_number.present?
    end
    return if numbered_direct_deposits.empty?

    names = numbered_direct_deposits.map { |item| item.employee.full_name }.sort.to_sentence
    raise InvalidTransitionError, "Remove draft check numbers for direct-deposit employees before approving payroll for #{names}."
  end

  def validate_prior_provider_source!
    if pay_period.paid_prior_provider_source?
      raise InvalidTransitionError, "Prior-provider source payroll was already paid; reconcile and convert it as history instead of approving or committing it"
    end
    if pay_period.unresolved_prior_provider_history?
      raise InvalidTransitionError, "Record and activate replacement prior-provider history before live payroll; the previous history was undone"
    end
  end

  def with_financial_pay_period_lock
    ModuleSwitch.with_open_locks(
      pay_period.company,
      ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
      organization_lock: "FOR SHARE"
    ) do |locked|
      @locked_company = locked.fetch(:company)
      @open_module_switches = locked.fetch(:activations)
      pay_period.lock!
      @worksheet_drafts = PayPeriodWorksheetDrafts.new(pay_period: pay_period,
        firm_ops_on: @open_module_switches.key?(ModuleSwitch::FIRM_OPS_KEY), actor: actor)
      yield
    end
  end

  def worksheet_drafts
    @worksheet_drafts
  end

  def validate_variable_period_pay!
    missing = pay_period.payroll_items.financially_reportable.includes(:employee).select do |item|
      item.variable_salary_missing?(use_calculation_snapshot: true)
    end
    return if missing.empty?

    names = missing.map(&:employee_full_name).join(", ")
    raise InvalidTransitionError, "Enter Pay this period and recalculate payroll for #{names} before approval or commit. Recurring bonuses do not replace period pay."
  end

  def validate_current_intake!
    if pay_period.pending_portal_submission?
      raise InvalidTransitionError, "Review the pending portal revision: import it or record a source disposition before approval or commit."
    end
    return unless pay_period.intake_stale?

    raise InvalidTransitionError,
          "Payroll source revision changed after calculation. Apply the current source package and recalculate before approval or commit."
  end

  def source_freshness
    @source_freshness ||= PayrollSourceFreshness.new(pay_period)
  end

  # A material native time change since approval blocks commit until payroll
  # is recalculated and approved again, or an approved plan pays the change.
  def validate_source_freshness!
    source_freshness.verify_for_commit!
  rescue PayrollSourceFreshness::StaleError => e
    raise CommitConflict.new(e.code, e.message, e.details)
  end

  # Payroll time hours must still match the native time they were applied from
  # and stay authorized, at approval and again at commit.
  def validate_applied_payroll_time!(conflict: false)
    source_freshness.verify_applied_payroll_time!
  rescue PayrollSourceFreshness::StaleError => e
    raise CommitConflict.new(e.code, e.message, e.details) if conflict

    raise InvalidTransitionError, e.message
  end

  def validate_client_approval!
    PayrollReview::RevisionService.new(pay_period: pay_period, actor: actor).verify_required_approval!
  rescue PayrollReview::RevisionService::Error => e
    raise InvalidTransitionError, e.message
  end

  def validate_w4_review_deadlines!
    overdue = W4PendingReview.for_run(pay_period).select { |entry| entry.due_on <= pay_period.pay_date }
    return if overdue.empty?

    raise InvalidTransitionError, overdue.map(&:overdue_message).join(" ")
  end

  def validate_employee_document_readiness!
    EmployeeDocumentReadiness.require_payroll_ready!(pay_period)
  rescue EmployeeDocumentReadiness::BlockedError => e
    raise DocumentsBlockedError.new(e.message, employees: e.employees)
  end

  def validate_employee_readiness!
    items = pay_period.payroll_items.financially_reportable
      .joins(:employee)
      .where(employees: { readiness_gate_enforced: true })
      .includes(
        :correction_for_payroll_item,
        :financial_correction_origin_item,
        employee: [
          :employee_compensation_changes,
          :employee_wage_rates,
          :employee_wage_rate_versions,
          :employee_w4_elections,
          :employee_status_events,
          :employee_readiness_overrides
        ]
      ).order(:id).to_a
    return if items.empty?

    blocked = items.filter_map do |item|
      employee = item.employee
      next unless employee&.readiness_gate_enforced?

      blocker = PayrollReadinessPolicy.readiness_blocker_for(
        pay_period: pay_period,
        employee: employee,
        payroll_item: item
      )
      next unless blocker

      "#{employee.full_name} — #{blocker.reason}"
    end
    return if blocked.empty?

    raise InvalidTransitionError, "Complete employee setup or grant an organization-admin override before approving or committing payroll: #{blocked.join('; ')}"
  end

  def validate_paycheck_input_freshness!(stage:)
    stale = PayrollReadinessPolicy.stale_calculation_employees_for(pay_period, stage: stage)
    return if stale.empty?

    names = stale.map { |entry| entry.fetch(:name) }.uniq.join(", ")
    raise InvalidTransitionError, "#{PayrollReadinessPolicy::STALE_ERROR_PREFIX}: #{names}."
  end

  # Aggregate withholding and the $1M limit read other paychecks, so a change
  # to one after calculation needs a recalculation; and a supplemental
  # payment taxed on its own (it may withhold $0) needs a reviewed warning.
  def validate_supplemental_withholding!
    stale = SupplementalWithholding.stale_items(pay_period)
    if stale.any?
      names = stale.map { |item| item.employee.full_name }.uniq.join(", ")
      raise InvalidTransitionError, "#{PayrollReadinessPolicy::STALE_ERROR_PREFIX}: #{names}. " \
        "A regular paycheck or earlier supplemental pay this bonus withholding used has changed."
    end
    return unless SupplementalWithholding.applies_to_run?(pay_period)

    logs = AuditLog.where(company_id: pay_period.company_id, record_type: "pay_periods", record_id: pay_period.id,
      action: PayrollWageWarnings::REVIEW_ACTION).to_a
    unreviewed = PayrollWageWarnings.new(pay_period).warnings(audit_logs: logs).select do |warning|
      warning.fetch(:code) == PayrollWageWarnings::SUPPLEMENTAL_STANDALONE && warning[:review].nil?
    end
    return if unreviewed.empty?

    raise InvalidTransitionError, "Review the bonus withholding warnings first: #{unreviewed.map { |warning| warning.fetch(:message) }.join(' ')}"
  end

  def materialize_scoped_payment_delivery_methods!
    client_managed = CompanyFeatures.for(pay_period.company).client_managed_employee_lifecycle?
    scope = pay_period.payroll_items.financially_reportable.where(payment_delivery_method: nil)
    scope = scope.joins(:employee).where(employees: { readiness_gate_enforced: true }) unless client_managed

    items = scope.includes(:employee).order(:id).to_a
    items.each do |item|
      next unless PayrollReadinessPolicy.fingerprint_scoped?(employee: item.employee, pay_period: pay_period, client_managed: client_managed)

      resolved = item.effective_payment_delivery_method
      updates = { payment_delivery_method: resolved }
      snapshot = item.calculation_context_snapshot.to_h
      if snapshot.key?("paycheck_input_fingerprint") && snapshot["item_payment_delivery_method"] != resolved
        updates[:calculation_context_snapshot] = snapshot.merge("item_payment_delivery_method" => resolved)
      end
      item.update!(updates)
    end
  end

  def validate_verification_acknowledgements!(acknowledged_items)
    required_items = PayPeriodUnverifiedChanges.new(pay_period).relation.lock.includes(:employee).to_a
    if required_items.empty?
      if acknowledged_items.present?
        raise CommitConflict.new(
          "unverified_changes_changed",
          "Unverified employee changes were resolved or updated. Review the updated details and confirm again."
        )
      end
      return []
    end

    if actor.nil?
      raise InvalidTransitionError, "An authenticated staff user is required to acknowledge unverified employee changes."
    end

    submitted = normalize_acknowledged_verification_items(acknowledged_items)
    required_pairs = required_items.map { |item| [ item.id, item.updated_at.utc.iso8601(6) ] }.sort

    if submitted.nil? || submitted.size != required_items.size || submitted.uniq.sort != required_pairs
      raise CommitConflict.new(
        "unverified_changes_changed",
        "Unverified employee changes were added or updated. Review every item and confirm again."
      )
    end

    required_items
  end

  def normalize_acknowledged_verification_items(raw)
    return nil unless raw.is_a?(Array)

    raw.map do |entry|
      hash = if entry.respond_to?(:to_unsafe_h)
        entry.to_unsafe_h.stringify_keys
      elsif entry.is_a?(Hash)
        entry.stringify_keys
      else
        return nil
      end

      id_str = hash["id"].to_s
      updated_at_str = hash["updated_at"].to_s
      return nil unless id_str.match?(/\A[1-9]\d*\z/) && updated_at_str.present?

      parsed_time = Time.iso8601(updated_at_str).utc.iso8601(6)
      [ id_str.to_i, parsed_time ]
    rescue ArgumentError
      return nil
    end
  end

  def record_verification_acknowledgements!(items)
    @acknowledged_verification_items = []
    return if items.empty?

    acknowledged_at = pay_period.committed_at || Time.current
    items.each do |item|
      PayPeriodVerificationAcknowledgement.create!(
        company_id: pay_period.company_id,
        pay_period_id: pay_period.id,
        employee_verification_item_id: item.id,
        employee_id: item.employee_id,
        acknowledged_by_id: actor.id,
        acknowledged_at: acknowledged_at,
        item_status_snapshot: item.status,
        item_updated_at_snapshot: item.updated_at
      )
      @acknowledged_verification_items << {
        id: item.id,
        employee_id: item.employee_id,
        event_kind: item.event_kind,
        status: item.status,
        updated_at: item.updated_at.utc.iso8601(6)
      }
    end
  end

  def validate_go_live_gate!
    PayrollGoLiveGate.new(company: pay_period.company, pay_date: pay_period.pay_date)
      .require_live_payroll!(parallel_run: pay_period.parallel_run?)
  rescue PayrollGoLiveGate::BlockedError => e
    raise InvalidTransitionError, e.message
  end

  def validate_financial_source_correction!
    TimeTracking::FinancialCorrectionService.new(pay_period: pay_period, actor: actor).validate_before_commit!
  rescue TimeTracking::FinancialCorrectionService::Error => e
    raise InvalidTransitionError, e.message
  end

  def record_financial_source_correction!
    TimeTracking::FinancialCorrectionService.new(pay_period: pay_period, actor: actor).record_commit!
  rescue TimeTracking::FinancialCorrectionService::Error => e
    raise InvalidTransitionError, e.message
  end

  def record_aire_processing_acknowledgements
    if pay_period.company.demo?
      # p5.04: a demo's detached correction still records its locally
      # accepted corrected-hours links; nothing is ever sent from a demo.
      gate = Timekeeping::Retirement::DetachedCheckCorrectionGate
      record_financial_source_correction! if gate.flag_on? && gate.enabled_for?(pay_period.company)
      return { batch: [], entries: [] }
    end

    result = { batch: [], entries: record_financial_source_correction!.map(&:id) }
    pay_period.time_tracking_imports.includes(:time_tracking_source).where(status: "applied").find_each do |import|
      next unless import.finalized_batch?

      result[:batch] << AirePayrollAcknowledgement.record!(
        time_tracking_import: import,
        status: "committed",
        occurred_at: pay_period.committed_at
      ).id unless import.supplemental_batch?
      result[:entries].concat(
        AirePayrollEntryAcknowledgement.record_for_import!(
          time_tracking_import: import,
          status: "committed",
          occurred_at: pay_period.committed_at
        ).map(&:id)
      )
    end
    result
  end

  def apply_ytd_and_loan_effects!(committed_items)
    year = pay_period.pay_date.year
    employee_ids = committed_items.map(&:employee_id).uniq
    employee_ytds = EmployeeYtdTotal.where(employee_id: employee_ids, year: year).index_by(&:employee_id)
    employee_ids.each do |employee_id|
      employee_ytds[employee_id] ||= EmployeeYtdTotal.create_or_find_by!(employee_id: employee_id, year: year)
    end
    company_ytd = CompanyYtdTotal.find_by(company_id: pay_period.company_id, year: year) ||
      CompanyYtdTotal.create_or_find_by!(company_id: pay_period.company_id, year: year)

    # Acquire every shared aggregate row before applying any effect. If the
    # company row were locked between employee rows, two different pay periods
    # with overlapping employee sets could deadlock (employee A -> company ->
    # employee B versus employee B -> company). This global order also matches
    # pay-period voids.
    employee_ytds.values.sort_by(&:employee_id).each(&:lock!)
    company_ytd.lock!
    EmployeeLoan.where(employee_id: employee_ids).order(:employee_id, :id).lock.load
    # Scheduled loans (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5): step 1
    # checks every line under these locks, step 2 writes the dues; each
    # paycheck's payments then use the checked lines.
    schedule_lines = begin
      LoanSchedules::CommitEffects.new(pay_period).apply!
    rescue LoanSchedules::CommitEffects::Changed, ArgumentError => e
      raise InvalidTransitionError, e.message
    end

    committed_items.each do |item|
      PayrollCalculator.for(item.employee, item).apply_loan_payments!(actor: actor, schedule_lines: schedule_lines.fetch(item.id, {}))
      employee_ytds.fetch(item.employee_id).add_payroll_item!(item)
      company_ytd.add_payroll_item!(item)
    end
  end

  # Numbers typed on draft paychecks are kept at commit, so they follow the
  # rules of every other assignment, by number identity: not on two
  # paychecks, never a voided or replaced check's number, never one another
  # check carries.
  def validate_typed_check_numbers!(committed_items)
    typed = committed_items.select { |item| item.effective_payment_delivery_method == "paper_check" && item.check_number.present? }
    return if typed.empty?

    repeated = typed.group_by { |item| CheckNumberIdentity.normalize(item.check_number) }.values.find { |rows| rows.size > 1 }
    raise InvalidTransitionError, "Check number #{repeated.first.check_number} is on more than one paycheck in this payroll" if repeated

    number, reason = pay_period.company.check_number_conflicts(typed.map(&:check_number), excluding_payroll_item_ids: typed.map(&:id)).first
    return unless reason

    raise InvalidTransitionError, Company.retired_check_number_message(number) if reason == :retired

    raise InvalidTransitionError, "Check number #{number} is already used by another check. Change it before committing."
  end

  def assign_check_numbers!(committed_items, reused:)
    validate_typed_check_numbers!(committed_items)
    unassigned = committed_items.select do |item|
      item.effective_payment_delivery_method == "paper_check" && item.check_number.nil? && item.net_pay.to_d.positive?
    end
    return if unassigned.empty?

    unassigned.each do |item|
      item.update!(check_number: reused.fetch(item.id)) if reused.key?(item.id)
    end
    pay_period.company.assign_check_numbers!(unassigned.reject { |item| reused.key?(item.id) })
    assigned_items = PayrollItem.where(id: unassigned.map(&:id)).where.not(check_number: nil).pluck(:id, :check_number)
    return if assigned_items.empty?

    now = Time.current
    actor_id = actor&.persisted? ? actor.id : nil
    CheckEvent.insert_all!(
      assigned_items.map do |item_id, check_number|
        {
          payroll_item_id: item_id,
          company_id: pay_period.company_id,
          user_id: actor_id,
          event_type: "assigned",
          check_number: check_number,
          reason: "Assigned when pay period was committed",
          ip_address: ip_address,
          effective_on: PayrollBusinessClock.today,
          details: {},
          created_at: now,
          updated_at: now
        }
      end
    )
  rescue ActiveRecord::StatementInvalid => e
    Rails.logger.error("PayPeriodLifecycleService check assignment audit failed: #{e.message}")
    raise Error, "An error occurred recording check assignment audit events; the pay period commit was rolled back in full. Please retry committing this pay period."
  end

  def create_fit_tax_deposit_check!(items)
    return if pay_period.company.legacy_demo?
    return if NonEmployeeCheck.exists?(
      pay_period: pay_period,
      company_id: pay_period.company_id,
      auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
      voided: false
    )

    w2_items = items.reject { |item| item.employment_type == "contractor" || !item.payroll_included? }
    total_fit = w2_items.sum(&:total_income_tax_withheld)
    return unless total_fit.positive?

    NonEmployeeCheck.transaction(requires_new: true) do
      check = NonEmployeeCheck.create!(
        pay_period: pay_period,
        company_id: pay_period.company_id,
        payable_to: "Treasurer of Guam",
        amount: total_fit,
        # A draft: the check number is confirmed before printing (Checks &
        # payments Phase B), so commit never uses a number nobody saw.
        check_number: nil,
        check_type: "tax_deposit",
        auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
        payment_period_type: "pay_period",
        payment_date: pay_period.pay_date,
        memo: "FIT Withholding · PPE #{pay_period.end_date.strftime('%m/%d/%Y')} · Form 500",
        description: "Auto-generated Federal Income Tax deposit (remit to Guam DRT via Form 500)",
        created_by: actor
      )
      PayrollLiabilityFitPaymentConnector.connect!(
        non_employee_check: check,
        pay_period: pay_period,
        actor: actor
      )
    end
  rescue ActiveRecord::RecordNotUnique
    # The unique-per-period index is a final idempotency backstop.
  rescue PayrollLiabilityCheckAllocationService::Error => e
    raise Error, "FIT payment could not be connected to its payroll liabilities: #{e.message}"
  end

  def record_correction_commit!
    PayPeriodCorrectionService.record_correction_committed!(
      pay_period: pay_period,
      actor: actor
    )
  end

  def create_commit_receipt!
    run_kind = pay_period.supplemental? ? "corrective_paycheck" : (pay_period.off_cycle? ? "off_cycle" : "regular")
    PayrollRunReceipts::Generator.create!(
      pay_period: pay_period,
      run_kind: run_kind,
      issued_at: pay_period.committed_at || Time.current,
      enqueue_staff_notification: !pay_period.company.practice_copy?
    )
  end
end
