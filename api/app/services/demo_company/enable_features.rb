# frozen_string_literal: true

require "tempfile"

module DemoCompany
  # Enables every demo-eligible Cornerstone Payroll module switch on a demo
  # company through the audited demo-only activation path, creates demo-labeled
  # company-scoped W-4 ceremony drafts, and seeds idempotent synthetic data so
  # every shipped HR, W-4, W-9, upload, and remittance feature can be demoed
  # and tested without touching real clients or bypassing real-company gates.
  class EnableFeatures
    class Refused < StandardError; end
    class UnappliedDemoRemittance < StandardError; end
    private_constant :UnappliedDemoRemittance

    DEMO_CEREMONY_LABEL = W4CeremonyVersion::DEMO_DRAFT_LABEL

    W9_CEREMONY_SKIPPED_REASON =
      "w9_ceremony_versions is global (no company_id), so no demo-only row was created. " \
      "Demo companies use W9CeremonyVersion.ensure_draft! on demand: the approved wording once " \
      "w9_ceremony:approve has recorded it, otherwise 2024-03-draft-1 (status=draft); " \
      "W9CeremonyVersion#usable_for_company? keeps draft wording blocked for all real companies."

    RESERVED_SWITCH_REASONS = {
      "hr.final_pay_proof" => "Final-pay proof workflow has not shipped yet and requires counsel confirmation on Guam discharge-pay rules.",
      "hr.pto_handoff" => "Server-blocked in ModuleSwitch until an effective payroll PTO setting ships.",
      "payroll.remittance_tax_dates" => "Reserved for upcoming tax deposit due-date slice (R4) pending Guam DRT holiday confirmation.",
      "payroll.remittance_client_view" => "Reserved for future client-facing remittance view (requires a full pay period on payroll.remittance_recording first).",
      "payroll.remittance_queue" => "Reserved for upcoming cross-client remittance queue.",
      "timekeeping.phone_clock" => "Phone clock stays off by default until explicitly enabled for a test fixture company.",
      ModuleSwitch::LOAN_DEDUCTION_SCHEDULES_KEY => "Scheduled loan deductions are turned on per demo company for the " \
        "docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10 test payroll script, not by demo setup.",
      ModuleSwitch::REGISTER_IMPORT_KEY => "Register import stays off on Harbor Finch; DemoCompany::MultiYearHistory enables it on its own demo company.",
      ModuleSwitch::WEBSITE_PUBLISHING_KEY => "Company website publishing stays off by default until explicitly enabled for a website demo.",
      ModuleSwitch::CERTIFIED_PAYROLL_KEY => "Certified payroll is turned on per demo company for its demo script, not by demo setup.",
      ModuleSwitch::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY => "Certified payroll portal exports are turned on per demo company after certified payroll, not by demo setup.",
      ModuleSwitch::ACCOUNTING_ENTRIES_KEY => "Accounting entries stay off until explicitly enabled for a demo client.",
      "timekeeping.cutoff_controls" => "Cutoff notices and approver reminders stay off until explicitly enabled for a test fixture company.",
      ModuleSwitch::CLOCK_RULES_KEY => "Demo companies already have clock rules with Phone clock (Timekeeping::ClockRules.demo_gate?); " \
        "the switch is for real companies.",
      ModuleSwitch::FINAL_PAY_REHEARSAL_KEY => "Demo companies already have final pay rehearsals with Phone clock " \
        "(Timekeeping::FinalPayRehearsal.demo_gate?); the switch is for real companies."
    }.freeze

    HARBOR_FINCH_FIXTURE_KEYS = [ Roster::KITCHEN, Roster::CATERING, Roster::MARKET ].freeze

    # Synthetic IRS-style test identifiers (07 EIN prefix is never issued; RFC 2606 .example domain never delivers).
    DEMO_CONTRACTOR_EIN = "07-2026901"
    DEMO_CONTRACTOR_EMAIL = "contractor-01@harborfinch-demo.example"
    DEMO_HANDBOOK_TITLE = "Employee Handbook & Workplace Standards"
    DEMO_CONFIDENTIALITY_TITLE = "Confidentiality & Data Handling Policy"
    DEMO_HEALTH_CERT_NAME = "DPHSS Ordinary Health Certificate"
    DEMO_FOOD_SAFETY_NAME = "Food Safety Manager Certificate"
    DEMO_LOCK_IN_REFERENCE = "DEMO-2800C-26"
    DEMO_PAPER_W4_LOCATION = "Client office HR binder, Section W-4 (demo)"
    DEMO_EXEMPT_W4_LOCATION = "Cornerstone W-4 exempt binder (demo)"
    DEMO_PENDING_W4_LOCATION = "Client office intake tray (demo pending review)"

    DEMO_PAPER_W4_SOURCE_REFERENCE = "#{W4PaperEntryService::ORIGINAL_HOLDERS.fetch('client_office')}: #{DEMO_PAPER_W4_LOCATION}".freeze
    DEMO_EXEMPT_W4_SOURCE_REFERENCE = "#{W4PaperEntryService::ORIGINAL_HOLDERS.fetch('cornerstone_file')}: #{DEMO_EXEMPT_W4_LOCATION}".freeze
    DEMO_PENDING_W4_SOURCE_REFERENCE = "#{W4PaperEntryService::ORIGINAL_HOLDERS.fetch('client_office')}: #{DEMO_PENDING_W4_LOCATION}".freeze
    DEMO_PENDING_W4_FIXTURE_KEY = "demo_pending_w4_review"

    # Distinct 64-bit advisory lock base (separate from DemoCompany::Seed::LOCK_KEY_BASE).
    LOCK_KEY_BASE = 4_200_000_100_000_000_000
    MAX_REASON_LENGTH = 500

    Result = Data.define(
      :company,
      :switches_enabled,
      :switches_already_on,
      :switches_left_off,
      :w4_ceremonies_created,
      :w9_ceremony_skipped_reason,
      :seeded_items,
      :employee_w4_requests_status,
      :w4_go_live_gates,
      :gates_left_in_place,
      :notes
    )

    def self.ordered_demo_switch_keys
      eligible = ModuleSwitch::KEYS - RESERVED_SWITCH_REASONS.keys
      ordered = []
      visiting = {}

      visit = lambda do |key|
        return if ordered.include?(key)
        raise Refused, "Circular module switch dependency on #{key}" if visiting[key]

        visiting[key] = true
        parent = ModuleSwitch::PARENTS[key]
        visit.call(parent) if parent && eligible.include?(parent)
        visiting.delete(key)
        ordered << key
      end

      eligible.each { |key| visit.call(key) }
      ordered.freeze
    end

    def self.enable_all_harbor_finch!(organization:, actor:, reason: ModuleSwitch::DEMO_SETUP_REASON)
      companies = TenantScope.as_system(reason: "Find Harbor Finch demo companies to enable features") do
        authorize_org_admin!(organization: organization, actor: actor)
        Company.demo
          .where(organization_id: organization.id)
          .where("test_workspace_manifest ->> 'demo_fixture_key' IN (?)", HARBOR_FINCH_FIXTURE_KEYS)
          .order(:id)
          .to_a
      end

      raise Refused, "No Harbor Finch demo companies found in organization ##{organization.id}" if companies.empty?

      companies.map do |company|
        new(company: company, actor: actor, reason: reason).call
      end
    end

    def self.authorize_org_admin!(organization:, actor:)
      allowed = organization.present? && actor&.organization_admin? &&
        actor.payroll_access_allowed?(deactivate_closed_practice: false) &&
        actor.organization_id == organization.id &&
        StaffRolePolicy.allowed?(actor, :manage_organization)
      raise Refused, "An organization administrator is required" unless allowed
    end

    def initialize(company:, actor:, reason: ModuleSwitch::DEMO_SETUP_REASON)
      @company = company
      @actor = actor
      @reason = reason.to_s.strip.presence || ModuleSwitch::DEMO_SETUP_REASON
      @switches_enabled = []
      @switches_already_on = []
      @switches_left_off = RESERVED_SWITCH_REASONS.dup
      @w4_ceremonies_created = []
      @seeded_items = {}
      @employee_w4_requests_status = nil
      @w4_go_live_gates = {}
      @notes = []
      @archived_credential_names = Set.new
      @pay_schedule_state = nil
    end

    def call
      raise Refused, "A demo company is required" if company.nil?
      raise Refused, "Refusing to enable demo features for #{company.name}: it is not a demo company" unless demo_eligible?(company)

      # Fail fast on conflicting tenant scopes before taking locks or issuing reads.
      if TenantScope.current && (TenantScope.current.mode != "company" || TenantScope.current.company_id != company.id.to_s)
        raise TenantScope::ConflictingContextError, "Cannot change tenant scope inside an active scope"
      end

      # Load a fresh User record outside any single-company RLS scope so memoized
      # accessible_company_ids from earlier calls on the same object are never stale.
      @actor = @actor ? User.find_by(id: @actor.id) : nil
      raise Refused, "An organization administrator with access to this demo company is required" unless authorized_actor?
      validate_reason!

      with_company_lock do
        TenantScope.with_company(company.id) do
          recheck_demo!(company)
          Current.set(user: actor) do
            inspect_preflight_conflicts!
            prepare_prerequisites!
            enable_demo_switches!
            enable_employee_portal_w4_requests!
            seed_demo_data!
            @w4_go_live_gates = W4GoLiveGates.for(company.reload).as_json
          end
        end
      end

      Result.new(
        company: company.reload,
        switches_enabled: @switches_enabled,
        switches_already_on: @switches_already_on,
        switches_left_off: @switches_left_off,
        w4_ceremonies_created: @w4_ceremonies_created,
        w9_ceremony_skipped_reason: W9_CEREMONY_SKIPPED_REASON,
        seeded_items: @seeded_items,
        employee_w4_requests_status: @employee_w4_requests_status,
        w4_go_live_gates: @w4_go_live_gates,
        gates_left_in_place: gates_left_in_place,
        notes: @notes
      )
    end

    private

    attr_reader :company, :actor, :reason

    def demo_eligible?(target)
      target.present? && target.demo? && !target.practice_copy?
    end

    def recheck_demo!(target)
      return if demo_eligible?(target.reload)

      raise Refused, "Refusing to enable demo features for #{target.name}: it is not a demo company"
    end

    def authorized_actor?
      actor.present? && ModuleSwitch.allowed?(actor, company)
    end

    def validate_reason!
      return if reason.present? && reason.length <= MAX_REASON_LENGTH

      raise ModuleSwitch::Invalid, "Enter a reason of up to #{MAX_REASON_LENGTH} characters"
    end

    def with_company_lock(&)
      DedicatedAdvisoryLock.with_lock(LOCK_KEY_BASE + Integer(company.id), wait_seconds: 0, &)
    rescue DedicatedAdvisoryLock::Unavailable
      raise Refused, "Another demo feature setup run is already in progress for #{company.name}"
    end

    def today
      @today ||= PayrollBusinessClock.today
    end

    def current_w4_edition
      W4CeremonyVersion.current_offered_edition(date: today) || W4FormEdition.fetch(W4FormEdition.years.max)
    end

    def with_w4_employee_lock(employee)
      EmployeeChangeRequest.transaction do
        locked_company = Company.lock.find(company.id)
        employee.lock!
        ModuleSwitch.with_open!(locked_company, W4PaperEntryService::KEY) do |activation|
          yield locked_company, activation
        end
      end
    end

    # -- Preflight conflict inspection (read-only before writes) ---------------

    def inspect_preflight_conflicts!
      inspect_pay_schedule_conflict!
      inspect_credential_type_conflicts!
      inspect_policy_conflicts!
    end

    def inspect_pay_schedule_conflict!
      active_today = CompanyPaySchedule.for_date(company.id, today)
      latest_schedule = company.company_pay_schedules.order(effective_on: :desc, id: :desc).first

      if active_today&.confirmed? && active_today.scheduled_pay_date_for(today).present?
        @pay_schedule_state = :ready
      elsif latest_schedule.nil?
        @pay_schedule_state = :missing
      else
        @pay_schedule_state = :conflict
        conflict_record = active_today || latest_schedule
        @notes << "Conflict on #{company.name} (company ##{company.id}): preserved existing pay schedule " \
          "##{conflict_record.id} (status=#{conflict_record.confirmation_status}, " \
          "period_rule=#{conflict_record.period_rule}, pay_date_rule=#{conflict_record.pay_date_rule}, " \
          "effective_on=#{conflict_record.effective_on}, ends_on=#{conflict_record.ends_on || 'open'}); " \
          "use CompanyPayScheduleChangeService to replace it with a confirmed automatic schedule."
      end
    end

    def inspect_credential_type_conflicts!
      [ DEMO_HEALTH_CERT_NAME, DEMO_FOOD_SAFETY_NAME ].each do |name|
        existing = CompanyCredentialType.where(company_id: company.id)
          .where("lower(btrim(name)) = ?", name.downcase)
          .first
        next unless existing && !existing.active?

        @archived_credential_names.add(name.downcase)
        @notes << "Conflict on #{company.name} (company ##{company.id}): credential type '#{existing.name}' " \
          "(id=#{existing.id}) is archived and was preserved; skipped recreating or seeding it."
      end
    end

    def inspect_policy_conflicts!
      [ DEMO_HANDBOOK_TITLE, DEMO_CONFIDENTIALITY_TITLE ].each do |title|
        existing = CompanyPolicy.where(company_id: company.id)
          .where("lower(btrim(title)) = ?", title.downcase)
          .first
        next unless existing && !existing.active?

        @notes << "Conflict on #{company.name} (company ##{company.id}): policy '#{existing.title}' " \
          "(id=#{existing.id}) is archived and was preserved; skipped recording acknowledgments on it."
      end
    end

    # -- Prerequisites before switch activation --------------------------------

    def prepare_prerequisites!
      ensure_pay_schedule!
      ensure_credential_types!
      ensure_hr_task_options!
      ensure_w4_ceremonies!
      ensure_posted_liabilities!
    end

    def ensure_pay_schedule!
      return unless @pay_schedule_state == :missing

      Company.transaction(requires_new: true) do
        locked_company = Company.lock.find(company.id)
        active_today = CompanyPaySchedule.for_date(locked_company.id, today)
        next if active_today&.confirmed? && active_today.scheduled_pay_date_for(today).present?

        existing_schedule = locked_company.company_pay_schedules.order(effective_on: :desc, id: :desc).first
        if existing_schedule
          @pay_schedule_state = :conflict
          @notes << "Conflict on #{locked_company.name} (company ##{locked_company.id}): preserved concurrent pay schedule " \
            "##{existing_schedule.id} (status=#{existing_schedule.confirmation_status}, " \
            "effective_on=#{existing_schedule.effective_on}, ends_on=#{existing_schedule.ends_on || 'open'})."
          next
        end

        if locked_company.company_workweeks.none?
          CompanyWorkweek.create!(
            company: locked_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
            source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
            notes: "Demo Sunday workweek", effective_on: Roster::CALENDAR_ANCHOR
          )
        end

        CompanyPaySchedule.create!(
          company: locked_company, frequency: locked_company.pay_frequency.presence || "biweekly",
          period_rule: "biweekly", pay_date_rule: "days_after_period_end",
          pay_date_offset_days: 6, period_start_weekday: 0, period_anchor_date: Roster::CALENDAR_ANCHOR,
          timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: actor, confirmed_at: Time.current,
          notes: "Demo biweekly schedule for remittance estimate readiness",
          effective_on: Roster::CALENDAR_ANCHOR
        )
        @pay_schedule_state = :ready
      end
    end

    def ensure_credential_types!
      @health_cert_type = find_or_create_credential_type!(
        name: DEMO_HEALTH_CERT_NAME,
        category: "health_certificate",
        owner_party: "client",
        applies_to: { "scope" => "all_active" },
        reminder_days: [ 30, 7, 0 ],
        renewal_note: "Renew at Guam DPHSS Environmental Health before expiry and record the new certificate dates."
      )
      @food_safety_type = find_or_create_credential_type!(
        name: DEMO_FOOD_SAFETY_NAME,
        category: "license",
        owner_party: "cornerstone",
        applies_to: { "scope" => "assigned_only" },
        reminder_days: [ 60, 30, 7, 0 ],
        renewal_note: "Submit renewed Food Safety Manager certificate details to Cornerstone payroll staff."
      )
    end

    def find_or_create_credential_type!(attrs)
      return nil if @archived_credential_names.include?(attrs[:name].downcase)

      existing = CompanyCredentialType.where(company_id: company.id)
        .where("lower(btrim(name)) = ?", attrs[:name].downcase)
        .first
      return existing if existing&.active?
      return nil if existing

      EmployeeCredentials::Manager.create_type!(company: company, actor: actor, attrs: attrs)
    end

    def ensure_hr_task_options!
      CompanyHrTaskOption.find_or_create_by!(company: company, task_key: "property_return") do |option|
        option.owner_party = "client"
        option.items = [ "Keys / access badge", "Apron or uniform", "POS login card" ]
      end
      CompanyHrTaskOption.find_or_create_by!(company: company, task_key: "support_order_notice") do |option|
        option.owner_party = "client"
        option.items = []
      end
      CompanyHrTaskOption.find_or_create_by!(company: company, task_key: "csed_new_hire_report") do |option|
        option.owner_party = "client"
        option.items = []
      end
    end

    def ensure_w4_ceremonies!
      edition = W4CeremonyVersion.current_offered_edition(date: today)
      unless edition
        @notes << "No offered Form W-4 edition is available on #{today.iso8601}; skipped demo W-4 ceremony draft creation."
        return
      end

      W4CeremonyVersion::CEREMONY_KINDS.each do |kind|
        ceremony, created = W4CeremonyVersion.ensure_demo_draft!(company: company, kind: kind, date: today, edition: edition)
        if created && ceremony
          @w4_ceremonies_created << { kind: kind, version: ceremony.version, id: ceremony.id }
        elsif ceremony&.status == "approved" && !W4CeremonyVersion.valid_text?(ceremony.text, edition: edition)
          @notes << "Existing approved #{kind} W-4 ceremony ##{ceremony.id} on #{company.name} " \
            "(company ##{company.id}) does not match an offered edition on #{today.iso8601}; preserved without creating a draft."
        end
      end
    end

    def ensure_posted_liabilities!
      if company.legacy_demo?
        @notes << "Legacy demo shape (payroll_environment=migration_rehearsal): liability postings and remittance settlements require Track B flag conversion (demo:convert_to_flag)."
        return
      end

      committed_periods = company.pay_periods.reportable_committed.order(pay_date: :desc, id: :desc).limit(3).to_a
      if committed_periods.empty?
        @notes << "No committed pay periods exist yet; remittance estimate and recording rows were skipped."
        return
      end

      posted_count = 0
      committed_periods.each do |period|
        next if period.payroll_liability_postings.source_postings.exists?
        next unless period.payroll_items.exists?

        PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
        posted_count += 1
      end
      @seeded_items[:liability_postings_backfilled] = posted_count if posted_count.positive?
    end

    # -- Switch activation -----------------------------------------------------

    def enable_demo_switches!
      self.class.ordered_demo_switch_keys.each do |key|
        latest = CompanyModuleSwitch.where(company_id: company.id, key: key).order(id: :desc).first
        if latest&.open?
          @switches_already_on << key
          next
        end

        blocker = switch_conflict_blocker(key)
        if blocker.present?
          @switches_left_off[key] = blocker
          @notes << "Skipped enabling #{key} on #{company.name} (company ##{company.id}): #{blocker}"
          next
        end

        checks = build_checks_for(key)
        begin
          ModuleSwitch.turn_on_for_demo!(
            company,
            key,
            actor: actor,
            expected_id: latest&.id,
            checks: checks,
            reason: reason
          )
          @switches_enabled << key
        rescue ModuleSwitch::NotReady => error
          detail = format_w4_gate_failures(error.failures)
          @switches_left_off[key] = detail
          @notes << "Skipped enabling #{key} on #{company.name} (company ##{company.id}): #{detail}"
        rescue PlatformEntitlements::ModuleNotEntitled => error
          detail = not_entitled_detail(error)
          @switches_left_off[key] = detail
          @notes << "Skipped enabling #{key} on #{company.name} (company ##{company.id}): #{detail}"
        end
      end
    end

    def enable_employee_portal_w4_requests!
      switched_on = EmployeeAppSwitch.switched_on_values(company, today: today)
      if switched_on[EmployeeAppSwitch::W4_REQUESTS]
        @employee_w4_requests_status = {
          status: "already_on",
          reason: "Self-service Form W-4 is already enabled in Employee app switch."
        }
        return
      end

      missing_prereqs = [ EmployeeAppSwitch::MASTER, EmployeeAppSwitch::TAX_FORMS ].reject { |key| switched_on[key] }
      if missing_prereqs.any?
        detail = "Requires #{missing_prereqs.join(' and ')} to be enabled in Employee app switch first."
        @employee_w4_requests_status = { status: "left_off", reason: detail }
        return
      end

      w4_failures = W4GoLiveGates.for(company).checks_for(W4GoLiveGates::SELF_SERVICE).select(&:blocking?)
      if w4_failures.any?
        detail = format_w4_gate_failures(w4_failures)
        @employee_w4_requests_status = { status: "left_off", reason: detail }
        @notes << "Left #{EmployeeAppSwitch::W4_REQUESTS} off on #{company.name} (company ##{company.id}): #{detail}"
        return
      end

      unless EmployeeAppSwitch.allowed?(actor, company)
        detail = "Only organization admins (org_admin/super_admin) can change Employee app switch."
        @employee_w4_requests_status = { status: "left_off", reason: detail }
        @notes << "Left #{EmployeeAppSwitch::W4_REQUESTS} off on #{company.name} (company ##{company.id}): #{detail}"
        return
      end

      EmployeeAppSwitch::Update.turn_on_w4_requests_for_demo!(
        company: company,
        actor: actor,
        reason: reason,
        today: today
      )
      @employee_w4_requests_status = {
        status: "enabled",
        reason: "Enabled after all Employee app switch and W-4 self-service go-live gates passed."
      }
    rescue EmployeeAppSwitch::NotReady => error
      detail = error.failures.map { |failure| "#{failure.key}: #{failure.detail}" }.join("; ")
      @employee_w4_requests_status = { status: "left_off", reason: detail }
      @notes << "Left #{EmployeeAppSwitch::W4_REQUESTS} off on #{company.name} (company ##{company.id}): #{detail}"
    rescue EmployeeAppSwitch::Forbidden, EmployeeAppSwitch::Invalid => error
      @employee_w4_requests_status = { status: "left_off", reason: error.message }
      @notes << "Left #{EmployeeAppSwitch::W4_REQUESTS} off on #{company.name} (company ##{company.id}): #{error.message}"
    rescue PlatformEntitlements::ModuleNotEntitled => error
      detail = not_entitled_detail(error)
      @employee_w4_requests_status = { status: "left_off", reason: detail }
      @notes << "Left #{EmployeeAppSwitch::W4_REQUESTS} off on #{company.name} (company ##{company.id}): #{detail}"
    end

    # The demo company's assigned plan is respected, never replaced here: a
    # refused switch is reported and the run carries on.
    def not_entitled_detail(error)
      "#{PlatformEntitlements::ModuleNotEntitled::CODE} (#{error.module_key}): #{error.message}"
    end

    def format_w4_gate_failures(failures)
      failures.map { |failure| "#{failure.key} (#{failure.code}): #{failure.detail}" }.join("; ")
    end

    def switch_conflict_blocker(key)
      if ModuleSwitch::NEW_SHAPE_DEMO_ONLY_KEYS.include?(key) && company.legacy_demo?
        return "Requires new-shape demo company (payroll_environment=live, demo=true); run demo:convert_to_flag first."
      end

      parent = ModuleSwitch::PARENTS[key]
      if parent && !ModuleSwitch.on?(company, parent)
        return "Parent switch #{parent} is not enabled."
      end

      case key
      when RemittanceEstimateReadiness::KEY
        RemittanceEstimateReadiness.new(company: company).status[:activation_blocker]
      when "hr.credentials"
        unless CompanyCredentialType.where(company_id: company.id, status: "active").exists?
          ModuleSwitch::CREDENTIALS_BLOCKER
        end
      when W4AssistedSigning::SWITCH_KEY
        failures = W4GoLiveGates.for(company).checks_for(W4GoLiveGates::ASSISTED).select(&:blocking?)
        format_w4_gate_failures(failures) if failures.any?
      end
    end

    def build_checks_for(key)
      case key
      when RemittanceEstimateReadiness::KEY
        status = RemittanceEstimateReadiness.new(company: company).status
        raise Refused, status[:activation_blocker] if status[:activation_blocker].present?

        {
          "pay_schedule" => status.fetch(:schedule_id),
          "counting_rule" => "Demo-only readiness override — calendar-day counting enabled for demo walkthrough",
          "earlier_terms" => status.fetch(:recipients).index_with("no_earlier_term")
        }
      when "hr.credentials", W4AssistedSigning::SWITCH_KEY
        {}
      when "hr.checklists.client_view"
        { "staff_script" => "Demo-only readiness override — staff checklist walkthrough enabled for demo company" }
      when "hr.new_hire_report"
        { "submitter" => "Client" }
      when "hr.w4_digital"
        { "staff_script" => "Demo-only readiness override — staff paper W-4 and exempt walkthrough enabled" }
      when "hr.w9_digital"
        { "w9_walkthrough" => "Demo-only readiness override — Digital W-9 invite, paper upload, and review walkthrough enabled" }
      when "hr.signed_form_uploads"
        {
          "upload_walkthrough" => "Demo-only readiness override — signed paper form upload walkthrough enabled",
          "r2_private_bucket" => "Demo-only readiness override — private bucket configuration not verified by demo setup",
          "r2_no_overwrite_412" => "Demo-only readiness override — staging overwrite 412 check not performed by demo setup"
        }
      when "payroll.remittance_recording"
        { "payer" => "Demo-only readiness override — Cornerstone/Client payer assignments recorded for demo walkthrough" }
      else
        ModuleSwitch::CHECKS.fetch(key, {}).transform_values { |label| "Demo-only readiness override — #{label}" }
      end
    end

    # -- Synthetic demo data ---------------------------------------------------

    def seed_demo_data!
      @active_w2 = company.employees.where.not(employment_type: "contractor").where(status: "active").order(:id).to_a
      if @active_w2.empty?
        @notes << "No active W-2 employees found; W-2 HR/W-4 sample scenarios skipped."
      else
        assign_demo_personas!
        seed_checklists_and_tasks!
        seed_policies!
        seed_credentials!
        seed_i9_dates!
        seed_new_hire_report!
        seed_paper_w4_and_upload!
        seed_pending_w4_review!
        seed_exempt_employee!
        seed_lock_in_letter!
      end

      seed_contractor_for_w9!
      seed_remittance_data!
      seed_harbor_finch_kiosk_settings!
    end

    def seed_harbor_finch_kiosk_settings!
      return unless company.test_workspace_manifest["demo_fixture_key"] == Roster::KITCHEN

      outcome = Timekeeping::KioskSettings.ensure_demo_pin_only!(company)
      @seeded_items[:kiosk_settings_mode] = outcome.to_s
    end

    def assign_demo_personas!
      locked_in_ids = @active_w2.select do |emp|
        emp.employee_withholding_letters.where(letter_type: "lock_in").exists?
      end.map(&:id).to_set
      non_exempt_w4 = @active_w2.select do |emp|
        election = emp.w4_election_on(today)
        election.present? && !election.withholding_exempt? &&
          !election.source.in?(%w[default_withholding system_exempt_lapse])
      end
      any_w4 = @active_w2.select do |emp|
        emp.employee_w4_elections.where.not(source: %w[default_withholding system_exempt_lapse]).exists?
      end
      ordered_pool = (non_exempt_w4 + any_w4 + @active_w2).uniq(&:id)
      unlocked_pool = ordered_pool.reject { |emp| locked_in_ids.include?(emp.id) }
      preferred_pool = (unlocked_pool + ordered_pool).uniq(&:id)

      @new_hire = @active_w2.first
      @rehire_event = HrEmploymentSpan.rehire_events.where(company_id: company.id).order(effective_date: :desc, id: :desc).first
      @termination_event = EmployeeStatusEvent.where(company_id: company.id, event_type: "terminated")
        .joins(:employee).where(employees: { status: "terminated" })
        .order(effective_date: :desc, id: :desc).first

      if ordered_pool.size >= 4
        @lock_in_employee = preferred_pool[0]
        others = preferred_pool[1..]
        @paper_w4_employee = others[0]
        @pending_w4_employee = others[1]
        @exempt_employee = others[2]
        @combined_paper_and_exempt = false
      elsif ordered_pool.size == 3
        @lock_in_employee = preferred_pool[0]
        others = preferred_pool[1..]
        @paper_w4_employee = others[0]
        @exempt_employee = others[0]
        @pending_w4_employee = others[1]
        @combined_paper_and_exempt = true
      elsif ordered_pool.size == 2
        @lock_in_employee = preferred_pool[0]
        others = preferred_pool[1..]
        @paper_w4_employee = others[0]
        @exempt_employee = others[0]
        @pending_w4_employee = others[0]
        @combined_paper_and_exempt = true
      else
        @lock_in_employee = nil
        @paper_w4_employee = ordered_pool[0]
        @exempt_employee = ordered_pool[0]
        @pending_w4_employee = ordered_pool[0]
        @combined_paper_and_exempt = true
        @notes << "Single-worker demo roster on #{company.name} (company ##{company.id}): skipped agency lock-in letter " \
          "so it does not conflict with the exempt Form W-4 renewal scenario on #{ordered_pool[0].full_name}."
      end
    end

    def open_switch(key)
      CompanyModuleSwitch.open.find_by(company_id: company.id, key: key)
    end

    def seed_checklists_and_tasks!
      checklists_switch = open_switch("hr.checklists")
      w4_switch = open_switch("hr.w4_digital")
      return unless checklists_switch

      HrTaskWriter.seed!(
        employee: @new_hire,
        task_key: "onboarding_paperwork",
        source_type: "employee_created",
        source_id: @new_hire.id,
        module_switch_id: checklists_switch.id
      )
      if w4_switch
        HrTaskWriter.seed!(
          employee: @new_hire,
          task_key: W4HrTasks::COMPLETE,
          source_type: "employee_created",
          source_id: @new_hire.id,
          module_switch_id: w4_switch.id,
          due_on: next_open_pay_date(@new_hire) || (today + 14.days),
          due_basis: "Before first payday"
        )
      end
      @seeded_items[:new_hire_checklist_employee_id] = @new_hire.id

      if @rehire_event
        HrTaskWriter.seed!(
          employee: @rehire_event.employee,
          task_key: "onboarding_paperwork",
          source_type: "status_event",
          source_id: @rehire_event.id,
          module_switch_id: checklists_switch.id
        )
        if w4_switch
          HrTaskWriter.seed!(
            employee: @rehire_event.employee,
            task_key: W4HrTasks::COMPLETE,
            source_type: "status_event",
            source_id: @rehire_event.id,
            module_switch_id: w4_switch.id,
            due_on: next_open_pay_date(@rehire_event.employee) || (today + 14.days),
            due_basis: "Before first payday"
          )
        end
        @seeded_items[:rehire_checklist_employee_id] = @rehire_event.employee_id
      end

      if @termination_event
        HrOffboarding.seed!(@termination_event.employee, @termination_event, checklists_switch)
        @seeded_items[:offboarding_checklist_employee_id] = @termination_event.employee_id
      end
    end

    def seed_policies!
      return unless ModuleSwitch.on?(company, "hr.policies")

      handbook = find_or_create_policy!(
        policy_attrs: {
          title: DEMO_HANDBOOK_TITLE,
          owner_party: "client",
          audience_rule: { "scope" => "all_active" },
          ack_due_days: 14
        },
        version_attrs: {
          version_label: "2026.1",
          effective_on: [ today - 3.days, Date.new(2026, 1, 1) ].max,
          summary: "Core workplace conduct, attendance, tip-handling, and safety standards for demo walkthroughs.",
          master_copy_location: "Client office binder, front desk"
        }
      )

      confidentiality = find_or_create_policy!(
        policy_attrs: {
          title: DEMO_CONFIDENTIALITY_TITLE,
          owner_party: "cornerstone",
          audience_rule: { "scope" => "all_active" },
          ack_due_days: 14
        },
        version_attrs: {
          version_label: "2026.1",
          effective_on: [ today - 3.days, Date.new(2026, 1, 1) ].max,
          summary: "Payroll confidentiality and employee record handling standards for demo walkthroughs.",
          master_copy_location: "Cornerstone compliance file"
        }
      )

      if confidentiality.active?
        version = confidentiality.latest_version
        if version && !PolicyAcknowledgment.exists?(company_id: company.id, company_policy_version_id: version.id, employee_id: @new_hire.id)
          CompanyPolicies::Manager.record_acknowledgment!(
            employee: @new_hire,
            actor: actor,
            version_id: version.id,
            acknowledged_on: [ today - 1.day, version.effective_on ].max,
            paper_location: "Cornerstone compliance file (demo)",
            note: "Recorded paper sign-off for demo walkthrough."
          )
        end
      end

      @seeded_items[:policy_ids] = [ handbook, confidentiality ].select(&:active?).map(&:id)
    end

    def find_or_create_policy!(policy_attrs:, version_attrs:)
      existing = CompanyPolicy.where(company_id: company.id)
        .where("lower(btrim(title)) = ?", policy_attrs[:title].downcase)
        .first
      return existing if existing

      policy, = CompanyPolicies::Manager.create_with_initial_version!(
        company: company,
        actor: actor,
        policy_attrs: policy_attrs,
        version_attrs: version_attrs
      )
      policy
    end

    def seed_credentials!
      credentials_switch = open_switch("hr.credentials")
      return unless credentials_switch

      expiring_employee = @active_w2.first
      if @health_cert_type&.active?
        expiring_cred = EmployeeCredential.find_by(
          company_id: company.id,
          employee_id: expiring_employee.id,
          company_credential_type_id: @health_cert_type.id,
          state: "active"
        )
        expiring_cred ||= EmployeeCredentials::Manager.record!(
          employee: expiring_employee,
          actor: actor,
          attrs: {
            company_credential_type_id: @health_cert_type.id,
            issued_on: today - 350.days,
            expires_on: today + 10.days,
            identifier_last4: "4821",
            paper_location: "Client office compliance binder",
            verify: true,
            note: "Demo health certificate expiring soon for renewal walkthrough."
          }
        )
        @seeded_items[:expiring_credential_id] = expiring_cred.id
      end

      if @food_safety_type&.active? && (second_employee = @active_w2[1])
        unless EmployeeCredential.exists?(
          company_id: company.id,
          employee_id: second_employee.id,
          company_credential_type_id: @food_safety_type.id,
          state: "active"
        )
          EmployeeCredentials::Manager.record!(
            employee: second_employee,
            actor: actor,
            attrs: {
              company_credential_type_id: @food_safety_type.id,
              issued_on: today - 120.days,
              expires_on: today + 245.days,
              identifier_last4: "7319",
              paper_location: "Cornerstone compliance file",
              verify: true,
              note: "Demo current certificate for contrast against expiring credentials."
            }
          )
        end
      end

      # Seed open renewal tasks immediately without dispatching email digests.
      EmployeeCredentials::ReminderRunner.seed_due_tasks!(
        company: company,
        module_switch_id: credentials_switch.id,
        today: today
      )
    end

    def seed_i9_dates!
      i9_switch = open_switch("hr.i9_dates")
      return unless i9_switch

      span = HrEmploymentSpan.new(@new_hire, nil)
      PaperI9Tracking.seed(span, i9_switch)

      record = EmployeeI9Record.find_by!(company_id: company.id, employee_id: @new_hire.id, employment_event_id: nil)
      complete_demo_i9_record!(
        record: record,
        employee: @new_hire,
        i9_switch: i9_switch,
        default_first_work: today - 10.days,
        reverification_due_on: today + 45.days,
        note: "Demo paper I-9 Section 2 dates and reverification reminder."
      )

      if @rehire_event
        # Seed prior hire I-9 and open rehire I-9 so staff can demo Supplement B vs New Form.
        prior_span = HrEmploymentSpan.new(@rehire_event.employee, nil)
        PaperI9Tracking.seed(prior_span, i9_switch)
        prior_record = EmployeeI9Record.find_by(company_id: company.id, employee_id: @rehire_event.employee_id, employment_event_id: nil)
        if prior_record
          complete_demo_i9_record!(
            record: prior_record,
            employee: @rehire_event.employee,
            i9_switch: i9_switch,
            default_first_work: today - 90.days
          )
        end

        PaperI9Tracking.seed(HrEmploymentSpan.new(@rehire_event.employee, @rehire_event), i9_switch)
      elsif (second_employee = @active_w2[1])
        PaperI9Tracking.seed(HrEmploymentSpan.new(second_employee, nil), i9_switch)
      end

      @seeded_items[:i9_record_id] = record.id
    end

    def complete_demo_i9_record!(record:, employee:, i9_switch:, default_first_work:, reverification_due_on: nil, note: nil)
      tasks = EmployeeHrTask.where(
        company_id: company.id,
        employee_id: employee.id,
        source_type: "employee_created",
        source_id: employee.id,
        module_switch_id: i9_switch.id
      ).index_by(&:task_key)

      if (section1_task = tasks["i9_section_1"])
        ModuleSwitch.with_open!(company, "hr.i9_dates") do |switch|
          next unless switch.id == i9_switch.id

          section1_task.lock!
          locked_record = EmployeeI9Record.where(company_id: company.id).lock.find(record.id)
          if locked_record.section1_completed_on.nil? && section1_task.open?
            first_work = locked_record.first_work_day || employee.hire_date || default_first_work
            PaperI9Tracking.save!(
              section1_task,
              { completed_on: [ first_work, today ].min.iso8601, completed_by_name: employee.full_name },
              actor,
              switch,
              staff: true
            )
          end
        end
      end

      if (section2_task = tasks["i9_section_2"])
        ModuleSwitch.with_open!(company, "hr.i9_dates") do |switch|
          next unless switch.id == i9_switch.id

          section2_task.lock!
          locked_record = EmployeeI9Record.where(company_id: company.id).lock.find(record.id)
          if locked_record.section2_completed_on.nil? && section2_task.open?
            first_work = locked_record.first_work_day || employee.hire_date || default_first_work
            attrs = {
              first_work_day: first_work.iso8601,
              completed_on: [ first_work + 2.days, today ].min.iso8601,
              completed_by_name: Roster::CLIENT_MANAGER_LABEL,
              paper_location: "Client office locked HR cabinet, Drawer A"
            }
            attrs[:reverification_due_on] = reverification_due_on.iso8601 if reverification_due_on
            attrs[:note] = note if note
            PaperI9Tracking.save!(section2_task, attrs, actor, switch, staff: true)
          end
        end
      end
    rescue ModuleSwitch::Off => error
      @notes << "Skipped paper I-9 fixture dates on #{company.name}: #{error.message}"
    end

    def seed_new_hire_report!
      nh_switch = open_switch("hr.new_hire_report")
      return unless nh_switch

      span = HrEmploymentSpan.new(@new_hire, nil)
      NewHireReportTracking.seed(span, nh_switch)

      task = EmployeeHrTask.find_by(
        company_id: company.id,
        employee_id: @new_hire.id,
        task_key: NewHireReportTracking::TASK_KEY,
        source_type: "employee_created",
        source_id: @new_hire.id,
        module_switch_id: nh_switch.id
      )

      if task&.open? && NewHireReportTracking.items_for(task).none?
        start_on = [ @new_hire.hire_date || (today - 5.days), today - 2.days ].min
        NewHireReportTracking.save_dates!(task, {
          first_work_day: start_on.iso8601,
          first_compensated_on: start_on.iso8601
        })
      end

      if @rehire_event
        NewHireReportTracking.seed(HrEmploymentSpan.new(@rehire_event.employee, @rehire_event), nh_switch)
      end

      @seeded_items[:new_hire_report_task_id] = task&.id
    end

    def seed_paper_w4_and_upload!
      return unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

      existing_fixture = find_company_demo_paper_w4_election
      target_employee = existing_fixture&.employee || @paper_w4_employee
      election = nil
      blocked_note = nil

      with_w4_employee_lock(target_employee) do
        election = find_company_demo_paper_w4_election
        if election.nil?
          unless target_employee.w2_employee? && target_employee.active?
            blocked_note = "Skipped paper W-4 fixture: employee ##{target_employee.id} is no longer an active W-2 employee."
            next
          end

          edition = current_w4_edition
          received_on = [ today - 1.day, edition.available_on + 1.day ].max
          received_on = today if received_on > today
          signed_on = [ received_on - 1.day, edition.available_on ].max
          exempt = @combined_paper_and_exempt == true
          if exempt && (unrelated_exempt = target_employee.employee_w4_elections.where(withholding_exempt: true, exempt_tax_year: edition.year).recent_first.first)
            blocked_note = "Preserved existing non-fixture exempt W-4 election ##{unrelated_exempt.id} on " \
              "#{target_employee.full_name} (employee ##{target_employee.id}); skipped appending a synthetic combined exempt paper W-4."
            next
          end
          target_effective_on = pick_w4_effective_on!(
            employee: target_employee,
            received_on: received_on,
            signed_on: signed_on,
            form_year: edition.year,
            withholding_exempt: exempt,
            exempt_tax_year: exempt ? edition.year : nil
          )

          attrs = if exempt
            {
              withholding_exempt: true,
              exempt_tax_year: edition.year,
              w4_form_version: edition.year,
              w4_signed_on: signed_on.iso8601,
              received_on: received_on.iso8601,
              w4_effective_on: target_effective_on,
              w4_original_holder: "client_office",
              w4_original_location: DEMO_PAPER_W4_LOCATION
            }
          else
            {
              filing_status: "married",
              w4_step2_multiple_jobs: false,
              w4_dependent_credit: edition.step3_child_amount,
              w4_step4a_other_income: "0",
              w4_step4b_deductions: "0",
              additional_withholding: "25.00",
              withholding_exempt: false,
              nonresident_alien: false,
              w4_form_version: edition.year,
              w4_signed_on: signed_on.iso8601,
              received_on: received_on.iso8601,
              w4_effective_on: target_effective_on,
              w4_original_holder: "client_office",
              w4_original_location: DEMO_PAPER_W4_LOCATION
            }
          end

          service = W4PaperEntryService.new(
            employee: target_employee,
            attributes: attrs,
            actor: actor,
            reason: exempt ? "Demo #{edition.year} exempt paper Form W-4 with supplemental scan" : "Demo paper Form W-4 with supplemental scan",
            today: today
          )
          prepared = service.prepare!
          values = prepared.election_attrs
          begin
            W4LockInGuard.check!(employee: target_employee, values: values, on: values.fetch(:received_on))
            W4LockInGuard.check_payroll!(employee: target_employee, values: values, on: prepared.target_pay_date || values.fetch(:w4_effective_on))
          rescue W4LockInGuard::InvalidElection
            blocked_note = "Skipped paper W-4 scan fixture for #{target_employee.full_name} " \
              "(employee ##{target_employee.id}): paper W-4 entry is blocked by an active withholding lock-in."
            next
          end

          outcome = service.persist!(prepared)
          if outcome.is_a?(EmployeeW4Election)
            election = outcome
          else
            blocked_note = "Skipped paper W-4 scan fixture for #{target_employee.full_name} " \
              "(employee ##{target_employee.id}): paper W-4 entry was rejected under an active withholding lock-in " \
              "(change request ##{outcome&.id})."
          end
        end
      end

      if blocked_note
        @notes << blocked_note
        return
      end
      return unless election.is_a?(EmployeeW4Election)

      @seeded_items[:paper_w4_election_id] = election.id
      return unless ModuleSwitch.on?(company, EmployeeSignedFormUpload::SWITCH_KEY)

      # Attach synthetic scans ONLY to the explicitly identified demo fixture election.
      upload = EmployeeSignedFormUpload.find_by(
        company_id: company.id,
        employee_id: election.employee_id,
        form_kind: "w4",
        employee_w4_election_id: election.id
      )
      upload ||= upload_synthetic_paper_w4_scan!(employee: election.employee, election: election)
      @seeded_items[:paper_w4_upload_id] = upload.id
    rescue ModuleSwitch::Off => error
      @notes << "Skipped paper W-4 scan fixture on #{company.name}: #{error.message}"
    end

    def find_company_demo_paper_w4_election
      EmployeeW4Election
        .where(company_id: company.id, source: "paper", w4_source_reference: DEMO_PAPER_W4_SOURCE_REFERENCE)
        .includes(:employee)
        .recent_first
        .first
    end

    def upload_synthetic_paper_w4_scan!(employee:, election:)
      pdf_bytes = render_synthetic_w4_scan_pdf(employee: employee, election: election)
      tempfile = Tempfile.new([ "demo-paper-w4-", ".pdf" ], binmode: true)
      tempfile.write(pdf_bytes)
      tempfile.rewind

      uploaded = ActionDispatch::Http::UploadedFile.new(
        tempfile: tempfile,
        filename: "demo-w4-#{election.w4_form_version || current_w4_edition.year}-#{employee.last_name.parameterize}.pdf",
        type: "application/pdf"
      )

      SignedFormUploadService.new(
        company: company,
        employee: employee,
        actor: actor,
        form_kind: "w4",
        file: uploaded,
        received_on: election.received_on || today,
        legibility_confirmed: true,
        employee_w4_election_id: election.id,
        form_year: election.w4_form_version || current_w4_edition.year,
        notes: "Synthetic demo supplemental paper W-4 scan (no real SSN)."
      ).call!
    ensure
      tempfile&.close!
    end

    def render_synthetic_w4_scan_pdf(employee:, election:)
      pdf = PdfUnicodeFont.document(cjk: false, page_size: "LETTER", margin: 48)
      pdf.text "DEMO — SYNTHETIC PAPER FORM W-4 SUPPLEMENTAL SCAN", size: 13, style: :bold
      pdf.move_down 6
      pdf.text "Not a real tax document. Generated for Cornerstone Payroll demo walkthroughs.", size: 9
      pdf.move_down 14

      masked_ssn = employee.ssn_last_four.present? ? "***-**-#{employee.ssn_last_four}" : "Not on file"
      form_year = election.w4_form_version || current_w4_edition.year
      lines = [
        [ "Employer", company.name ],
        [ "Employee", employee.full_name ],
        [ "SSN (masked)", masked_ssn ],
        [ "Form year", form_year.to_s ],
        [ "Filing status", election.withholding_exempt? ? "Exempt (#{election.exempt_tax_year || form_year})" : election.filing_status.humanize ],
        [ "Signed date", election.w4_signed_on&.iso8601 || today.iso8601 ],
        [ "Date received", election.received_on&.iso8601 || today.iso8601 ],
        [ "Original storage", election.w4_source_reference.to_s ]
      ]
      lines.each do |label, value|
        pdf.text "#{label}: #{value}", size: 10
        pdf.move_down 4
      end
      pdf.render
    end

    def seed_pending_w4_review!
      return unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

      employee = @pending_w4_employee
      with_w4_employee_lock(employee) do |locked_company, _activation|
        existing_fixture = find_demo_pending_w4_fixture
        if existing_fixture
          if existing_fixture.pending?
            @seeded_items[:pending_w4_review_id] = existing_fixture.id
          else
            @notes << "Preserved completed pending W-4 review fixture (request ##{existing_fixture.id}, status=#{existing_fixture.status}) on #{locked_company.name} without recreating it."
          end
          next
        end

        unless employee.w2_employee? && employee.active?
          @notes << "Skipped pending W-4 review fixture: employee ##{employee.id} is no longer an active W-2 employee."
          next
        end

        if EmployeeChangeRequest.w4.pending.where(company_id: locked_company.id, employee_id: employee.id).exists?
          @notes << "Skipped pending W-4 review fixture for #{employee.full_name} (employee ##{employee.id}): another pending W-4 review already exists."
          next
        end

        submitter = find_eligible_w4_review_submitter(locked_company: locked_company, employee: employee)
        unless submitter
          @notes << "Skipped pending W-4 review fixture on #{locked_company.name} (company ##{locked_company.id}): " \
            "no eligible distinct submitter with access to this company (other than actor ##{actor.id}). " \
            "Assign a demo client manager or second staff user with company access and rerun."
          next
        end

        edition = current_w4_edition
        received_on = today
        signed_on = [ today - 1.day, edition.available_on ].max
        signed_on = today if signed_on > today

        values = W4PaperEntryService.new(
          employee: employee,
          actor: submitter,
          today: today,
          attributes: {
            filing_status: "single",
            w4_step2_multiple_jobs: true,
            w4_dependent_credit: "0",
            w4_step4a_other_income: "0",
            w4_step4b_deductions: "0",
            additional_withholding: "75.00",
            withholding_exempt: false,
            nonresident_alien: false,
            w4_form_version: edition.year,
            w4_signed_on: signed_on.iso8601,
            received_on: received_on.iso8601,
            w4_original_holder: "client_office",
            w4_original_location: DEMO_PENDING_W4_LOCATION
          }
        ).prepare_for_review!.stringify_keys

        begin
          W4LockInGuard.check!(employee: employee, values: values, on: received_on)
        rescue W4LockInGuard::InvalidElection
          @notes << "Skipped pending W-4 review fixture for #{employee.full_name} (employee ##{employee.id}): " \
            "proposed W-4 does not satisfy an active withholding lock-in letter."
          next
        end

        identity_fields = EmployeeW4Signature::SIGNER_FIELDS - [ "middle_initial" ]
        request = EmployeeChangeRequest.new(
          company_id: locked_company.id,
          employee: employee,
          requested_by: submitter,
          request_kind: "w4",
          status: :pending,
          proposed_changes: values,
          original_values: {
            "demo_fixture_key" => DEMO_PENDING_W4_FIXTURE_KEY,
            "election_id" => employee.w4_election_on(received_on)&.id,
            "election_history_through_id" => employee.employee_w4_elections.maximum(:id),
            "paper_identity" => employee.slice(*identity_fields)
              .merge("middle_initial" => employee.middle_name.to_s.first, "ssn_last4" => employee.ssn_last_four)
          }
        )
        timing = request.w4_timing
        target_date = timing.default_target&.pay_date || timing.default_target&.effective_on || received_on
        begin
          W4LockInGuard.check_payroll!(employee: employee, values: values, on: target_date)
        rescue W4LockInGuard::InvalidElection
          @notes << "Skipped pending W-4 review fixture for #{employee.full_name} (employee ##{employee.id}): " \
            "proposed W-4 would be rejected by an active withholding lock-in on payroll date #{target_date.iso8601}."
          next
        end
        request.original_values = request.original_values.merge(
          "first_w4" => timing.timing.first_w4?,
          "due_on" => timing.due_on.iso8601,
          "exempt_renewal_deadline" => timing.renewal_deadline&.iso8601
        )
        request.save!

        AuditLog.record!(
          user: actor,
          company_id: locked_company.id,
          organization_id: locked_company.organization_id,
          action: "employee_w4#submitted",
          record_type: "EmployeeChangeRequest",
          record_id: request.id,
          subject_name: employee.full_name,
          event_category: "compliance",
          metadata: { employee_id: employee.id, requested_by_id: submitter.id, demo_setup: true }
        )
        @seeded_items[:pending_w4_review_id] = request.id
      end
    rescue ModuleSwitch::Off => error
      @notes << "Skipped pending W-4 review fixture on #{company.name}: #{error.message}"
    end

    def find_demo_pending_w4_fixture
      EmployeeChangeRequest.w4
        .where(company_id: company.id)
        .where(
          "original_values ->> 'demo_fixture_key' = :fixture_key OR proposed_changes ->> 'w4_source_reference' = :source_ref",
          fixture_key: DEMO_PENDING_W4_FIXTURE_KEY,
          source_ref: DEMO_PENDING_W4_SOURCE_REFERENCE
        )
        .order(:id)
        .first
    end

    # Require an active, distinct user who actually has access to this company
    # (never falling back to actor or an unrelated organization user) so the
    # operator can review and approve the pending W-4 without hitting the
    # same-person review rule.
    def find_eligible_w4_review_submitter(locked_company:, employee:)
      client_managed = CompanyFeatures.for(locked_company).client_managed_employee_lifecycle?
      client_managers = User.active
        .where(role: "client", organization_id: locked_company.organization_id)
        .where.not(client_access_level: "viewer")
        .where.not(id: actor.id)
        .where(id: CompanyAssignment.active_access.where(company_id: locked_company.id).select(:user_id))
        .order(:id)
        .lock
        .to_a

      other_staff = User.active
        .where(organization_id: locked_company.organization_id)
        .where.not(id: actor.id)
        .where.not(role: %w[client portal_employee])
        .order(:id)
        .lock
        .to_a

      (client_managers + other_staff).find do |candidate|
        locked_company.company_assignments.where(user_id: candidate.id).lock.load
        own = if client_managed
          EmployeeProfileIdentity.own_record_for_client_managed?(employee, candidate)
        else
          EmployeeProfileIdentity.own_record?(employee, candidate)
        end
        candidate.payroll_access_allowed?(deactivate_closed_practice: false) &&
          candidate.can_access_company?(locked_company.id) &&
          !own
      end
    end

    def seed_exempt_employee!
      return unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

      edition = current_w4_edition
      existing_fixture = find_company_demo_exempt_w4_election(edition_year: edition.year)
      employee = existing_fixture&.employee || @exempt_employee
      with_w4_employee_lock(employee) do |locked_company, _activation|
        existing = find_company_demo_exempt_w4_election(edition_year: edition.year)
        if existing
          @seeded_items[:exempt_w4_election_id] = existing.id
          next
        end

        unless employee.w2_employee? && employee.active?
          @notes << "Skipped exempt W-4 fixture: employee ##{employee.id} is no longer an active W-2 employee."
          next
        end

        if (unrelated_exempt = employee.employee_w4_elections.where(withholding_exempt: true, exempt_tax_year: edition.year).recent_first.first)
          @notes << "Preserved existing non-fixture exempt W-4 election ##{unrelated_exempt.id} on " \
            "#{employee.full_name} (employee ##{employee.id}); skipped creating a demo exempt W-4."
          next
        end

        received_on = [ today - 1.day, edition.available_on + 1.day ].max
        received_on = today if received_on > today
        signed_on = [ received_on - 1.day, edition.available_on ].max
        target_effective_on = pick_w4_effective_on!(
          employee: employee,
          received_on: received_on,
          signed_on: signed_on,
          form_year: edition.year,
          withholding_exempt: true,
          exempt_tax_year: edition.year
        )

        service = W4PaperEntryService.new(
          employee: employee,
          actor: actor,
          today: today,
          reason: "Demo #{edition.year} exempt Form W-4 due for #{edition.exempt_renewal_deadline.iso8601} renewal",
          attributes: {
            withholding_exempt: true,
            exempt_tax_year: edition.year,
            w4_form_version: edition.year,
            w4_signed_on: signed_on.iso8601,
            received_on: received_on.iso8601,
            w4_effective_on: target_effective_on,
            w4_original_holder: "cornerstone_file",
            w4_original_location: DEMO_EXEMPT_W4_LOCATION
          }
        )
        prepared = service.prepare!
        values = prepared.election_attrs
        begin
          W4LockInGuard.check!(employee: employee, values: values, on: values.fetch(:received_on))
          W4LockInGuard.check_payroll!(employee: employee, values: values, on: prepared.target_pay_date || values.fetch(:w4_effective_on))
        rescue W4LockInGuard::InvalidElection
          @notes << "Skipped exempt W-4 fixture for #{employee.full_name} (employee ##{employee.id}): " \
            "exempt entry is blocked by an active withholding lock-in."
          next
        end

        outcome = service.persist!(prepared)
        if outcome.is_a?(EmployeeW4Election)
          @seeded_items[:exempt_w4_election_id] = outcome.id
        else
          @notes << "Skipped exempt W-4 fixture for #{employee.full_name} (employee ##{employee.id}): " \
            "exempt entry was rejected under an active withholding lock-in (change request ##{outcome&.id})."
        end
      end
    rescue ModuleSwitch::Off => error
      @notes << "Skipped exempt W-4 fixture on #{company.name}: #{error.message}"
    end

    def find_company_demo_exempt_w4_election(edition_year:)
      EmployeeW4Election
        .where(
          company_id: company.id,
          withholding_exempt: true,
          exempt_tax_year: edition_year,
          w4_source_reference: [ DEMO_EXEMPT_W4_SOURCE_REFERENCE, DEMO_PAPER_W4_SOURCE_REFERENCE ]
        )
        .includes(:employee)
        .recent_first
        .first
    end

    def seed_lock_in_letter!
      return unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

      existing_fixture = find_company_demo_lock_in_letter
      employee = existing_fixture&.employee || @lock_in_employee
      return unless employee

      with_w4_employee_lock(employee) do |locked_company, activation|
        existing = find_company_demo_lock_in_letter
        if existing
          @seeded_items[:lock_in_letter_id] = existing.id
          next
        end

        unless employee.w2_employee? && employee.active?
          @notes << "Skipped lock-in letter fixture: employee ##{employee.id} is no longer an active W-2 employee."
          next
        end

        if employee.w4_election_on(today)&.withholding_exempt?
          @notes << "Skipped lock-in letter fixture on #{locked_company.name} (company ##{locked_company.id}): " \
            "selected employee #{employee.full_name} (employee ##{employee.id}) has an exempt W-4."
          next
        end

        if (unrelated_lock_in = employee.employee_withholding_letters.where(letter_type: "lock_in").order(:id).first)
          @notes << "Preserved existing non-fixture lock-in letter ##{unrelated_lock_in.id} on " \
            "#{employee.full_name} (employee ##{employee.id}); skipped creating demo lock-in #{DEMO_LOCK_IN_REFERENCE}."
          next
        end

        letter = W4WithholdingLetterRecording.new(
          employee: employee,
          actor: actor,
          attributes: {
            agency: "irs",
            letter_type: "lock_in",
            letter_date: (today - 10.days).iso8601,
            received_on: (today - 5.days).iso8601,
            begin_on: (today + 50.days).iso8601,
            filing_status: "single",
            adjustments: {
              w4_step2_multiple_jobs: true,
              w4_dependent_credit: "0",
              w4_step4a_other_income: "0",
              w4_step4b_deductions: "0",
              additional_withholding: "50.00"
            },
            reference: DEMO_LOCK_IN_REFERENCE,
            copy_owner: "cornerstone"
          }
        ).call!(activation: activation)

        @seeded_items[:lock_in_letter_id] = letter.id
      end
    rescue ModuleSwitch::Off => error
      @notes << "Skipped lock-in letter fixture on #{company.name}: #{error.message}"
    end

    def find_company_demo_lock_in_letter
      EmployeeWithholdingLetter
        .where(company_id: company.id, letter_type: "lock_in", reference: DEMO_LOCK_IN_REFERENCE)
        .includes(:employee)
        .order(:id)
        .first
    end

    def seed_contractor_for_w9!
      contractor = Employee.where(company_id: company.id, employment_type: "contractor")
        .find_by(contractor_ein: DEMO_CONTRACTOR_EIN) ||
        Employee.where(company_id: company.id, employment_type: "contractor", status: "active", w9_on_file: false)
          .order(:id).first

      unless contractor
        contractor = Employee.create!(
          company: company,
          first_name: "Contractor",
          last_name: "01",
          business_name: "Finch Cove Maintenance LLC",
          employment_type: "contractor",
          contractor_type: "business",
          contractor_pay_type: "flat_fee",
          contractor_ein: DEMO_CONTRACTOR_EIN,
          w9_on_file: false,
          email: DEMO_CONTRACTOR_EMAIL,
          phone: "(671) 555-0195",
          pay_rate: BigDecimal("450.00"),
          pay_frequency: company.pay_frequency.presence || "biweekly",
          status: "active",
          hire_date: [ today - 14.days, Date.new(2026, 7, 13) ].max,
          payment_delivery_method: "paper_check",
          address_line1: "401 #{Roster::EMPLOYEE_STREET}",
          city: Roster::EMPLOYEE_CITY,
          state: Roster::EMPLOYEE_STATE,
          zip: Roster::EMPLOYEE_ZIP
        )
      end

      @seeded_items[:w9_contractor_id] = contractor.id
    end

    def seed_remittance_data!
      return if company.legacy_demo?
      return unless ModuleSwitch.on?(company, RemittanceSettlement::SWITCH_KEY)

      authority = PayrollLiabilityPostingService::GUAM_DRT
      category = RemittanceSettlements::FitCheckStatus::FIT_CATEGORY

      Company.transaction(requires_new: true) do
        locked_company = Company.lock.find(company.id)
        ModuleSwitch.with_open!(locked_company, RemittanceSettlement::SWITCH_KEY) do
          committed_periods = locked_company.pay_periods.reportable_committed.order(pay_date: :desc, id: :desc).limit(12).to_a
          next if committed_periods.empty?

          # Fast path: only treat a CURRENT, APPLIED demo fixture settlement as already seeded.
          existing_applied = find_applied_demo_remittance_settlement
          if existing_applied
            attestation_period_id = existing_applied.intended_allocation.first&.fetch("pay_period_id", nil) || committed_periods.first.id
            attestation_period = locked_company.pay_periods.find_by(id: attestation_period_id)
            if attestation_period
              ensure_wage_delivery_attestation!(attestation_period)
            else
              @notes << "Skipped wage delivery attestation on #{locked_company.name} (company ##{locked_company.id}): " \
                "allocated pay period ##{attestation_period_id} for settlement ##{existing_applied.id} was not found."
            end
            @seeded_items[:remittance_settlement_id] = existing_applied.id
            next
          end

          candidate = select_clean_remittance_candidate(committed_periods, authority: authority, category: category)
          unless candidate
            ensure_wage_delivery_attestation!(committed_periods.first)
            @notes << "Skipped synthetic DRT remittance settlement on #{locked_company.name} (company ##{locked_company.id}): " \
              "no committed pay period has a clean, unreserved Guam DRT FIT balance without existing payment evidence or prior fixture rows."
            next
          end

          period = candidate.fetch(:period)
          drt_amount = candidate.fetch(:amount)
          idempotency_key = candidate.fetch(:idempotency_key)

          ensure_wage_delivery_attestation!(period)

          PayrollLiabilityObligationDueDate.find_or_create_by!(
            company: locked_company,
            pay_period: period,
            authority: authority
          ) do |record|
            record.due_date = period.pay_date + 15.days
            record.updated_by = actor
          end

          settled_on = [ period.pay_date, today ].min
          result = RemittanceSettlements::RecordRemittanceService.new(
            company: locked_company,
            actor: actor,
            evidence: {
              authority: authority,
              payer: "cornerstone",
              payer_name: "Cornerstone Payroll (Demo)",
              method: "ach",
              reference: "DEMO-DRT-#{period.pay_date.strftime('%Y%m%d')}-P#{period.id}",
              evidence_kind: "electronic_confirmation",
              settled_on: settled_on.iso8601,
              amount: drt_amount.to_s("F"),
              idempotency_key: idempotency_key,
              note: "Demo Guam DRT remittance settlement recorded for committed payroll walkthrough.",
              intended_allocation: [
                { pay_period_id: period.id, category: category, amount: drt_amount.to_s("F") }
              ]
            }
          ).call

          settlement = result.settlement.reload
          if settlement.applications.active.exists? && settlement.unapplied_amount.zero?
            @seeded_items[:remittance_settlement_id] = settlement.id
          else
            @seeded_items.delete(:wage_delivery_attestation_id)
            raise UnappliedDemoRemittance,
              "Rolled back synthetic DRT settlement on #{locked_company.name} (company ##{locked_company.id}): " \
              "recording did not cleanly apply (#{result.review_message || 'unapplied balance remained'})."
          end
        end
      end
    rescue UnappliedDemoRemittance => error
      @notes << error.message
    rescue ModuleSwitch::Off, RemittanceSettlements::RecordRemittanceService::Error => error
      @seeded_items.delete(:wage_delivery_attestation_id)
      @notes << "Skipped synthetic DRT remittance settlement on #{company.name} (company ##{company.id}): #{error.message}"
    end

    def find_applied_demo_remittance_settlement
      RemittanceSettlement.current
        .where(company_id: company.id)
        .where("idempotency_key LIKE ?", "demo-enable-features:company-#{company.id}:%")
        .order(:id)
        .detect { |settlement| settlement.applications.active.exists? && settlement.unapplied_amount.zero? }
    end

    def select_clean_remittance_candidate(committed_periods, authority:, category:)
      reversed = PayrollLiabilityPosting.reversals.select(:source_posting_id)
      recipient_name = "treasurer of guam"

      committed_periods.each do |period|
        idempotency_key = "demo-enable-features:company-#{company.id}:period-#{period.id}:drt-fit"
        next if RemittanceSettlement.where(company_id: company.id, idempotency_key: idempotency_key).exists?

        entries = company.payroll_liability_entries
          .joins(:payroll_liability_posting)
          .merge(PayrollLiabilityPosting.source_postings.where(pay_period_id: period.id).where.not(id: reversed))
          .where(authority: authority, category: category)
        entry_ids = entries.pluck(:id)
        next if entry_ids.empty?

        drt_amount = entries.sum(:amount).to_d.round(2)
        next unless drt_amount.positive?

        # Skip any period that already has active check allocations, paid/unpaid DRT instruments,
        # prepared reservations, or unapplied settlements for this FIT obligation.
        next if PayrollLiabilityCheckAllocation.joins(:non_employee_check)
          .where(company_id: company.id, payroll_liability_entry_id: entry_ids)
          .where(non_employee_checks: { voided: false })
          .exists?

        drt_checks = NonEmployeeCheck.active.where(company_id: company.id)
          .where.not(check_type: "contractor")
          .where("LOWER(btrim(regexp_replace(payable_to, '\\s+', ' ', 'g'))) = ?", recipient_name)
        next if drt_checks.where(pay_period_id: period.id).exists?
        next if RemittanceSettlement.unresolved_for_period(period, category: category, authority: authority).exists?

        return { period: period, amount: drt_amount, idempotency_key: idempotency_key }
      end

      nil
    end

    def ensure_wage_delivery_attestation!(period)
      existing_id = WageDeliveryAttestation.where(company_id: company.id, pay_period_id: period.id).current.pick(:id)
      if existing_id
        @seeded_items[:wage_delivery_attestation_id] = existing_id
        return
      end

      delivered_on = [ period.pay_date, today ].min
      delivered_on = period.start_date if delivered_on < period.start_date
      attestation = RemittanceSettlements::AttestWageDelivery.call(
        company: company,
        actor: actor,
        pay_period_id: period.id,
        delivered_on: delivered_on.iso8601,
        basis: "bank_statement",
        note: "Demo wage delivery attestation for committed payroll walkthrough."
      )
      @seeded_items[:wage_delivery_attestation_id] = attestation.id
    end

    def pick_w4_effective_on!(employee:, received_on:, signed_on:, form_year:, withholding_exempt:, exempt_tax_year:)
      payload = W4PaperEntryService.timing_payload(
        company: company,
        employee: employee,
        received_on: received_on.iso8601,
        signed_on: signed_on.iso8601,
        form_year: form_year,
        withholding_exempt: withholding_exempt,
        exempt_tax_year: exempt_tax_year,
        today: today
      )
      payload[:default_effective_on] || payload[:targets]&.first&.fetch(:effective_on) ||
        raise(Refused, "No eligible Form W-4 effective date available for #{employee.full_name}")
    end

    def next_open_pay_date(employee)
      W4Timing.new(employee: employee, received_on: today, signed_on: today, first_w4: false, today: today)
        .apply_by&.pay_date
    end

    def gates_left_in_place
      gates = [
        "Admin second-factor verification on ModuleSwitch.turn_on!, EmployeeAppSwitch::Update#call, and HTTP switch endpoints (unchanged for real companies and browser requests).",
        "W4GoLiveGates as the single authority for self-service and assisted W-4 signing (enforced employee MFA via REQUIRE_MFA=true + second factor within 10 minutes, ASSISTED_W4_PROXY_SIGNING_SECRET, real-company W4_DRT_ANSWER_REFERENCE or W4_AGENCY_POSITION_REFERENCE, approved W4CeremonyVersion rows, and facilitator second factor for every non-demo company in every deployment).",
        "Global W9CeremonyVersion draft rejection for all non-demo companies.",
        "DemoOutbound / DEMO_EMAIL_ALLOWLIST containment on all outbound emails and invitations."
      ]
      if company.legacy_demo?
        gates << "Legacy demo DB trigger (prevent_demo_company_external_records) prevents liability postings and remittance settlements until converted via demo:convert_to_flag."
      end
      gates
    end
  end
end
