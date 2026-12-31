# frozen_string_literal: true

require "set"

class Company < ApplicationRecord
  include ScannedUpload

  scans_uploads(status_column: "brand_logo_scan_status", key_column: "brand_logo_storage_key") { brand_logo_storage_key }

  validates :kind_of_employer, inclusion: { in: %w[N F S T Y] }
  # no_shift for companies that predate the payday rule; nil for later ones
  # (PaydayRule.unset_rule_for). It applies before payday_rule_baseline_until
  # (nil: always), the effective date staff reset the rule or adopted firm
  # defaults for this company.
  validates :payday_rule_baseline, inclusion: { in: %w[no_shift] }, allow_nil: true
  validates :payday_rule_baseline_until, absence: true, unless: :payday_rule_baseline?
  validates :employment_code, inclusion: { in: %w[R F A M] }
  validates :establishment_number, length: { maximum: 4 }, format: { with: /\A[ -~]*\z/ }, allow_blank: true
  include TracksRecordCreation
  include SsaFilingAddress

  belongs_to :created_by, class_name: "User", optional: true
  CHECK_STOCK_TYPES = %w[bottom_check top_check first_hawaiian_4up].freeze
  PAYROLL_INTAKE_SOURCE_TYPES = %w[spike_email mosa_revel cornerstone_workbook].freeze
  PAYROLL_ENVIRONMENTS = %w[live migration_rehearsal].freeze
  MIGRATION_REHEARSAL_STATUSES = %w[pending ready failed].freeze
  TEST_WORKSPACE_PURPOSES = %w[sandbox migration_rehearsal training_replay backup_snapshot demo].freeze
  TEST_WORKSPACE_PURPOSE_LABELS = {
    "sandbox" => "General test workspace",
    "migration_rehearsal" => "Migration rehearsal",
    "training_replay" => "Training replay",
    "backup_snapshot" => "Backup snapshot",
    "demo" => "Demo company"
  }.freeze
  # Shown wherever a demo company refuses an action reserved for live clients
  # (filing transmission, payments, shared org settings, firm billing).
  DEMO_UNAVAILABLE_MESSAGE = "A demo company is selected, so this option is turned off. Switch to a live client to use it."
  CONTAINED_COMPANY_RESTRICTED_CODE = "contained_company_restricted"
  DEMO_ACCESS_DENIED_MESSAGE = "Your access does not allow this action for this client."
  DEMO_RECIPIENT_REFUSED_MESSAGE = "This email address can't be used for this client."
  # Mirrors the database check on a demo's fixture key.
  DEMO_FIXTURE_KEY_PATTERN = /\A[a-z0-9][a-z0-9-]{2,62}\z/

  before_destroy :protect_retained_portal_documents, prepend: true

  def protect_retained_portal_documents
    return unless client_documents.any?(&:retained_evidence?)

    errors.add(:base, "This company has retained portal files and cannot be deleted. Archive its files instead.")
    throw :abort
  end

  belongs_to :organization
  belongs_to :active_printer_profile, class_name: "PrinterProfile", optional: true
  belongs_to :migration_source_company, class_name: "Company", optional: true
  belongs_to :migration_source_batch, class_name: "HistoricalImportBatch", optional: true
  belongs_to :migration_rehearsal_created_by, class_name: "User", optional: true

  has_many :migration_rehearsals,
           -> { where(test_workspace_purpose: "migration_rehearsal") },
           class_name: "Company",
           foreign_key: :migration_source_company_id,
           inverse_of: :migration_source_company,
           dependent: :restrict_with_error
  has_many :test_workspaces,
           class_name: "Company",
           foreign_key: :migration_source_company_id,
           inverse_of: :migration_source_company,
           dependent: :restrict_with_error

  has_many :company_job_roles
  has_many :company_entitlements, dependent: :restrict_with_error
  has_many :departments, dependent: :destroy
  has_many :company_assignments, dependent: :destroy
  before_destroy :purge_test_workspace_compensation_history, if: :contained?, prepend: true
  has_many :employees, dependent: :destroy
  has_many :time_tracking_sources, dependent: :destroy
  has_many :time_tracking_delegations, dependent: :destroy
  has_many :aire_payroll_calendar_periods, dependent: :restrict_with_error
  has_many :pay_periods, dependent: :destroy
  has_many :payroll_run_receipts, dependent: :restrict_with_error
  has_many :company_pay_schedules, dependent: :restrict_with_error
  has_many :company_workweeks, dependent: :restrict_with_error
  has_many :client_operating_profiles, dependent: :restrict_with_error
  has_many :employee_work_profiles, dependent: :restrict_with_error
  has_many :employee_status_events, dependent: :restrict_with_error
  has_many :daily_time_records, dependent: :restrict_with_error
  has_many :payroll_time_allocations, dependent: :restrict_with_error
  has_many :payroll_items, dependent: :restrict_with_error
  has_many :payroll_field_definitions, dependent: :destroy
  has_many :deduction_types, dependent: :destroy
  has_many :company_ytd_totals, dependent: :destroy
  has_many :users, dependent: :destroy
  has_many :non_employee_checks, dependent: :destroy
  has_many :check_print_runs, dependent: :restrict_with_error
  has_many :check_print_generations, dependent: :restrict_with_error
  has_many :training_replay_benchmarks, dependent: :restrict_with_error
  has_many :check_reconciliation_events, dependent: :restrict_with_error
  has_many :general_transmittals, dependent: :destroy
  has_many :general_transmittal_artifacts, dependent: :restrict_with_error
  has_many :invoice_recipients, dependent: :destroy
  has_many :invoices, dependent: :destroy
  has_many :invoice_chat_sessions, dependent: :destroy
  has_many :employee_loans, dependent: :destroy
  has_many :employee_w4_elections, dependent: :restrict_with_error
  has_many :client_documents, dependent: :destroy
  # Deleting events cascades their delivery rows in the database.
  has_many :portal_notification_events, dependent: :delete_all
  has_many :portal_notification_recipients, dependent: :delete_all
  has_many :employee_document_requirements, dependent: :restrict_with_error
  has_many :employee_document_requirement_events, dependent: :restrict_with_error
  has_many :employee_notes, dependent: :restrict_with_error
  has_many :employee_change_requests, dependent: :destroy
  has_many :employee_verification_items, dependent: :restrict_with_error
  has_many :pay_period_verification_acknowledgements, dependent: :restrict_with_error
  has_many :employee_readiness_overrides, dependent: :restrict_with_error
  has_many :form500_filings, dependent: :destroy
  has_many :pay_component_tax_rules, dependent: :restrict_with_error
  has_many :payroll_liability_postings, dependent: :restrict_with_error
  has_many :payroll_liability_entries, dependent: :restrict_with_error
  has_many :payroll_liability_check_allocations, dependent: :restrict_with_error
  has_many :payroll_liability_obligation_due_dates, dependent: :restrict_with_error
  has_many :quarterly_compliance_packets, dependent: :destroy
  has_many :federal_deposit_schedule_determinations, dependent: :restrict_with_error
  has_many :payroll_filing_responsibilities, dependent: :restrict_with_error
  has_many :year_end_acknowledgements, dependent: :restrict_with_error
  has_many :year_end_box12_classifications, dependent: :restrict_with_error
  has_many :payroll_filing_records, dependent: :restrict_with_error
  has_many :agency_notices, dependent: :restrict_with_error
  has_many :agency_notice_events, dependent: :restrict_with_error
  has_many :agency_notice_documents, dependent: :restrict_with_error
  has_many :form_941x_corrections, dependent: :restrict_with_error
  has_many :w2c_correction_batches, dependent: :restrict_with_error
  has_many :accounting_handoff_measurements, dependent: :restrict_with_error
  has_many :w2c_correction_items, dependent: :restrict_with_error
  has_many :historical_import_batches, dependent: :restrict_with_error
  has_many :prior_provider_history_drafts, dependent: :delete_all
  has_many :historical_import_source_files, dependent: :restrict_with_error
  has_many :historical_workers, dependent: :restrict_with_error
  has_many :historical_pay_periods, dependent: :restrict_with_error
  has_many :historical_paychecks, dependent: :restrict_with_error
  has_many :historical_client_bootstraps, dependent: :restrict_with_error
  has_many :historical_tax_wage_reports, dependent: :restrict_with_error
  has_many :historical_ytd_bridges, dependent: :restrict_with_error
  has_many :historical_employee_ytd_balances, dependent: :restrict_with_error
  has_many :employee_configuration_review_resolutions, dependent: :restrict_with_error
  has_one :payroll_go_live_review, dependent: :restrict_with_error
  has_many :source_payroll_go_live_reviews,
           class_name: "PayrollGoLiveReview",
           foreign_key: :source_company_id,
           inverse_of: :source_company,
           dependent: :restrict_with_error
  has_many :payroll_parallel_run_reviews, dependent: :restrict_with_error
  has_one :payroll_reminder_config, dependent: :destroy
  has_many :payroll_reminder_logs, dependent: :destroy
  has_many :help_contacts, -> { order(:position) }, class_name: "CompanyHelpContact", inverse_of: :company, dependent: :delete_all
  # Printer profiles are organization-scoped so every operator in the same
  # accounting firm can share the same physical printer calibration.

  before_create :set_initial_primary_hours_source
  before_validation :normalize_blanks
  before_validation :default_test_workspace_purpose

  validates :name, presence: true
  validates :subdomain_slug,
            format: { with: TenantSubdomainRegistry::SLUG_PATTERN },
            exclusion: { in: TenantSubdomainRegistry::RESERVED_SLUGS },
            uniqueness: { case_sensitive: false, conditions: -> { operating } },
            allow_nil: true
  validate :subdomain_slug_change_requires_disabled_profile, if: -> { persisted? && will_save_change_to_subdomain_slug? }
  validate :valid_public_branding
  after_commit { TenantSubdomainRegistry.invalidate! }

  validate :subdomain_requires_live_payroll, if: -> { !subdomain_slug.nil? && !operating? }
  validates :ein, uniqueness: { conditions: -> { live_payroll } }, allow_blank: true, unless: :contained?
  validates :pay_frequency, inclusion: { in: %w[biweekly weekly semimonthly monthly] }
  # How paper W-2s reach employees (M4-5, §8a); nil when not set.
  W2_DELIVERY_OPTIONS = %w[mailed handed_out].freeze
  validates :w2_delivery, inclusion: { in: W2_DELIVERY_OPTIONS }, allow_nil: true
  validates :payroll_environment, inclusion: { in: PAYROLL_ENVIRONMENTS }
  validates :migration_rehearsal_status, inclusion: { in: MIGRATION_REHEARSAL_STATUSES }, allow_nil: true
  validates :test_workspace_purpose, inclusion: { in: TEST_WORKSPACE_PURPOSES }, allow_nil: true
  validates :migration_source_company, presence: true, if: :practice_copy?
  validates :migration_rehearsal_status, presence: true, if: :test_workspace?
  validate :demo_requires_live_payroll_when_flagged
  validate :test_workspace_source_is_valid
  validate :demo_shape_is_permanent, if: :demo?
  validate :demo_outputs_stay_simulated, if: :demo?
  validate :company_type_is_unchanged, on: :update
  validates :check_stock_type, inclusion: { in: CHECK_STOCK_TYPES }
  validates :check_offset_x, numericality: { greater_than_or_equal_to: -2.0, less_than_or_equal_to: 2.0 }
  validates :check_offset_y, numericality: { greater_than_or_equal_to: -2.0, less_than_or_equal_to: 2.0 }
  validate :check_layout_config_must_be_hash
  validates :primary_hours_source, inclusion: { in: ->(_company) { HoursSources::Configuration::PRIMARY_KEYS } }, allow_nil: true
  validate :payroll_intake_source_types_are_supported
  validate :payroll_intake_primary_portal_source_is_enabled
  validate :payroll_intake_settings_are_supported

  DEMO_SQL = "(companies.demo = TRUE OR (companies.payroll_environment = 'migration_rehearsal' AND companies.test_workspace_purpose = 'demo'))"
  NOT_DEMO_SQL = "(companies.demo = FALSE AND (companies.test_workspace_purpose IS NULL OR companies.test_workspace_purpose <> 'demo'))"
  OPERATING_SQL = "(companies.payroll_environment = 'live' OR (companies.payroll_environment = 'migration_rehearsal' AND companies.test_workspace_purpose = 'demo'))"
  CONTAINED_SQL = "(companies.payroll_environment = 'migration_rehearsal' OR companies.demo = TRUE)"

  scope :active, -> { where(active: true) }
  # Real paying clients only: live payroll AND not a demo company.
  scope :live_payroll, -> { where(payroll_environment: "live", demo: false) }
  scope :migration_rehearsal, -> { where(payroll_environment: "migration_rehearsal") }
  scope :test_workspace, -> { where(payroll_environment: "migration_rehearsal") }
  scope :demo, -> { where(DEMO_SQL) }
  scope :not_demo, -> { where(NOT_DEMO_SQL) }
  # Companies that operate like clients (real live clients plus demo companies).
  scope :operating, -> { where(OPERATING_SQL) }
  # Non-client companies subject to containment (practice copies and demos).
  scope :contained, -> { where(CONTAINED_SQL) }

  def test_workspace?
    payroll_environment == "migration_rehearsal"
  end

  def migration_rehearsal?
    test_workspace? && test_workspace_purpose.in?([ nil, "migration_rehearsal" ])
  end

  def live_payroll?
    payroll_environment == "live" && !demo?
  end

  def training_replay?
    test_workspace? && test_workspace_purpose == "training_replay"
  end

  def sandbox?
    test_workspace? && test_workspace_purpose == "sandbox"
  end

  def backup_snapshot?
    test_workspace? && test_workspace_purpose == "backup_snapshot"
  end

  # A permanent, source-free company for staff training and client demos.
  # Reads both the legacy test-workspace demo shape and the new live+demo flag
  # shape during the Track B expand phase.
  def demo?
    self[:demo] == true || legacy_demo?
  end

  def legacy_demo?
    test_workspace? && test_workspace_purpose == "demo"
  end

  def operating?
    live_payroll? || demo?
  end

  def contained?
    test_workspace? || demo?
  end

  # A copied or replayed workspace that is visibly labelled as practice: every
  # test workspace except a demo. Use this, not test_workspace?, for labels,
  # practice stamps, expiry/read-only rules and source lineage.
  def practice_copy?
    test_workspace? && !demo?
  end

  def test_workspace_ready?
    test_workspace? && migration_rehearsal_status == "ready" && test_workspace_archived_at.nil?
  end

  def test_workspace_expired?
    test_workspace? && test_workspace_expires_at.present? && test_workspace_expires_at <= Time.current
  end

  def test_workspace_read_only?
    backup_snapshot? || test_workspace_sealed_at.present? || test_workspace_archived_at.present? || test_workspace_expired?
  end

  def test_workspace_purpose_label
    return unless practice_copy?

    TEST_WORKSPACE_PURPOSE_LABELS.fetch(test_workspace_purpose, "Test workspace")
  end

  # ---------------------------------------------------------------------------
  # Check number sequencing — thread-safe via row-level lock
  # ---------------------------------------------------------------------------

  # Assign check numbers to a set of payroll_items (unsaved or without check #).
  # All assignments happen inside a single locked transaction — no collisions.
  # Numbers follow last name, then first name, like the check list and the pay
  # stubs, so a printed stack is in order whatever order people were added in.
  # @param items [ActiveRecord::Relation or Array<PayrollItem>] items needing a check #
  # @return [Integer] the number of check numbers assigned
  def assign_check_numbers!(items)
    items = items.to_a
    return 0 if items.empty?
    if items.any? { |item| item.effective_payment_delivery_method == "direct_deposit" }
      raise ArgumentError, "Direct-deposit payments cannot receive paper check numbers"
    end

    assigned = 0
    self.class.transaction do
      # The check write lock (organization, company, the paychecks' pay
      # periods), then the company's current next number.
      CheckWriteLock.lock!(company_id: id, pay_period_ids: items.map(&:pay_period_id))
      reload
      names = Employee.where(id: items.map(&:employee_id)).pluck(:id, :last_name, :first_name)
        .to_h { |id, last_name, first_name| [ id, [ last_name.to_s.downcase, first_name.to_s.downcase ] ] }
      items = items.sort_by { |item| [ *names.fetch(item.employee_id), item.id ] }
      next_number = next_check_number
      window_size = [ items.size * 2, 100 ].max
      window_end = next_number + window_size - 1
      issued_numbers = issued_check_numbers_in_range(next_number, window_end)
      assignments = {}

      items.each do |item|
        while issued_numbers.include?(next_number.to_s)
          next_number += 1
          if next_number > window_end
            window_end = next_number + window_size - 1
            issued_numbers.merge(issued_check_numbers_in_range(next_number, window_end))
          end
        end
        check_number = next_number.to_s
        assignments[item.id] = check_number
        issued_numbers.add(check_number)
        next_number += 1
      end

      timestamp = Time.current
      rows = items.map do |item|
        {
          id: item.id,
          company_id: item.company_id,
          employee_id: item.employee_id,
          employment_type: item.employment_type,
          pay_period_id: item.pay_period_id,
          pay_rate: item.pay_rate,
          created_at: item.created_at,
          updated_at: timestamp,
          check_number: assignments.fetch(item.id)
        }
      end
      PayrollItem.upsert_all(
        rows,
        unique_by: :id,
        update_only: [ :check_number, :updated_at ],
        record_timestamps: false
      )

      assigned = items.size
      update_column(:next_check_number, next_number)
    end
    assigned
  rescue ActiveRecord::StatementInvalid => e
    if e.message.include?("index_payroll_items_on_check_number") ||
       e.message.include?("index_payroll_items_on_company_check_number") ||
       e.message.downcase.include?("unique")
      raise ArgumentError, "Check number collision detected while assigning checks. Please verify company check settings and retry."
    end
    raise
  end

  # Reserve exactly one check number (for reprint flow).
  # @return [String] the newly reserved check number string
  # Identities (CheckNumberIdentity) among numbers whose paper check was
  # voided: voided, reissued, replaced, or retired for direct deposit. Each
  # names a dead instrument, so no check may carry it again, padded or not.
  def retired_check_numbers(numbers)
    numbers = Array(numbers).compact
    return Set.new if numbers.empty?

    CheckNumberIdentity.identities(CheckNumberReleaseHistory.unreleased_voids(id), :check_number, numbers) +
      CheckNumberIdentity.identities(PayrollItem.where(company_id: id), :reprint_of_check_number, numbers) +
      CheckNumberIdentity.identities(PayrollItem.where(company_id: id), :replaced_check_number, numbers)
  end

  def retired_check_number?(number)
    retired_check_numbers([ number ]).include?(CheckNumberIdentity.normalize(number))
  end

  # Why each of numbers can't be given to a check of this company, by
  # identity: :retired (it belongs to a voided or replaced check), :payroll or
  # :standalone (another paycheck or standalone check carries it, padded or
  # not). Numbers that are fine are left out; the checks being renumbered are
  # excluded.
  def check_number_conflicts(numbers, excluding_payroll_item_ids: [], excluding_non_employee_check_ids: [])
    numbers = Array(numbers).compact.reject { |number| number.to_s.strip.empty? }
    return {} if numbers.empty?

    retired = retired_check_numbers(numbers)
    payroll = CheckNumberIdentity.identities(PayrollItem.where(company_id: id).where.not(id: excluding_payroll_item_ids), :check_number, numbers)
    standalone = CheckNumberIdentity.identities(NonEmployeeCheck.where(company_id: id).where.not(id: excluding_non_employee_check_ids), :check_number, numbers)
    numbers.each_with_object({}) do |number, conflicts|
      identity = CheckNumberIdentity.normalize(number)
      reason = if retired.include?(identity) then :retired
      elsif payroll.include?(identity) then :payroll
      elsif standalone.include?(identity) then :standalone
      end
      conflicts[number.to_s] = reason if reason
    end
  end

  def self.retired_check_number_message(number)
    "Check number #{number} belongs to a check that was voided or replaced. Use a new number."
  end

  def next_check_number!
    reserved = nil
    self.class.transaction do
      CheckWriteLock.lock!(company_id: id)
      reload
      next_number = next_check_number
      window_size = 100
      window_end = next_number + window_size - 1
      issued_numbers = issued_check_numbers_in_range(next_number, window_end)

      while issued_numbers.include?(next_number.to_s)
        next_number += 1
        if next_number > window_end
          window_end = next_number + window_size - 1
          issued_numbers.merge(issued_check_numbers_in_range(next_number, window_end))
        end
      end

      reserved = next_number.to_s
      update_column(:next_check_number, next_number + 1)
    end
    reserved
  end

  # Whichever address parts exist, as W-2GU prints them ("City, ST 96910").
  def full_address
    city_line = [ [ city.presence, state.presence ].compact.join(", ").presence, zip.presence ].compact.join(" ")
    [ address_line1, address_line2, city_line ].compact_blank.join("\n")
  end

  def first_hawaiian_4up_checks?
    check_stock_type == "first_hawaiian_4up"
  end

  def payroll_intake_source_enabled?(source_type)
    payroll_intake_source_types.include?(source_type.to_s)
  end

  def payroll_intake_descriptors
    PayrollIntake::Registry.for_company(self)
  end

  def portal_submittable_intake_descriptors
    PayrollIntake::Registry.portal_submittable_for_company(self)
  end

  def portal_submittable_intake_descriptor
    portal_submittable_intake_descriptors.find { |descriptor| descriptor.key == payroll_intake_primary_portal_source }
  end

  def portal_payroll_files_enabled?
    portal_submittable_intake_descriptor.present?
  end

  # Source files that make a complete intake package for this client. A
  # client-specific list replaces the source's default; an empty list means
  # any single file can be applied.
  def payroll_intake_required_sources(source_type)
    configured = payroll_intake_settings.to_h.dig(source_type.to_s, "required_sources")
    return PayrollIntake::SourceCompleteness.default_required_roles(source_type) if configured.nil?

    Array(configured).map(&:to_s)
  end

  BRAND_LOGO_EXTENSIONS = { "image/png" => "png", "image/webp" => "webp" }.freeze
  # Keep variant metadata as plain constants so loading Company (and booting
  # Rails) never requires the native libvips encoder.
  BRAND_LOGO_VARIANTS = %w[apple_touch_180 icon_192 icon_512 maskable_512 favicon_32 favicon_48].freeze
  # Bump whenever the variant encoder or sizing changes so immutable public
  # icon URLs get a fresh path instead of serving new bytes at an old URL.
  BRAND_LOGO_VARIANT_VERSION = "v1"

  # The first 16 hex characters of the uploaded logo's SHA-256. Public logo
  # URLs carry it, so a replaced logo gets a new address.
  def brand_logo_digest
    brand_logo_sha256&.first(16) if brand_logo_storage_key.present?
  end

  def brand_logo_extension
    BRAND_LOGO_EXTENSIONS[brand_logo_content_type]
  end

  def brand_maskable_background_color
    primary = branding.is_a?(Hash) ? branding["primary_color"] : nil
    TenantSubdomainRegistry.hex_color(primary)&.downcase || EmployeeEmails::Brand::FALLBACK_COLOR
  end

  def brand_logo_variants_ready?
    return false unless brand_logo_digest.present? && brand_logo_variants.is_a?(Hash)

    BRAND_LOGO_VARIANTS.all? { |name| brand_logo_variants[name].present? }
  end

  def brand_logo_variant_version
    stored = brand_logo_variants.is_a?(Hash) ? brand_logo_variants["version"] : nil
    return stored if stored.is_a?(String) && stored.match?(/\Av\d+\z/)

    BRAND_LOGO_VARIANT_VERSION
  end

  def brand_logo_variants_current_version?
    brand_logo_variants.is_a?(Hash) && brand_logo_variants["version"] == BRAND_LOGO_VARIANT_VERSION
  end

  def brand_logo_maskable_bg
    stored = brand_logo_variants.is_a?(Hash) ? brand_logo_variants["maskable_bg"] : nil
    TenantSubdomainRegistry.hex_color(stored)&.downcase || brand_maskable_background_color
  end

  def brand_logo_variant_keys
    return [] unless brand_logo_variants.is_a?(Hash)

    BRAND_LOGO_VARIANTS.filter_map { |name| brand_logo_variants[name].presence }
  end


  # The payday rule baseline in effect on a date, or nil once it no longer applies.
  def payday_rule_baseline_on(date)
    return if payday_rule_baseline.blank?
    return payday_rule_baseline if payday_rule_baseline_until.nil? || date.nil?

    date < payday_rule_baseline_until ? payday_rule_baseline : nil
  end

  # The firm that runs this company's payroll, as its clients and workers
  # should see it. "your payroll firm" when the firm has no name yet.
  def payroll_firm_name
    organization&.name.to_s.squish.presence || "your payroll firm"
  end

  private

  def set_initial_primary_hours_source
    self.primary_hours_source ||= HoursSources::Configuration.new(self).primary
  end

  def normalize_blanks
    self.ein = nil if ein.blank?
    self.payroll_intake_source_types = Array(payroll_intake_source_types).compact_blank.map(&:to_s).uniq
    if will_save_change_to_payroll_intake_source_types? && !will_save_change_to_payroll_intake_primary_portal_source?
      keys = portal_submittable_intake_descriptors.map(&:key)
      unless keys.include?(payroll_intake_primary_portal_source)
        self.payroll_intake_primary_portal_source = keys.first if keys.length <= 1
      end
    end
  end

  def default_test_workspace_purpose
    self.test_workspace_purpose ||= "migration_rehearsal" if test_workspace?
  end

  def check_layout_config_must_be_hash
    return if check_layout_config.is_a?(Hash)

    errors.add(:check_layout_config, "must be a JSON object")
  end

  def payroll_intake_source_types_are_supported
    unsupported = Array(payroll_intake_source_types) - PayrollIntake::Registry.keys
    return if unsupported.empty?

    errors.add(:payroll_intake_source_types, "contains unsupported source type(s): #{unsupported.join(', ')}")
  end

  def payroll_intake_primary_portal_source_is_enabled
    return if portal_submittable_intake_descriptors.empty? && payroll_intake_primary_portal_source.nil?
    return if portal_submittable_intake_descriptor

    errors.add(:base, "Choose an enabled portal upload format as primary, or clear it when no portal formats are enabled.")
  end

  def payroll_intake_settings_are_supported
    unless payroll_intake_settings.is_a?(Hash)
      errors.add(:payroll_intake_settings, "must be a JSON object")
      return
    end

    allowed_setting_keys = %w[required_sources tips_default overtime_mode workweek_alignment].freeze
    payroll_intake_settings.each do |source_type, settings|
      unless PayrollIntake::Registry.registered?(source_type) && settings.is_a?(Hash)
        errors.add(:payroll_intake_settings, "contains an unsupported source type: #{source_type}")
        next
      end

      unknown_keys = settings.keys.map(&:to_s) - allowed_setting_keys
      if unknown_keys.any?
        errors.add(:payroll_intake_settings, "contains unknown #{source_type} setting(s): #{unknown_keys.join(', ')}")
      end

      if settings.key?("required_sources")
        required = settings["required_sources"]
        unknown = Array(required).map(&:to_s) - PayrollIntake::SourceCompleteness.roles_for(source_type).keys
        unless required.is_a?(Array) && unknown.empty?
          errors.add(:payroll_intake_settings, "lists unknown #{source_type} source files: #{Array(required).join(', ')}")
        end
      end

      if settings.key?("tips_default") && !OperatingProfileCatalog::TIPS_DEFAULTS.include?(settings["tips_default"].to_s)
        errors.add(:payroll_intake_settings, "has invalid #{source_type} tips_default: #{settings['tips_default']}")
      end

      if settings.key?("overtime_mode") && !OperatingProfileCatalog::OVERTIME_MODES.include?(settings["overtime_mode"].to_s)
        errors.add(:payroll_intake_settings, "has invalid #{source_type} overtime_mode: #{settings['overtime_mode']}")
      end

      if settings.key?("workweek_alignment") && !OperatingProfileCatalog::WORKWEEK_ALIGNMENTS.include?(settings["workweek_alignment"].to_s)
        errors.add(:payroll_intake_settings, "has invalid #{source_type} workweek_alignment: #{settings['workweek_alignment']}")
      end

      descriptor = PayrollIntake::Registry.find(source_type)
      effective_overtime = (settings["overtime_mode"].presence || descriptor&.overtime_mode || OperatingProfileCatalog.default_for("overtime.mode")).to_s
      effective_alignment = (settings["workweek_alignment"].presence ||
        (effective_overtime == "source_reports" ? "warn_if_offset" : "aligned")).to_s
      if effective_alignment == "warn_if_offset" && effective_overtime != "source_reports"
        errors.add(
          :payroll_intake_settings,
          "#{source_type} workweek_alignment cannot be warn_if_offset with computed overtime_mode #{effective_overtime} (29 CFR 778.104)"
        )
      end
    end
  end

  def subdomain_slug_change_requires_disabled_profile
    profile = ClientOperatingProfile.for_date(id)
    if profile&.option_value("subdomain_enabled") == true
      errors.add(:subdomain_slug, "cannot change while the current operating profile enables the subdomain")
    end
  end

  def valid_public_branding
    unless branding.is_a?(Hash)
      errors.add(:branding, "must be an object")
      return
    end

    values = branding.stringify_keys
    if (values.keys - TenantSubdomainRegistry::BRANDING_KEYS).any?
      errors.add(:branding, "has unsupported keys")
    end
    if values["logo_url"] != nil && !TenantSubdomainRegistry.https_url(values["logo_url"])
      errors.add(:branding, "logo_url must be a public HTTPS URL without credentials, query parameters or a fragment")
    end
    %w[primary_color accent_color].each do |key|
      if values[key] != nil && !TenantSubdomainRegistry.hex_color(values[key])
        errors.add(:branding, "#{key} must be a six-digit hex color")
      end
    end
    { "display_name" => TenantSubdomainRegistry::DISPLAY_NAME_MAX, "app_name" => TenantSubdomainRegistry::APP_NAME_MAX }.each do |key, max|
      if values[key] != nil && !TenantSubdomainRegistry.display_text(values[key], max)
        errors.add(:branding, "#{key} must be plain text of #{max} characters or fewer")
      end
    end
    if values.key?("show_main_phone") && ![ true, false ].include?(values["show_main_phone"])
      errors.add(:branding, "show_main_phone must be true or false")
    end
  end

  def subdomain_requires_live_payroll
    errors.add(:subdomain_slug, "is only available to live companies") unless operating?
  end

  def demo_requires_live_payroll_when_flagged
    return unless self[:demo] == true && payroll_environment != "live"

    errors.add(:demo, "requires a live payroll environment")
  end

  def demo_shape_is_permanent
    errors.add(:migration_source_company, "must be blank for a demo company") if migration_source_company_id.present?
    errors.add(:migration_source_batch, "must be blank for a demo company") if migration_source_batch_id.present?
    errors.add(:test_workspace_expires_at, "must be blank for a demo company") if test_workspace_expires_at.present?
    errors.add(:test_workspace_archived_at, "must be blank for a demo company") if test_workspace_archived_at.present?
    errors.add(:test_workspace_sealed_at, "must be blank for a demo company") if test_workspace_sealed_at.present?
    if legacy_demo? || test_workspace_manifest.to_h.key?("demo_fixture_key")
      unless test_workspace_manifest.to_h["demo_fixture_key"].to_s.match?(DEMO_FIXTURE_KEY_PATTERN)
        errors.add(:test_workspace_manifest, "must name the demo fixture")
      end
    end
  end

  # A demo never prints on preprinted bank stock (MICR). Legacy demos also
  # stay off FIT auto-checks while the pre-migration DB trigger remains.
  def demo_outputs_stay_simulated
    errors.add(:auto_create_fit_check, "isn't available for this client") if legacy_demo? && auto_create_fit_check?
    errors.add(:check_stock_type, "isn't available for this client") if first_hawaiian_4up_checks?
  end

  def company_type_is_unchanged
    was_demo = demo_in_database == true || test_workspace_purpose_in_database == "demo"
    if was_demo != demo? || (was_demo && will_save_change_to_payroll_environment?) ||
       (demo_in_database == true && test_workspace_purpose.present?)
      errors.add(:base, "A demo company cannot be converted to or from another company type")
    end
    old_fixture_key = test_workspace_manifest_in_database.to_h["demo_fixture_key"]
    if was_demo && old_fixture_key.present? && old_fixture_key != test_workspace_manifest.to_h["demo_fixture_key"]
      errors.add(:test_workspace_manifest, "demo fixture key cannot change")
    end
  end

  def test_workspace_source_is_valid
    if payroll_environment == "live" && (migration_source_company_id.present? || migration_source_batch_id.present? || migration_rehearsal_status.present? || test_workspace_purpose.present?)
      errors.add(:base, "Production clients cannot reference a test workspace source")
      return
    end
    return unless practice_copy? && migration_source_company

    errors.add(:migration_source_company, "must be a production client") unless migration_source_company.live_payroll?
    errors.add(:migration_source_company, "must belong to the same organization") if migration_source_company.organization_id != organization_id
    errors.add(:migration_source_company, "cannot reference itself") if migration_source_company_id == id
    if migration_rehearsal? && (migration_source_batch.blank? || migration_source_batch.company_id != migration_source_company_id || !migration_source_batch.locked?)
      errors.add(:migration_source_batch, "must be a locked import from the source client")
    end
  end

  # Identities in the range already taken: by a paycheck or standalone check
  # (padded or not), by any check history, or by a voided or replaced check.
  def issued_check_numbers_in_range(start_number, end_number)
    numbers = (start_number..end_number).map(&:to_s)
    taken = CheckNumberIdentity.identities(PayrollItem.where(company_id: id), :check_number, numbers)
    taken += CheckNumberIdentity.identities(NonEmployeeCheck.where(company_id: id), :check_number, numbers)
    taken += CheckNumberIdentity.identities(CheckEvent.joins(:payroll_item).where(payroll_items: { company_id: id }), :check_number, numbers)
    taken + retired_check_numbers(numbers)
  end
  # CheckNumberSuggestion offers the same next free number this skips past.
  public :issued_check_numbers_in_range
  def purge_test_workspace_compensation_history
    EmployeeCompensationChangeService.purge_test_workspace_history!(self)
  end
  private :purge_test_workspace_compensation_history
end
