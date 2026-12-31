# frozen_string_literal: true

class PayPeriod < ApplicationRecord
  include TracksRecordCreation

  # The company moved to another organization while with_financial_lock waited.
  class OrganizationChanged < StandardError; end
  # A finalized run's calculation and approval are history (invalidate_calculation!).
  class FinalizedRunError < StandardError; end

  belongs_to :created_by, class_name: "User", optional: true

  # Retired: tax_sync_status, tax_sync_attempts, tax_sync_last_error,
  # tax_synced_at and tax_sync_idempotency_key belonged to the removed push of
  # committed payroll to Cornerstone Tax (PayrollTaxSyncService). Nothing reads
  # or writes them now. They stay in the table, still mapped, because evidence
  # checksums hash full PayPeriod attributes; drop them in a dedicated
  # migration that accounts for that.

  # Operational columns added after evidence checksums were first stored. They
  # change without changing payroll, so every full-attribute digest skips them.
  EVIDENCE_EXCLUDED_COLUMNS = %w[rollback_review_required worksheet_revision].freeze

  # CPR-71: correction lifecycle
  CORRECTION_STATUSES = %w[voided correction].freeze

  # Cycle distinguishes regular pay periods from supplemental periods that
  # exist solely to carry a single-employee corrective paycheck. A
  # supplemental is a real reportable period (it gets its own check #s,
  # tax sync, FIT auto-deposit, transmittal, etc.) but is *linked* to the
  # original period via corrects_pay_period_id so the UI can surface it
  # inline on the original period's detail page. Supplementals have
  # correction_status NULL — they are NOT part of CPR-71's void+redo
  # correction chain.
  CYCLES = %w[regular supplemental].freeze
  RUN_PURPOSES = %w[regular off_cycle_tips bonus commission correction final adjustment].freeze
  # Runs that pay a one-time amount rather than hours worked, so their pay
  # period may be a single day (the day the bonus or tips are paid).
  SINGLE_DAY_RUN_PURPOSES = %w[bonus commission off_cycle_tips].freeze
  RUN_PURPOSE_SOURCES = %w[operator_selected system_correction production_migration legacy_system_default].freeze
  TEST_WORKSPACE_ROLES = %w[baseline practice].freeze
  PROMOTION_PAYMENT_DISPOSITIONS = %w[record_only process_in_cornerstone].freeze

  belongs_to :company
  belongs_to :retired_to_historical_import_batch, class_name: "HistoricalImportBatch", optional: true
  belongs_to :company_pay_schedule, optional: true
  belongs_to :company_workweek, optional: true
  belongs_to :intake_stale_session, class_name: "PayrollIntakeSession", optional: true
  belongs_to :test_workspace_source_pay_period,
             class_name: "PayPeriod",
             optional: true,
             inverse_of: :training_replay_copies
  belongs_to :promotion_source_pay_period,
             class_name: "PayPeriod",
             optional: true,
             inverse_of: :promoted_live_copies
  belongs_to :promoted_payment_prepared_by,
             class_name: "User",
             optional: true
  belongs_to :supplemental_withholding_method_set_by,
             class_name: "User",
             optional: true
  has_many :training_replay_copies,
           class_name: "PayPeriod",
           foreign_key: :test_workspace_source_pay_period_id,
           inverse_of: :test_workspace_source_pay_period,
           dependent: :restrict_with_error
  has_many :promoted_live_copies,
           class_name: "PayPeriod",
           foreign_key: :promotion_source_pay_period_id,
           inverse_of: :promotion_source_pay_period,
           dependent: :restrict_with_error
  has_one :aire_payroll_calendar_period, dependent: :restrict_with_error
  has_many :aire_payroll_cutoff_overrides, dependent: :restrict_with_error
  has_one :late_hours_run, class_name: "TimeTrackingLateHoursRun", foreign_key: :adjustment_pay_period_id, dependent: :restrict_with_error
  has_many :origin_late_hours_runs, class_name: "TimeTrackingLateHoursRun", foreign_key: :origin_pay_period_id, dependent: :restrict_with_error
  has_many :time_tracking_manual_allocations, dependent: :restrict_with_error
  has_many :accounting_handoff_measurements, dependent: :restrict_with_error
  has_many :time_tracking_classification_reconciliations, dependent: :restrict_with_error
  # Source rows reference payroll items; remove them first, newest revision first.
  has_many :payroll_intake_sessions, -> { order(package_revision: :desc) }, dependent: :destroy
  has_many :payroll_items, dependent: :destroy
  # After payroll_items, so the items' schedule lines (which reference these
  # decisions) are deleted first (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md R2-N2).
  has_many :loan_schedule_decisions, class_name: "PayPeriodLoanScheduleDecision", dependent: :delete_all
  # Certified payroll hours input (CP-1.1); a period with entries is kept until they are removed.
  has_many :certified_payroll_time_entries, dependent: :restrict_with_error
  has_many :pay_period_excluded_employees, dependent: :destroy
  has_many :excluded_employees, through: :pay_period_excluded_employees, source: :employee
  has_many :pay_period_verification_acknowledgements, dependent: :restrict_with_error
  has_many :pay_period_fulfillment_steps, dependent: :restrict_with_error
  has_many :employee_readiness_overrides, dependent: :restrict_with_error
  has_many :time_tracking_imports, dependent: :destroy
  has_many :payroll_review_packages, dependent: :destroy
  has_one :payroll_run_receipt, dependent: :restrict_with_error
  has_many :check_catch_ups, dependent: :restrict_with_error
  has_many :non_employee_checks, dependent: :destroy
  has_many :check_print_runs, dependent: :restrict_with_error
  has_many :check_print_generations, dependent: :restrict_with_error
  has_one :training_replay_benchmark, dependent: :restrict_with_error
  has_many :check_reconciliation_events, dependent: :restrict_with_error
  has_many :loan_transactions, dependent: :nullify
  has_one :transmittal, dependent: :destroy
  has_one :general_transmittal, dependent: :restrict_with_error
  has_one :check_signoff_sheet, dependent: :destroy
  has_one :form500_filing, dependent: :destroy
  has_many :payroll_liability_postings, dependent: :restrict_with_error
  has_many :payroll_liability_obligation_due_dates, dependent: :restrict_with_error
  has_one :payroll_parallel_run_review, dependent: :restrict_with_error
  has_many :native_time_pay_applications, dependent: :restrict_with_error
  has_one :worksheet_draft, class_name: "PayPeriodWorksheetDraft", inverse_of: :pay_period, dependent: :delete

  # Corrective paycheck linkage — original ←──── supplemental
  # A regular period may have many supplementals (one per correction).
  belongs_to :corrects_pay_period,
             class_name: "PayPeriod",
             foreign_key: :corrects_pay_period_id,
             optional: true,
             inverse_of: :supplemental_pay_periods
  has_many :supplemental_pay_periods,
           -> { where(cycle: "supplemental").order(:pay_date, :id) },
           class_name: "PayPeriod",
           foreign_key: :corrects_pay_period_id,
           inverse_of: :corrects_pay_period,
           dependent: :restrict_with_error

  # CPR-71: correction chain associations
  belongs_to :source_pay_period,
             class_name: "PayPeriod",
             foreign_key: :source_pay_period_id,
             optional: true
  belongs_to :superseded_by,
             class_name: "PayPeriod",
             foreign_key: :superseded_by_id,
             optional: true
  belongs_to :voided_by,
             class_name: "User",
             foreign_key: :voided_by_id,
             optional: true

  # A voided period may have one correction run that supersedes it.
  has_one :correction_run,
          -> { where(correction_status: "correction").order(id: :desc) },
          class_name: "PayPeriod",
          foreign_key: :source_pay_period_id,
          inverse_of: :source_pay_period

  # CPR-71: correction audit trail
  has_many :correction_events,
           class_name: "PayPeriodCorrectionEvent",
           dependent: :restrict_with_error

  validates :start_date, presence: true
  validates :end_date, presence: true
  validates :pay_date, presence: true
  validates :status, inclusion: { in: %w[draft calculated approved committed retired_history] }
  validates :correction_status,
            inclusion: { in: CORRECTION_STATUSES },
            allow_nil: true
  validates :source_pay_period_id,
            presence: true,
            if: :correction_run?
  validates :cycle, inclusion: { in: CYCLES }
  validates :run_purpose, inclusion: { in: RUN_PURPOSES }
  validates :run_purpose_source, inclusion: { in: RUN_PURPOSE_SOURCES }
  validates :supplemental_withholding_method, inclusion: { in: SupplementalWithholding::METHODS }, allow_nil: true
  validates :supplemental_withholding_method_reason, presence: true, length: { maximum: 1_000 },
            if: -> { supplemental_withholding_method.present? }
  validates :supplemental_withholding_method_reason, absence: true, unless: -> { supplemental_withholding_method.present? }
  validates :test_workspace_role, inclusion: { in: TEST_WORKSPACE_ROLES }, allow_nil: true
  validates :promotion_payment_disposition,
            inclusion: { in: PROMOTION_PAYMENT_DISPOSITIONS },
            allow_nil: true
  validates :corrects_pay_period_id,
            presence: true,
            if: :supplemental?
  validate :portal_source_review_complete
  validate :late_hours_import_complete
  validate :aire_lock_reopen_settled_before_commit
  validate :verified_tax_year_for_finalization

  def portal_source_review_complete
    return unless persisted? && will_save_change_to_status? && status.in?(%w[calculated approved committed])
    return unless pending_portal_submission?

    errors.add(:base, "Review the pending portal revision: import it or record a source disposition before calculation, approval or commit")
  end

  def late_hours_import_complete
    return unless will_save_change_to_status? && status.in?(%w[calculated approved committed])
    run = TimeTrackingLateHoursRun.find_by(adjustment_pay_period_id: id) if persisted? && run_purpose == "adjustment"
    return unless run && run.applied_at.blank?

    errors.add(:base, "Finish importing the reserved late hours before calculating or finalizing this adjustment")
  end

  # A reopen of the AIRE lock replaces the batch these hours came from. Until
  # AIRE confirms or refuses it, the hours may still change, so the pay run
  # can't be committed. A reopen that couldn't finish (blocked) holds it too,
  # until it is reconciled with AIRE. Commit holds this row's lock, as does
  # AirePayrollCalendar::LockReopen, so the two never interleave.
  def aire_lock_reopen_settled_before_commit
    return unless persisted? && will_save_change_to_status? && status == "committed"

    # Loaded fresh so its pay period is the saved row, not this unsaved one.
    calendar_period = AirePayrollCalendarPeriod.find_by(pay_period_id: id)
    return unless calendar_period

    states = calendar_period.lock_reopens.map(&:reopen_state)
    if states.include?("pending")
      errors.add(:base, "A reopen of this period's time tracking lock is still on its way. Commit once time tracking confirms or refuses it.")
    elsif states.include?("blocked")
      errors.add(:base, "The last reopen of this period's time tracking lock couldn't finish. Ask Cornerstone to check it with time tracking before committing.")
    end
  end

  def verified_tax_year_for_finalization
    return unless persisted? && will_save_change_to_status? && %w[approved committed].include?(status)
    return if pay_date.blank?
    unless AnnualTaxConfig.verified_for_year?(pay_date.year, lock: true)
      errors.add(:base, AnnualTaxConfig.unverified_message(pay_date.year))
      return
    end
    config = AnnualTaxConfig.current(pay_date.year)
    # Retained legacy years have no annual verification workflow. Their table
    # edits invalidate the year gate above; annual rules always require matching
    # calculation evidence, including ordinary live runs through 2026.
    return unless config
    verification = config&.verified_at&.utc&.iso8601(6)
    signatures = {}
    # Historical corrective entries retain the original committed rule snapshot.
    # New ordinary runs must prove which verified rules produced their money.
    stale = payroll_items.financially_reportable.any? do |item|
      next false if item.correction_entry?

      snapshot = item.tax_rule_snapshot
      status = case snapshot["engine"]
      when "annual_tax_config_v2" then snapshot["filing_status"].presence
      when "contractor_no_withholding" then :contractor
      end
      signature = signatures[status] ||= config.rules_digest(status == :contractor ? nil : status) if status
      invalid_worksheet = config.worksheet_1a_year? && (
        snapshot["tax_year"] != pay_date.year ||
        (status == :contractor) != (item.employment_type == "contractor") ||
        (status != :contractor && !GuamTaxCalculatorV2.valid_worksheet_snapshot?(snapshot))
      )
      invalid_worksheet || verification.nil? || snapshot["tax_year_verification_at"] != verification ||
        signature.nil? || snapshot["tax_year_rules_digest"] != signature
    end
    if stale
      errors.add(:base, "#{pay_date.year} tax tables were verified or changed after this payroll was calculated. Recalculate payroll before approval or commitment.")
    end
  end

  validate :end_date_after_start_date
  validate :pay_date_after_end_date
  validate :pay_date_year_keeps_check_dates, on: :update, if: :will_save_change_to_pay_date?
  validate :fixed_semimonthly_schedule_dates,
           if: -> { new_record? || will_save_change_to_start_date? || will_save_change_to_end_date? || will_save_change_to_pay_date? || will_save_change_to_company_pay_schedule_id? || will_save_change_to_run_purpose? || will_save_change_to_cycle? }
  validate :supplemental_target_must_be_regular
  validate :off_cycle_tips_excludes_base_salary
  validate :purpose_fields_change_only_in_draft
  validate :supplemental_withholding_method_changes_only_in_draft
  validate :parallel_run_marker_cannot_be_cleared
  validate :parallel_run_cannot_be_committed
  validate :intake_stale_session_matches_period
  validate :test_workspace_cannot_be_committed
  validate :training_replay_lineage_is_valid
  validate :promotion_source_is_valid
  validate :promotion_payment_disposition_matches_lineage
  validate :promoted_payment_preparation_is_complete
  validate :published_aire_cutoff_dates_are_immutable,
           on: :update,
           if: -> { will_save_change_to_start_date? || will_save_change_to_end_date? || will_save_change_to_pay_date? }
  validate :starts_after_historical_ytd_boundary,
           if: lambda {
             validation_context == :payroll_calculation ||
               new_record? ||
               will_save_change_to_start_date? ||
               will_save_change_to_pay_date? ||
               (will_save_change_to_status? && !retreating_status_transition?)
           }
  validate :uses_current_historical_ytd_revision,
           if: lambda {
             validation_context == :payroll_calculation ||
               (will_save_change_to_status? && status != "draft")
           }

  PORTAL_LINK_FIELDS = %w[cycle run_purpose correction_status start_date end_date parallel_run test_workspace_role].freeze
  before_create :lock_company_for_linking, if: :portal_submission_run?
  before_create :pin_primary_hours_source
  after_create :link_payroll_submission_period, if: :portal_submission_run?
  before_update :lock_company_for_linking, if: :portal_link_will_change?
  after_update :refresh_payroll_submission_link, if: :portal_link_changed?
  after_destroy :relink_released_submission_period

  before_validation :assign_schedule_foundation, if: :schedule_foundation_needs_refresh?
  before_validation :force_test_workspace_to_parallel
  before_update :prevent_retired_history_mutation
  before_destroy :prevent_retired_history_mutation
  before_update :guard_pending_payment_resolution
  before_update :prevent_training_baseline_mutation

  def guard_pending_payment_resolution
    return unless (changes_to_save.keys & %w[status correction_status voided_at pay_date start_date end_date superseded_by_id]).any?

    self.class.where(id: id).lock.pluck(:id)
    return unless time_tracking_manual_allocations.pending_payment_resolution.exists?

    errors.add(:base, "Reconcile the saved reported-payment match before revising or voiding this payroll. Its hours remain reserved.")
    throw :abort
  end
  before_destroy :prevent_finalized_run_deletion, prepend: true
  before_destroy :prevent_training_baseline_mutation

  def previously_approved?
    approved? || approved_at.present? || unapproved_at.present? ||
      payroll_review_packages.where.not(approved_at: nil).exists? ||
      AuditLog.where(company_id: company_id, record_type: [ "pay_periods", "PayPeriod" ], record_id: id,
        action: %w[pay_periods#approve pay_periods#unapprove]).exists?
  end

  def deletable_unapproved_run?
    status.in?(%w[draft calculated]) && committed_at.nil? && !previously_approved?
  end

  # Run before any import/source/paycheck write, and again from before_destroy.
  def ensure_deletable!
    reason = deletion_blocker
    return true unless reason

    errors.add(:base, reason)
    raise ActiveRecord::RecordNotDestroyed.new(reason, self)
  end

  def prevent_finalized_run_deletion
    reason = deletion_blocker
    if reason
      errors.add(:base, reason)
      throw :abort
    end
    @released_submission_period = PayrollSubmissions::LinkPayPeriod.release_automatic!(self)
  end

  def deletion_blocker
    return "This run was approved before. Keep it and correct it instead, or ask an admin." if previously_approved?
    unless deletable_unapproved_run?
      return "Only unapproved payroll runs that have never been committed can be deleted. Keep this run and correct it instead, or ask an admin."
    end
    if training_baseline?
      return "This run is a protected training baseline and cannot be deleted."
    end
    if payroll_review_packages.any?(&:client_review_history_unknown?)
      return "This run has older client review records with unverified sharing history. Keep it and correct it instead, or ask an admin."
    end
    if payroll_review_packages.any?(&:retained_client_evidence?)
      return "This run has client review history: it was shared for approval or has a client decision or comment. Keep it and correct it instead, or ask an admin."
    end
    deferred = PayrollIntakeRow.joins(:payroll_intake_session)
      .where(payroll_intake_sessions: { pay_period_id: id }, disposition: "deferred")
      .where.not(target_pay_period_id: [ nil, id ]).includes(:target_pay_period).order(:id).first
    if deferred
      target = deferred.target_pay_period
      return "This run has hours carried over to run ##{target.id} (#{target.start_date} to #{target.end_date}). Keep it so those hours stay recorded."
    end

    if non_employee_checks.any? { |check| check.paid_at.present? || check.printed? || check.prepared_at.present? || check.payroll_liability_check_allocations.exists? }
      return "This run has payment checks that were paid, printed, or prepared. Keep it for its payment history, or ask an admin."
    end

    if PayrollSubmissions::LinkPayPeriod.retained_selection?(self)
      return "This run has retained client file import or selection evidence. Keep it for its payroll history, or ask an admin."
    end

    # Check all declared retained associations before dependent destroy callbacks
    # can touch source documents, paychecks or their entered hours.
    retained = self.class.reflect_on_all_associations.select { |association| association.options[:dependent].in?([ :restrict_with_error, :restrict_with_exception ]) }
    # Non-FIT catch-ups name the run only through the check, even after reversal.
    if non_employee_checks.joins(:check_catch_ups).exists? || retained.any? { |reflection| association(reflection.name).scope.exists? }
      return "This run is linked to retained payroll or payment evidence. Keep it for its payroll history, or ask an admin."
    end
    if PayrollItem.reflect_on_all_associations.any? { |reflection| reflection.options[:dependent].in?([ :restrict_with_error, :restrict_with_exception ]) && payroll_items.joins(reflection.name).exists? }
      return "This run has paychecks linked to retained payroll or payment evidence. Keep it for its payroll history, or ask an admin."
    end
    nil
  end

  scope :without_training_baselines, -> { where("test_workspace_role IS NULL OR test_workspace_role != ?", "baseline") }
  scope :draft, -> { where(status: "draft") }
  scope :calculated, -> { where(status: "calculated") }
  scope :approved, -> { where(status: "approved") }
  scope :committed, -> { where(status: "committed") }
  scope :reportable_committed, -> { committed.where(correction_status: [ nil, "correction" ]) }
  # Finished payroll a client may see. A practice copy cannot commit, so its
  # copied "baseline" runs stand in for the source client's paid history.
  scope :client_finished, -> { reportable_committed.or(where(test_workspace_role: "baseline", correction_status: [ nil, "correction" ])) }
  # A practice copy cannot commit or pay anyone. Its calculated runs are
  # provisional inputs for testing reports and cumulative tax math only. A demo
  # company reports its committed runs, like a live client.
  def self.reportable_for_company(company)
    base = where(company_id: company.id, correction_status: [ nil, "correction" ])
    company.practice_copy? ? base.where(status: %w[calculated approved]) : base.committed
  end
  scope :for_year, ->(year) { where(pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31)) }
  # Dates are required for normal records; NULLS LAST is intentionally kept in
  # both directions so any legacy/malformed rows never displace real pay periods
  # at the top of operator-facing lists.
  scope :period_chronological, -> {
    order(Arel.sql("start_date ASC NULLS LAST, end_date ASC NULLS LAST, pay_date ASC NULLS LAST, id DESC"))
  }
  scope :period_reverse_chronological, -> {
    order(Arel.sql("start_date DESC NULLS LAST, end_date DESC NULLS LAST, pay_date DESC NULLS LAST, id DESC"))
  }
  # Cycle scopes
  scope :regular_cycle, -> { where(cycle: "regular") }
  scope :portal_submission_runs, -> { where(cycle: "regular", run_purpose: "regular", correction_status: nil, test_workspace_role: nil, parallel_run: false) }
  scope :supplemental_cycle, -> { where(cycle: "supplemental") }

  # CPR-71: correction scopes
  scope :voided, -> { where(correction_status: "voided") }
  scope :correction_runs, -> { where(correction_status: "correction") }
  # "Reportable" means any non-voided period in the correction chain: the original
  # run (`nil`) or a correction run. Kept separate from `reportable_committed`
  # because drafts/calculated/approved correction runs can still be editable.
  scope :reportable_periods, -> { where(correction_status: [ nil, "correction" ]) }
  # Backward-compatible alias. "Active" here means non-voided, not "original only."
  scope :active_periods, -> { reportable_periods }

  def draft?
    status == "draft"
  end

  def calculated?
    status == "calculated"
  end

  def approved?
    status == "approved"
  end

  def portal_submission_run?
    cycle == "regular" && run_purpose == "regular" && correction_status.nil? && test_workspace_role.nil? && !parallel_run?
  end

  def client_file_link_error
    period = PayrollSubmissionPeriod.find_by(company_id: company_id, pay_period_id: nil, start_date: start_date, end_date: end_date)
    return unless period

    ids = PayrollSubmissions::LinkPayPeriod.candidates(period).order(:id).pluck(:id)
    return unless ids.include?(id) && ids.many? && period.outstanding_file_requests.exists?

    "Payroll files match multiple pay runs (#{ids.join(', ')}). Open the correct run and import the files to link this period, or withdraw requests that are no longer needed before committing."
  end

  def outstanding_client_file_requests
    periods = PayrollSubmissionPeriod.where(company_id: company_id)
    unlinked = periods.find_by(pay_period_id: nil, start_date: start_date, end_date: end_date)
    linked = periods.where(pay_period_id: id)
    if unlinked && PayrollSubmissions::LinkPayPeriod.candidates(unlinked).pluck(:id) == [ id ]
      linked = linked.or(periods.where(id: unlinked.id))
    end
    PortalFileRequest.where(company_id: company_id, payroll_submission_period_id: linked.select(:id)).outstanding.order(:id)
  end

  def committed?
    status == "committed"
  end

  def migration_rehearsal?
    company&.migration_rehearsal? || false
  end

  def test_workspace?
    company&.test_workspace? || false
  end

  def training_baseline?
    test_workspace_role == "baseline"
  end

  def client_finished?
    correction_status.in?([ nil, "correction" ]) && (committed? || training_baseline?)
  end

  def client_visible?
    client_finished? || (client_payroll_approval_required? && approved? &&
      payroll_review_packages.current.where.not(published_at: nil).exists?)
  end

  def training_practice?
    test_workspace_role == "practice"
  end

  def retired_history? = status == "retired_history"

  # Reversal restores editable source evidence, never authorization to pay again.
  # Immutable onboarding evidence retains this provenance after the active link
  # is cleared, including across repeated reversal/reconversion cycles.
  def paid_prior_provider_source?
    retired_history? || (persisted? && PriorProviderHistoryOnboarding.where(company_id: company_id)
      .where("evidence->'source_run_ids' @> ?::jsonb", [ id ].to_json).exists?)
  end

  def unresolved_prior_provider_history?
    pay_date.present? && PriorProviderHistoryOnboarding.unresolved_reversed_for(company_id, tax_year: pay_date.year).exists?
  end

  # Financial writers lock Organization (FOR SHARE), then Company, then
  # PayPeriod, so entitlement writers (Organization FOR NO KEY UPDATE) and
  # compensation changes cannot race payroll reads or writes. Callers must not
  # already hold a Company lock (unless Organization FOR SHARE or stronger is
  # already held) or a weaker Organization lock.
  # FOR NO KEY UPDATE also lets foreign-key checks from source previews finish.
  def with_financial_lock(lock: true, **transaction_options)
    self.class.transaction(**transaction_options) do
      organization_id = Company.where(id: company_id).pick(:organization_id)
      OrganizationLock.acquire!(organization_id, mode: "FOR SHARE")
      locked_company = Company.lock(lock).find(company_id)
      if locked_company.organization_id != organization_id
        raise OrganizationChanged,
          "Company ##{company_id} organization changed from #{organization_id} to #{locked_company.organization_id} while acquiring locks"
      end
      lock!(lock)
      yield
    end
  end

  # Only call while holding this run's row lock (PayPeriodWorksheetDrafts.with_lock).
  def bump_worksheet_revision!
    self.class.where(id: id).update_all("worksheet_revision = worksheet_revision + 1")
    self.worksheet_revision = self.class.where(id: id).pick(:worksheet_revision)
    clear_attribute_change(:worksheet_revision)
    worksheet_revision
  end

  def can_edit?
    !committed? && !voided? && !training_baseline? && !retired_history?
  end

  def pending_portal_submission?
    linked, matching = portal_submission_candidates
    return true if linked&.pending_source_review?

    matching.any?(&:pending_source_review?)
  end

  # The client period whose files the pay run shows: the one blocking
  # calculation when there is one, so its link leads to what clears it.
  def client_submission_period
    linked, matching = portal_submission_candidates
    candidates = [ linked, *matching ].compact.uniq
    candidates.find(&:pending_source_review?) || linked || candidates.first
  end

  # Every client period this run pays: its own link, or the same dates.
  def client_submission_periods
    portal_submission_candidates.flatten.compact.uniq
  end

  def intake_stale?
    intake_stale_at.present?
  end

  def mark_intake_stale!(session:, reason:, at: Time.current)
    transaction do
      supersede_current_review_package!(reason: reason, at: at)
      update!(
        status: "draft",
        calculated_at: nil,
        calculated_by_id: nil,
        # Keep approval history so deletion stays blocked, stamped with the
        # invalidation time rather than attributed to the approver.
        unapproved_at: unapproved_at || (approved_at && at),
        approved_at: nil,
        approved_by_id: nil,
        intake_stale_at: at,
        intake_stale_reason: reason,
        intake_stale_session: session
      )
    end
  end

  def invalidate_calculation!(reason:, at: Time.current)
    # Every caller acts only on an editable run. Check the row too: a caller
    # holding a stale copy must not turn a committed run back into a draft.
    if committed? || committed_at.present? ||
      (persisted? && self.class.where(id: id).where("status = 'committed' OR committed_at IS NOT NULL").exists?)
      raise FinalizedRunError, "This payroll is finalized; its calculation can't be invalidated."
    end
    return if draft? && calculated_at.blank? && payroll_review_packages.current.none?

    transaction do
      supersede_current_review_package!(reason: reason, at: at)
      update!(
        status: "draft",
        calculated_at: nil,
        calculated_by_id: nil,
        # Keep approval history so deletion stays blocked, stamped with the
        # invalidation time rather than attributed to the approver.
        unapproved_at: unapproved_at || (approved_at && at),
        approved_at: nil,
        approved_by_id: nil
      )
      invalidate_later_rehearsal_calculations!
    end
  end

  def invalidate_later_rehearsal_calculations!
    return unless company&.practice_copy?

    company.pay_periods.without_training_baselines
      .where(status: %w[calculated approved])
      .where("pay_date > :date OR (pay_date = :date AND id > :id)", date: pay_date, id: id)
      .find_each do |later|
        later.supersede_current_review_package!(
          reason: "An earlier rehearsal run changed. Recalculate in pay-date order."
        )
        later.update!(
          status: "draft", calculated_at: nil, calculated_by_id: nil,
          unapproved_at: later.unapproved_at || (later.approved_at && Time.current),
          approved_at: nil, approved_by_id: nil
        )
      end
  end

  def supersede_current_review_package!(reason:, at: Time.current)
    payroll_review_packages.current.find_each do |review_package|
      review_package.update!(status: "superseded", superseded_at: at, supersession_reason: reason)
    end
  end

  def clear_intake_stale!
    update!(intake_stale_at: nil, intake_stale_reason: nil, intake_stale_session: nil)
  end

  def supplemental?
    cycle == "supplemental"
  end

  def regular_cycle?
    cycle == "regular"
  end

  def regular_run?
    run_purpose == "regular"
  end

  def off_cycle?
    regular_cycle? && !regular_run?
  end

  def off_cycle_tips_run?
    run_purpose == "off_cycle_tips"
  end

  # Only bonus, commission and off-cycle tips runs; regular, final and
  # adjustment runs carry hours and keep a real span, even as a correction.
  # A correction (a correction run or a corrective paycheck) keeps the dates of
  # the run it corrects, so it may be one day only when that run may, whatever
  # purpose a draft correction is changed to. A test, practice or promoted copy
  # has no link to the run it corrects, so it follows the run it was copied
  # from instead. `seen` stops a loop of links.
  def single_day_allowed?(seen = Set.new)
    return false unless run_purpose == "correction" || run_purpose.in?(SINGLE_DAY_RUN_PURPOSES)
    return true unless supplemental? || correction_run? || source_pay_period_id.present? || run_purpose == "correction"

    corrected = supplemental? ? corrects_pay_period_id : source_pay_period_id
    next_id = corrected || test_workspace_source_pay_period_id || promotion_source_pay_period_id
    return false unless next_id && next_id != id && seen.add?(next_id)

    next_run = if corrected
      supplemental? ? corrects_pay_period : source_pay_period
    else
      test_workspace_source_pay_period || promotion_source_pay_period
    end
    return false if next_run.nil? || (corrected && next_run.company_id != company_id)

    next_run.single_day_allowed?(seen)
  end

  def recurring_items_enabled?
    includes_recurring_items?
  end

  def resolved_primary_hours_source
    return primary_hours_source if primary_hours_source.present? || committed?

    company.legacy_run_hours_source || HoursSources::Configuration.new(company).primary
  end

  def resolved_company_workweek
    company_workweek || CompanyWorkweek.for_date(company_id, start_date)
  end

  def annual_fica_review(items: payroll_items.financially_reportable)
    items = items.select do |item|
      context = item.tax_rule_snapshot.to_h["annual_fica_context"]
      context.is_a?(Hash) && context["history_review_open"] == true
    end
    return if items.empty?

    ActiveRecord::Associations::Preloader.new(records: items, associations: :employee).call
    entries = items.map do |item|
      context = item.tax_rule_snapshot.fetch("annual_fica_context")
      # Keep older committed snapshots readable without reinterpreting history.
      { employee_name: item.employee.full_name, note: context["note"].presence || BelowThresholdFicaContext::NOTE }
    end
    { employee_count: items.map(&:employee_id).uniq.size, entries: entries.sort_by { |entry| [ entry[:employee_name], entry[:note] ] } }
  end

  def client_payroll_approval_required?
    client_approval_retained? || company.client_payroll_approval_required?
  end

  def annual_fica_review_note(review: annual_fica_review)
    return unless review

    review.fetch(:entries).map { |entry| "#{entry[:employee_name]}: #{entry[:note]}" }.uniq.sort.join("\n")
  end

  def compliance_warnings(fica_review_note: annual_fica_review_note, workweek: resolved_company_workweek, deduction_items: nil)
    # Deduction review warnings only guide runs that can still be calculated.
    warnings = []
    if status.in?(%w[draft calculated])
      deduction_items ||= payroll_items.includes(employee: :employee_loans)
      deduction_items.each do |item|
        item.deduction_review_warnings.each { |message| warnings << "#{item.employee.full_name}: #{message}" }
      end
    end
    warnings << fica_review_note if fica_review_note
    if workweek.nil?
      warnings << "No legal overtime workweek is configured for this pay period. Confirm the employer's workweek before relying on overtime results."
    elsif !workweek.confirmed?
      warnings << "The legal overtime workweek is still a legacy or inferred default and has not been confirmed by the employer."
    elsif workweek.starts_at_minutes.to_i != 0
      warnings << "This workweek starts outside midnight, but current date-only time records cannot apply that boundary safely."
    elsif draft? && (workweek.effective_on > start_date || (workweek.ends_on && workweek.ends_on < end_date))
      warnings << "The workweek saved on this draft does not cover the full pay period. Review the effective date in Pay Schedule & Workweek."
    end
    warnings
  end

  # Rates resolve on the period end date (M3-4), so a pay change that starts
  # inside an open period pays every hour of it at the new rate. Say so before
  # the payroll is approved instead of silently using one rate.
  def mid_period_compensation_warnings
    return [] unless run_purpose.in?(%w[regular final]) && !correction_run? && start_date && end_date && !committed?

    payroll_items.preload(employee: %i[employee_compensation_changes employee_wage_rate_versions employee_wage_rates]).filter_map do |item|
      next if item.timekeeping_source == "correction_reference"

      changes = item.employee.compensation_changes_within(start_date, end_date)
      next if changes.empty?

      dates = changes.map(&:effective_on).uniq.map(&:iso8601).join(", ")
      "#{item.employee.full_name}: pay rate changes mid-period on #{dates}. This payroll uses the rate in effect on " \
        "#{end_date.iso8601} for every hour; split the hours or move the change to #{start_date.iso8601} if part of the period uses the earlier rate."
    end
  end

  # Only regular, currently-committed, non-voided periods can be the
  # target of a corrective paycheck. (Correcting a supplemental, a voided
  # period, or a correction run is intentionally disallowed; if a
  # supplemental itself is wrong, void it through the existing
  # PayPeriodCorrectionService flow.)
  def can_issue_corrective_paycheck?
    regular_cycle? && committed? && !voided? && correction_status.nil?
  end

  # CPR-71: correction lifecycle predicates
  def voided?
    correction_status == "voided"
  end

  def correction_run?
    correction_status == "correction"
  end

  def can_void?
    committed? && !voided? && superseded_by_id.nil?
  end

  def can_create_correction_run?
    voided? && superseded_by_id.nil?
  end

  def can_delete_draft_correction_run?
    correction_run? && draft? && !correction_events.exists?
  end

  def period_description
    DateRangeLabel.join(start_date.strftime("%m/%d/%Y"), end_date.strftime("%m/%d/%Y"))
  end

  def intake_stale_session_matches_period
    return if intake_stale_session.blank?
    return if intake_stale_session.pay_period_id == id && intake_stale_session.company_id == company_id

    errors.add(:intake_stale_session, "must belong to this pay period and company")
  end

  private

  def pin_primary_hours_source
    return if committed?

    self.primary_hours_source = HoursSources::Configuration.new(Company.find(company_id)).primary
  end

  def lock_company_for_linking
    Company.lock.find(company_id)
  end

  def link_payroll_submission_period
    PayrollSubmissions::LinkPayPeriod.for_run(self)
  end

  def portal_link_will_change?
    (changes_to_save.keys & PORTAL_LINK_FIELDS).any? &&
      (portal_submission_run? || PayrollSubmissionPeriod.exists?(pay_period_id: id))
  end

  def portal_link_changed?
    (saved_changes.keys & PORTAL_LINK_FIELDS).any? &&
      (portal_submission_run? || PayrollSubmissionPeriod.exists?(pay_period_id: id))
  end

  def refresh_payroll_submission_link
    PayrollSubmissions::LinkPayPeriod.refresh_for_run(self)
  end

  def relink_released_submission_period
    PayrollSubmissions::LinkPayPeriod.call(@released_submission_period) if @released_submission_period
  end

  # A duplicate regular run cannot escape another run's pending same-date
  # source. Linked evidence remains authoritative even after run date edits.
  def portal_submission_candidates
    periods = PayrollSubmissionPeriod.where(company_id: company_id)
    linked = periods.find_by(pay_period_id: id) if persisted?
    matching = periods.where(start_date: start_date, end_date: end_date)
    return [ linked, [] ] unless portal_submission_run?

    [ linked, matching.to_a ]
  end

  def training_replay_lineage_is_valid
    if test_workspace_role.blank? != test_workspace_source_pay_period.blank?
      errors.add(:test_workspace_role, "and source pay period must be provided together")
      return
    end
    return if test_workspace_role.blank?
    return if company&.test_workspace? && (company.training_replay? || company.sandbox?) &&
      test_workspace_source_pay_period&.company_id == company.migration_source_company_id

    errors.add(:test_workspace_source_pay_period, "must belong to the test workspace's production source client")
  end

  def promotion_source_is_valid
    return if promotion_source_pay_period.blank?

    source_company = promotion_source_pay_period.company
    valid = company&.live_payroll? && source_company&.migration_rehearsal? &&
      source_company.migration_source_company_id == company_id
    errors.add(:promotion_source_pay_period, "must belong to this live client's migration rehearsal") unless valid
  end

  def promotion_payment_disposition_matches_lineage
    if promotion_source_pay_period.blank? != promotion_payment_disposition.blank?
      errors.add(:promotion_payment_disposition, "must be recorded for promoted payrolls only")
    end
  end

  def promoted_payment_preparation_is_complete
    if promoted_payment_prepared_at.blank? != promoted_payment_prepared_by.blank?
      errors.add(:promoted_payment_prepared_at, "and preparer must be recorded together")
    end
    return if promoted_payment_prepared_at.blank? || promotion_payment_disposition == "process_in_cornerstone"

    errors.add(:promoted_payment_prepared_at, "requires an unpaid Cornerstone payment disposition")
  end

  def prevent_training_baseline_mutation
    return unless training_baseline?

    errors.add(:base, "Copied payroll history is locked reference evidence")
    throw :abort
  end

  # A demo has no source client to compare against; its runs are ordinary.
  def force_test_workspace_to_parallel
    self.parallel_run = true if company&.practice_copy?
  end

  # A demo commits its own simulated payroll; every other workspace never does.
  def test_workspace_cannot_be_committed
    return unless company&.practice_copy? && status == "committed"

    errors.add(:status, "cannot be committed in a test workspace")
  end

  def parallel_run_marker_cannot_be_cleared
    if will_save_change_to_parallel_run? && parallel_run_in_database
      errors.add(:parallel_run, "cannot be cleared after this payroll is used for comparison")
    end
  end

  def parallel_run_cannot_be_committed
    return unless committed? && (parallel_run? || payroll_parallel_run_review.present?)

    errors.add(:status, "cannot be committed because this is a parallel comparison run")
  end

  def assign_schedule_foundation
    return if company_id.blank? || start_date.blank?

    self.company_pay_schedule = CompanyPaySchedule.for_date(company_id, start_date)
    self.company_workweek = CompanyWorkweek.for_date(company_id, start_date)
  end

  def schedule_foundation_needs_refresh?
    new_record? || will_save_change_to_start_date?
  end

  def off_cycle_tips_excludes_base_salary
    return unless run_purpose == "off_cycle_tips" && includes_base_salary?

    errors.add(:includes_base_salary, "must be disabled for an off-cycle tips run")
  end

  def purpose_fields_change_only_in_draft
    return unless persisted?
    return unless will_save_change_to_run_purpose? || will_save_change_to_includes_base_salary? || will_save_change_to_includes_recurring_items?
    return if status_in_database == "draft"

    errors.add(:run_purpose, "base salary, and recurring employee setup can only change while the pay period is a draft")
  end

  def supplemental_withholding_method_changes_only_in_draft
    return unless persisted? && will_save_change_to_supplemental_withholding_method?
    return if status_in_database == "draft"

    errors.add(:supplemental_withholding_method, "can only change while the pay period is a draft")
  end

  SINGLE_DAY_FIELDS = %w[company_id start_date end_date cycle run_purpose source_pay_period_id corrects_pay_period_id
    test_workspace_source_pay_period_id promotion_source_pay_period_id].freeze
  private_constant :SINGLE_DAY_FIELDS

  # A saved one-day run passed the rule already. Approving or noting it later
  # doesn't ask again: the run a copy came from is in another company, which a
  # request scoped to this one may not read.
  def single_day_already_checked?
    persisted? && (changed & SINGLE_DAY_FIELDS).empty?
  end

  def end_date_after_start_date
    return unless start_date && end_date
    return if end_date == start_date && (single_day_already_checked? || single_day_allowed?)

    if end_date < start_date
      errors.add(:end_date, "must be on or after start date")
    elsif end_date == start_date
      errors.add(:end_date, "must be after start date. Only a bonus, commission or off-cycle tips run can be a single day")
    end
  end

  def prevent_retired_history_mutation
    return unless self.class.where(id: id, status: "retired_history").exists?

    errors.add(:base, "Prior-provider source runs are retired read-only evidence; use the history reversal workflow")
    throw :abort
  end

  STATUS_PROGRESSION = { "draft" => 0, "calculated" => 1, "approved" => 2, "committed" => 3 }.freeze

  def retreating_status_transition?
    return false unless persisted? && will_save_change_to_status?
    return false if will_save_change_to_start_date? || will_save_change_to_pay_date?

    from, to = status_change_to_be_saved
    from_rank = STATUS_PROGRESSION[from]
    to_rank = STATUS_PROGRESSION[to]
    from_rank.present? && to_rank.present? && to_rank < from_rank
  end

  def starts_after_historical_ytd_boundary
    return if retired_history?
    if company_id.present? && unresolved_prior_provider_history? && !paid_prior_provider_source?
      errors.add(:base, "Record and activate replacement prior-provider history before starting live payroll; the previous history was undone")
      return
    end
    # Converted history bound to admin activation (p3.03, #869) is activated
    # and reversed within its own tax year, so it holds its own and later
    # years and never an earlier one. Unbound single-year history is
    # activated and reversed only once every other run is resolved, so it
    # holds every year rather than let a run strand it.
    converted = PriorProviderHistoryOnboarding.where(company_id: company_id, status: "converted")
    if pay_date.present?
      converted = converted.where(requires_admin_activation: false).or(converted.where(tax_year: ..pay_date.year))
    end
    if converted.exists?
      errors.add(:base, "Activate or reverse the converted prior-provider history before starting live payroll")
      return
    end
    return if company_id.blank?
    return if company&.practice_copy? && validation_context != :payroll_calculation && draft?

    batches = HistoricalImportBatch.where(
      company_id: company_id,
      status: "locked",
      importer_version: HistoricalImportBatch::YTD_BRIDGE_IMPORTER_VERSIONS
    )
                                   .includes(:latest_applied_historical_ytd_bridge)
                                   .to_a
    return if batches.empty?

    # A later tax year's history never constrains this pay date; an earlier
    # year's boundary still guards a work period that crosses into this year.
    years = historical_batch_pay_years(batches)
    scoped_batches = batches.select { |batch| historical_batch_in_year?(years[batch.id], :through) }
    scoped_bridges = scoped_batches.filter_map(&:latest_applied_historical_ytd_bridge)
    if company&.practice_copy? && validation_context == :payroll_calculation &&
        scoped_batches.any? { |batch| batch.latest_applied_historical_ytd_bridge.nil? }
      errors.add(:base, "Activate the verified historical YTD opening balances before calculating practice payroll")
      return
    end
    # Any unbridged history, whatever its year, holds the client's first run:
    # the bridge preview refuses once any run exists (YtdBridgePlan), so a
    # first run in another year would strand it. Clients that already run
    # payroll are never held, so earlier-year saves and corrections continue.
    any_unbridged = batches.any? { |batch| batch.latest_applied_historical_ytd_bridge.nil? }
    if any_unbridged && !PayPeriod.where(company_id: company_id).where.not(status: "retired_history").exists?
      errors.add(:base, "Activate the verified historical YTD opening balances before starting live payroll processing")
      return
    end
    return if scoped_bridges.empty?

    boundaries = scoped_bridges.map do |bridge|
      summary = bridge.preview_summary.to_h
      begin
        [
          Date.iso8601(summary.fetch("through_period_end").to_s),
          Date.iso8601(summary.fetch("through_pay_date").to_s)
        ]
      rescue Date::Error, KeyError
        errors.add(:base, "The historical YTD boundary is incomplete; rebuild and review the bridge preview")
        return
      end
    end
    boundary_period_end = boundaries.map(&:first).max
    boundary_pay_date = boundaries.map(&:last).max
    history_label = historical_boundary_label(scoped_batches.select(&:latest_applied_historical_ytd_bridge))
    if start_date.present? && start_date <= boundary_period_end
      errors.add(:start_date, "must be after the #{history_label} ending #{boundary_period_end.strftime('%m/%d/%Y')}")
    end
    if pay_date.present? && pay_date <= boundary_pay_date
      errors.add(:pay_date, "must be after the #{history_label} paid through #{boundary_pay_date.strftime('%m/%d/%Y')}")
    end
  end

  # Tax years each historical batch paid wages in, by its recorded pay dates.
  def historical_batch_pay_years(batches)
    return {} if batches.empty? || pay_date.blank?

    HistoricalPayPeriod.where(company_id: company_id, historical_import_batch_id: batches.map(&:id))
      .distinct.pluck(:historical_import_batch_id, Arel.sql("EXTRACT(YEAR FROM pay_date)::integer"))
      .each_with_object(Hash.new { |hash, key| hash[key] = [] }) { |(batch_id, year), years| years[batch_id] << year }
  end

  # :same keeps batches that paid in this pay date's tax year; :through also
  # keeps earlier years. Without a pay date, or for a batch with no recorded
  # pay periods, every batch applies, as before tax-year scoping.
  def historical_batch_in_year?(years, mode)
    return true if pay_date.blank? || years.blank?

    mode == :same ? years.include?(pay_date.year) : years.min <= pay_date.year
  end

  def historical_boundary_label(batches)
    sources = batches.map(&:source_system).uniq
    return "imported QuickBooks history" unless sources.include?("prior_provider")

    sources == [ "prior_provider" ] ? "recorded prior-provider history" : "recorded historical payroll"
  end

  def uses_current_historical_ytd_revision
    return if company_id.blank?

    batches = HistoricalImportBatch.where(company_id: company_id, status: "locked")
                                   .includes(:historical_ytd_bridges, historical_paychecks: :historical_paycheck_adjustments)
                                   .to_a
    # Only this pay date's tax year's revisions feed its YTD.
    years = historical_batch_pay_years(batches)
    stale_batch = batches.detect do |batch|
      next false unless historical_batch_in_year?(years[batch.id], :same)
      next false unless batch.historical_paychecks.any? { |paycheck| paycheck.historical_paycheck_adjustments.any? }

      latest_applied = batch.historical_ytd_bridges.select(&:applied?).max_by { |bridge| [ bridge.revision, bridge.id ] }
      latest_applied.nil? ||
        latest_applied.preview_summary.to_h["adjustment_digest"] != HistoricalPayroll::Ledger.new(batch: batch).adjustment_digest
    end
    return unless stale_batch

    errors.add(:base, "Apply the revised historical YTD bridge before calculating or finalizing payroll")
  end

  def pay_date_after_end_date
    return unless pay_date && end_date

    if pay_date < end_date
      errors.add(:pay_date, "must be on or after end date")
    end
  end

  # Check dates must share the pay date's tax year (PayrollItem validates
  # that when a check date changes), so a pay date can't leave them behind.
  def pay_date_year_keeps_check_dates
    return if pay_date.blank? || pay_date_in_database.blank? || pay_date.year == pay_date_in_database.year
    return unless payroll_items.where.not(check_date: nil).where.not(check_date: pay_date.all_year).exists?

    errors.add(:pay_date, "can't move to #{pay_date.year} while checks on this payroll are dated in another year. " \
      "Clear or update those check dates first.")
  end

  def fixed_semimonthly_schedule_dates
    return unless regular_cycle? && regular_run? && start_date && end_date && pay_date

    schedule = company_pay_schedule
    if schedule&.payday_exception_expired_for?(end_date)
      errors.add(:base, "The payday exception has expired for this period. Confirm a new exception or choose a schedule of 7 days or fewer.")
    end
    return unless schedule&.pay_date_rule == "semimonthly_15th_and_month_end"

    first_half = start_date.day == 1 && end_date == start_date.change(day: 15)
    second_half = start_date.day == 16 && end_date == start_date.end_of_month
    unless first_half || second_half
      errors.add(:base, "The fixed semimonthly schedule requires periods of the 1st–15th or 16th–month end")
    end
    unless PaydayRule.pay_date_follows_schedule?(schedule, end_date, pay_date, pay_period: self)
      errors.add(:pay_date, "must be the scheduled month-end or following 15th, or the date the company's payday rule moves it to")
    end
  end

  def published_aire_cutoff_dates_are_immutable
    publication = aire_payroll_calendar_period&.latest_delivered_publication
    return unless publication&.cutoff_at&.<=(Time.current)

    errors.add(
      :base,
      "This pay period's published AIRE cutoff has passed. Keep the locked dates and use a correction or supplemental run."
    )
  end

  def supplemental_target_must_be_regular
    return unless supplemental? && corrects_pay_period.present?

    unless corrects_pay_period.regular_cycle?
      errors.add(:corrects_pay_period_id,
                 "must reference a regular (non-supplemental) pay period")
    end
  end
end
