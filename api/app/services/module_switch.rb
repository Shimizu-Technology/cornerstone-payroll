# frozen_string_literal: true

module ModuleSwitch
  # docs/certified-payroll/BUILD_PLAN.md CP-0.1. Parent switch for the
  # certified payroll add-on; demo-only until the real-client release (CP-5.3).
  CERTIFIED_PAYROLL_KEY = "payroll.certified_payroll"
  # docs/certified-payroll/BUILD_PLAN.md CP-2.2. Child of certified payroll:
  # per-project portal code mappings and the CSV export of a weekly report.
  CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY = "payroll.certified_payroll.portal_exports"
  # Books step 1. Accounts, account choices and signed payroll entries for a
  # client's own books (Books::Write). Demo-only until its page ships.
  ACCOUNTING_ENTRIES_KEY = "payroll.accounting_entries"
  FILING_CORRECTIONS_AND_NOTICES_KEY = "payroll.filing_corrections_and_notices"
  FIRM_OPS_KEY = "payroll.firm_ops"
  # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8. A general client feature, so
  # it doesn't join NEW_SHAPE_DEMO_ONLY_KEYS.
  LOAN_DEDUCTION_SCHEDULES_KEY = "payroll.loan_deduction_schedules"
  # Prior-provider history for more than one tax year (M4.5 Phase 3). Off by
  # default; history recorded while it is on keeps needing client
  # administration to activate or reverse after it is turned off.
  REGISTER_IMPORT_KEY = "payroll.register_import"
  WEBSITE_PUBLISHING_KEY = "company.website.publishing"
  WEBSITE_ISOLATION_BLOCKER = "Website data isolation isn't ready, so Website publishing can't be turned on."
  # docs/TIMEKEEPING_PHONE_CLOCK_GA.md. Generally available: a real company can
  # turn it on once every gate below holds. Spelled out here (not read from
  # Timekeeping::PhoneClock) so loading ModuleSwitch never loads timekeeping.
  PHONE_CLOCK_KEY = "timekeeping.phone_clock"
  PHONE_CLOCK_SINGLE_CLOCK_BLOCKER =
    "Disconnect or deactivate the active external timekeeping source before turning on Phone clock " \
    "so workers cannot clock in two systems."
  # The same rule seen from the other side: connecting or reactivating an
  # external source while Phone clock is on would leave two clocks open.
  PHONE_CLOCK_SOURCE_BLOCKER =
    "Turn off Phone clock before connecting or reactivating an external timekeeping source " \
    "so workers cannot clock in two systems."
  # Recorded in the checks of an activation made by #turn_on_for_rehearsal!, so the row
  # reads as off again wherever the rehearsal conditions no longer hold.
  REHEARSAL_WAIVER_CHECK_KEY = "second_factor_waived_for_rehearsal"
  REHEARSAL_WAIVER_CHECK_LABEL = "Second factor waived for the isolated rehearsal (practice company only)"
  # The only whitespace a readiness result may consist of while still counting as blank.
  # Mirrored exactly in CompanyModuleSwitch.phone_clock_go_live_ready (SQL btrim).
  READINESS_BLANK_CHARACTERS = " \t\n\r\f\v"
  # Cutoff notices left the demo-only list for AIRE's Jan 1 cutover. A real
  # company opts in per company, and the switch also opens leave requests and
  # worker statements there (Timekeeping::RealCompanyRollout), so a company
  # with only Phone clock on keeps none of Phase 3.
  CUTOFF_CONTROLS_KEY = "timekeeping.cutoff_controls"
  CUTOFF_CONTROLS_READINESS_BLOCKER =
    "Cutoff notices can be turned on only for an active company that runs live payroll."
  # Clock rules, hours alerts, work category switches, auto-approval and
  # reversible review batches (Timekeeping::ClockRules). Demo companies have
  # them with Phone clock; a real company only after an admin turns this on
  # for it, on top of cutoff notices, so a company with only Phone clock (or
  # Phone clock and cutoff notices) on sees no change.
  CLOCK_RULES_KEY = "timekeeping.clock_rules"
  CLOCK_RULES_READINESS_BLOCKER =
    "Clock rules can be turned on only for an active company that runs live payroll."
  # Final pay rehearsals and separation previews
  # (Timekeeping::FinalPayRehearsal). Demo companies have them with Phone
  # clock; a real company only after an admin turns this on for it, on top of
  # cutoff notices, which it needs before Payroll time can fill the final
  # payroll a rehearsal reads (Timekeeping::NativePayOwnership). The database guard on timekeeping_final_pay_rehearsals checks this key too.
  FINAL_PAY_REHEARSAL_KEY = "timekeeping.final_pay_rehearsal"
  FINAL_PAY_REHEARSAL_READINESS_BLOCKER =
    "Final pay rehearsal can be turned on only for an active company that runs live payroll."
  # Onboarding form requests (spec v5 §5): sending, the tracker, reminders,
  # client manager reviews, Engage and quarantine. Off by default, so the
  # client manager settings in OperatingProfileCatalog do nothing until a
  # company's switch is on (ClientManagerPolicy).
  FORM_REQUESTS_KEY = "hr.form_requests"
  PHONE_CLOCK_REHEARSAL_ONLY_ERROR = "Rehearsal activation is allowed only for the practice company in the isolated rehearsal"

  KEYS = %w[
    hr.checklists
    hr.checklists.client_view
    hr.i9_dates
    hr.new_hire_report
    hr.policies
    hr.credentials
    hr.final_pay_proof
    hr.w4_summary
    hr.w4_digital
    hr.w4_assisted_signing
    hr.w9_digital
    hr.signed_form_uploads
    hr.pto_handoff
    hr.form_requests
    payroll.remittance_estimates
    payroll.remittance_recording
    payroll.remittance_tax_dates
    payroll.remittance_client_view
    payroll.remittance_queue
    payroll.filing_corrections_and_notices
    payroll.register_import
    timekeeping.phone_clock
    payroll.firm_ops
    payroll.loan_deduction_schedules
    company.website.publishing
    payroll.certified_payroll
    timekeeping.cutoff_controls
    timekeeping.clock_rules
    timekeeping.final_pay_rehearsal
    payroll.certified_payroll.portal_exports
    payroll.accounting_entries
  ].freeze

  # Switch keys acquired in canonical sorted order at payroll commit, corrective
  # paycheck, rollback, and demo-seed transaction entry before PayPeriod locks.
  # payroll.firm_ops is included so fulfillment step generation reads a
  # switch state that a concurrent turn-off cannot change underneath it.
  # payroll.certified_payroll is included so the certified money gate reads a
  # switch state a turn-off can't change during approve or commit
  # (docs/certified-payroll/CALCULATION_DESIGN.md D5, §2.2).
  PAYROLL_LIFECYCLE_LOCK_KEYS = [
    CERTIFIED_PAYROLL_KEY,
    FILING_CORRECTIONS_AND_NOTICES_KEY,
    FIRM_OPS_KEY,
    LOAN_DEDUCTION_SCHEDULES_KEY
  ].sort.freeze

  PARENTS = {
    "hr.checklists.client_view" => "hr.checklists",
    "hr.i9_dates" => "hr.checklists",
    "hr.new_hire_report" => "hr.checklists",
    "hr.policies" => "hr.checklists",
    "hr.credentials" => "hr.checklists",
    "hr.final_pay_proof" => "hr.checklists",
    "hr.w4_digital" => "hr.w4_summary",
    "hr.w4_assisted_signing" => "hr.w4_digital",
    "hr.form_requests" => "hr.checklists",
    "payroll.remittance_tax_dates" => "payroll.remittance_estimates",
    "payroll.remittance_client_view" => "payroll.remittance_recording",
    "payroll.remittance_queue" => "payroll.remittance_estimates",
    "timekeeping.cutoff_controls" => "timekeeping.phone_clock",
    "timekeeping.clock_rules" => "timekeeping.cutoff_controls",
    "timekeeping.final_pay_rehearsal" => "timekeeping.cutoff_controls",
    "payroll.certified_payroll.portal_exports" => "payroll.certified_payroll"
  }.freeze

  LABELS = KEYS.zip([
    "Staff checklists", "Client checklists", "Paper I-9 dates", "New-hire reporting", "Policies",
    "Credentials", "Final-pay proof", "Paper W-4 summary", "Digital W-4", "Assisted in-person W-4 signing", "Digital W-9", "Signed paper form uploads", "PTO handoff", "Form requests and client manager reviews", "Remittance estimates",
    "Remittance recording", "Tax deposit dates", "Client remittance view", "Remittance queue",
    "Corrected filings, notices & commit receipts", "Register import across tax years", "Phone clock",
    "Run deadlines & cycle reminders", "Scheduled loan deductions", "Website publishing", "Certified payroll",
    "Timekeeping cutoff notices & reminders", "Clock rules, hours alerts & review batches",
    "Final pay rehearsal", "Certified payroll portal exports", "Payroll accounting entries"
  ]).to_h.freeze

  CREDENTIALS_BLOCKER = "Add at least one active credential type before turning on Credentials."
  LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER =
    "Confirm an automatic pay schedule for this client before turning on scheduled loan deductions."
  # Phone clock and cutoff notices left this list at GA; their gates are in
  # #validate_turn_on_prerequisites!.
  DEMO_ONLY_KEY_BLOCKERS = {
    CERTIFIED_PAYROLL_KEY => "Certified payroll is available for demo companies only until release.",
    CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY => "Certified payroll portal exports are available for demo companies only until release.",
    ACCOUNTING_ENTRIES_KEY => "Payroll accounting entries are available for demo companies only until release."
  }.freeze
  DEMO_ONLY_KEYS = DEMO_ONLY_KEY_BLOCKERS.keys.freeze
  DEMO_SETUP_REASON = "Demo company setup"
  REHEARSAL_SETUP_REASON = "Isolated rehearsal setup"
  DEMO_ONLY_ACTIVATION_ERROR = "Demo activation is allowed only for demo companies"
  NEW_SHAPE_DEMO_ONLY_KEYS = [ FILING_CORRECTIONS_AND_NOTICES_KEY, FIRM_OPS_KEY, REGISTER_IMPORT_KEY ].freeze
  NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR = "This module can only be enabled on a new-shape demo company"

  # Turning these on needs the admin's own second factor verified within
  # MfaPolicy::STEP_UP_MAX_AGE_MINUTES, with no first-factor fallback while
  # REQUIRE_MFA is off. Not an activation blocker: the admin can verify and
  # retry (CompanyModuleSwitchesController answers with Clerk's prompt).
  SECOND_FACTOR_KEYS = %W[
    hr.w4_digital hr.w4_assisted_signing hr.w9_digital hr.signed_form_uploads hr.form_requests #{CERTIFIED_PAYROLL_KEY} #{PHONE_CLOCK_KEY}
  ].freeze

  # Keys whose behaviour ships in a later update. They can be turned on, and
  # the status shows this note until the behaviour arrives.
  NOTES = {
    LOAN_DEDUCTION_SCHEDULES_KEY => "Not usable yet: screens and calculations arrive in follow-up releases.",
    CERTIFIED_PAYROLL_KEY => "Not usable yet: screens arrive in follow-up releases.",
    CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY => "Custom CSV only for now: LCPtracker and eMars layouts arrive once sample files are confirmed.",
    ACCOUNTING_ENTRIES_KEY => "Demo clients only. Open Accounting entries in the client's menu to check and sign an entry."
  }.freeze

  PHONE_CLOCK_GO_LIVE_CHECK_KEYS = %w[workweek_and_breaks walkthrough].freeze

  CHECKS = {
    "hr.checklists.client_view" => { "staff_script" => "Staff checklist walkthrough passed for this client" },
    "hr.new_hire_report" => { "submitter" => "Who submits new-hire reports for this employer?" },
    "hr.w4_digital" => { "staff_script" => "Staff paper W-4 and exempt walkthrough passed for this client" },
    "hr.w9_digital" => { "w9_walkthrough" => "Digital W-9 invite, paper upload, and review walkthrough passed for this client" },
    "hr.form_requests" => {
      "manager_two_step" => "Every client manager who will review forms has two-step sign-in set up",
      "manager_walkthrough" => "Client manager review walkthrough passed for this client"
    },
    "hr.signed_form_uploads" => {
      "upload_walkthrough" => "Signed paper form upload, download, private-bucket and role-restriction walkthrough passed for this client",
      "r2_private_bucket" => "Production bucket has no r2.dev or custom-domain public access",
      "r2_no_overwrite_412" => "A second PUT to the same key on staging R2 returns 412"
    },
    "hr.final_pay_proof" => {
      "discharge_ui" => "Confirmation that the discharge workflow is available",
      "discharge_rule" => "Recorded counsel-approved discharge rule, or “none yet”"
    },
    "payroll.remittance_estimates" => {
      "pay_schedule" => "Confirmed regular pay schedule",
      "counting_rule" => "Approved counting rule",
      "earlier_terms" => "Confirmation that earlier terms were reviewed for each recipient"
    },
    "payroll.remittance_recording" => { "payer" => "Approved payer for each recipient" },
    "payroll.remittance_tax_dates" => { "deposit_schedule" => "Confirmed deposit schedule" },
    "payroll.remittance_client_view" => { "recording_period" => "Full pay period with remittance recording in use" },
    LOAN_DEDUCTION_SCHEDULES_KEY => {
      "pay_schedule" => "Confirmed automatic pay schedule reviewed for this client",
      "demo_script" => "Demo test payroll script passed (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10)"
    },
    PHONE_CLOCK_KEY => {
      "workweek_and_breaks" => "Confirmed workweek, break and meal rules with the client",
      "walkthrough" => "Phone clock and kiosk walkthrough passed for this client (clock in, break, clock out, shift review)"
    },
    CERTIFIED_PAYROLL_KEY => {
      "pay_schedule" => "Confirmed pay schedule meets each project regime's weekly-pay rule",
      "workweek" => "Confirmed workweek",
      "certifying_official" => "Named certifying official with two-step sign-in set up",
      "demo_script" => "Certified payroll demo rehearsal passed"
    }
  }.freeze

  class Error < StandardError; end
  class Off < Error; end
  class Conflict < Error; end
  class Forbidden < Error; end
  class Invalid < Error; end
  class StepUpRequired < Error; end
  class OrganizationChanged < Error; end

  class NotReady < Invalid
    attr_reader :failures

    def initialize(failures)
      @failures = failures
      super(failures.map(&:detail).join(" "))
    end
  end

  class << self
    def demo_only_key?(key)
      DEMO_ONLY_KEYS.include?(key)
    end

    def demo_only_blocker(key)
      DEMO_ONLY_KEY_BLOCKERS.fetch(key)
    end

    def key_allowed_for_company?(company, key)
      return false unless company.present? && !company.practice_copy?
      return !demo_only_refused?(company, key) if demo_only_key?(key)

      true
    end

    # A demo-only key on a company that isn't a demo.
    def demo_only_refused?(company, key)
      demo_only_key?(key) && !company.demo?
    end

    def on?(company, key)
      key_allowed_for_company?(company, key) && effective_open_activation(company, key).present?
    end

    # The company's open activations by key, in one read, for a request that asks about
    # several keys (display only). Ask #on_among? about each key; it applies the same
    # rules as #on? (practice copies, go-live results, rehearsal rows) without another query.
    def open_activations(company)
      return {} if company.nil? || company.practice_copy?

      CompanyModuleSwitch.open.where(company_id: company.id).index_by(&:key)
    end

    # Same answer, in the same order of checks, as #on? (a missing company or a practice copy
    # is off before the key is even looked at), for activations read by #open_activations.
    def on_among?(company, key, activations)
      return false unless key_allowed_for_company?(company, key)
      raise Invalid, "Unknown module key" unless KEYS.include?(key)

      activation = activations[key]
      activation.present? && activation.company_id == company.id && !inert_activation?(company, activation)
    end

    # The id of the company's open, effective activation of the key, or nil. Use this
    # instead of reading CompanyModuleSwitch.open directly, which would count a row
    # the rules below keep inert.
    def open_activation_id(company, key)
      return unless key_allowed_for_company?(company, key)

      effective_open_activation(company, key)&.id
    end

    # Whether any company has the key open and effective (display and readiness
    # checks only). A real company's Phone clock rows count under the same rules as
    # #on?: with go-live results, and for a rehearsal row only while the rehearsal
    # conditions hold for its company (see #inert_activation?).
    def any_open?(key)
      raise Invalid, "Unknown module key" unless KEYS.include?(key)
      return CompanyModuleSwitch.open.where(key: key).exists? unless key == PHONE_CLOCK_KEY

      open_rows = CompanyModuleSwitch.open.where(key: key).joins(:company)
      return true if open_rows.where(companies: { demo: true }).exists?

      open_rows.where(companies: { demo: false }).phone_clock_go_live_ready.includes(:company).any? do |activation|
        !inert_activation?(activation.company, activation)
      end
    end

    # A real company's open Phone clock row counts only if it carries the
    # go-live readiness results #turn_on! records, as non-blank strings. A row
    # that predates general availability, or was written another way, stays
    # inert until an admin turns Phone clock on through the gates (which
    # replaces it). A row made by #turn_on_for_rehearsal! also stays inert once
    # the rehearsal conditions stop holding for its company.
    def inert_activation?(company, activation)
      return false unless phone_clock_gated?(company, activation.key)
      return true unless go_live_checks_recorded?(activation.checks)

      rehearsal_waiver_recorded?(activation.checks) && !rehearsal_practice_company?(company)
    end

    # Whether the company has ever properly turned the key on (display only).
    def ever_activated?(company, key)
      return false unless key_allowed_for_company?(company, key)

      history_for(company, key).to_a.any? { |activation| !inert_activation?(company, activation) }
    end

    # Companies (of those given) that have ever properly turned the key on.
    def ever_activated_company_ids(companies, key)
      eligible = Array(companies).select { |company| key_allowed_for_company?(company, key) }
      return [] if eligible.empty?

      gated, plain = eligible.partition { |company| phone_clock_gated?(company, key) }
      ids = CompanyModuleSwitch.where(company_id: plain.map(&:id), key: key).distinct.pluck(:company_id)
      ids += effective_gated_company_ids(gated, CompanyModuleSwitch.phone_clock_go_live_ready.where(key: key)) if gated.any?
      ids
    end

    # Display read only: never use this to authorize a write.
    def enabled_company_ids(companies, key)
      raise Invalid, "Unknown module key" unless KEYS.include?(key)

      eligible_ids = Array(companies).filter_map { |company| company.id if key_allowed_for_company?(company, key) }
      return [] if eligible_ids.empty?

      eligible = Array(companies).select { |company| eligible_ids.include?(company.id) }
      gated, plain = eligible.partition { |company| phone_clock_gated?(company, key) }
      ids = CompanyModuleSwitch.open.where(company_id: plain.map(&:id), key: key).distinct.pluck(:company_id)
      ids += effective_gated_company_ids(gated, CompanyModuleSwitch.open.phone_clock_go_live_ready.where(key: key)) if gated.any?
      ids
    end

    def with_open!(company, key)
      with_activation(company, key, required: true) { |activation| yield activation }
    end

    def with_open_or_skip(company, key)
      with_activation(company, key, required: false) { |activation| yield activation }
    end

    # Locks a parent activation first, then any open children in ascending id
    # order, matching #turn_off! so multi-switch readers/writers never deadlock
    # with a concurrent parent switch-off.
    def with_open_family(company, parent_key:, required_keys:, optional_keys: [], raise_if_off: false)
      raise Invalid, "Unknown module key" unless KEYS.include?(parent_key)
      all_keys = (Array(required_keys) + Array(optional_keys)).uniq
      all_keys.each do |key|
        raise Invalid, "Unknown module key" unless KEYS.include?(key)
        unless key == parent_key || ancestor_keys(key).include?(parent_key)
          raise Invalid, "#{key} does not belong to #{parent_key}"
        end
      end

      CompanyModuleSwitch.transaction do
        if company.practice_copy? || !key_allowed_for_company?(company, parent_key) ||
            Array(required_keys).any? { |key| !key_allowed_for_company?(company, key) }
          raise Off, "This module is off" if raise_if_off
          next nil
        end

        parent = effective_open_activation(company, parent_key, lock: "FOR SHARE")
        unless parent
          raise Off, "This module is off" if raise_if_off
          next nil
        end

        child_keys = all_keys - [ parent_key ]
        activations = { parent_key => parent }
        if child_keys.any?
          CompanyModuleSwitch.where(company_id: company.id, key: child_keys)
            .open.order(:id).lock("FOR SHARE").each do |child|
              next unless key_allowed_for_company?(company, child.key) && !inert_activation?(company, child)

              activations[child.key] = child
            end
        end

        missing = Array(required_keys).any? { |key| activations[key].nil? }
        if missing
          raise Off, "This module is off" if raise_if_off
          next nil
        end

        yield activations
      end
    end

    def with_open_family!(company, parent_key:, required_keys:, optional_keys: [], &block)
      with_open_family(company, parent_key: parent_key, required_keys: required_keys,
        optional_keys: optional_keys, raise_if_off: true, &block)
    end

    # Canonical outermost lock chain across payroll commit, corrective paycheck,
    # rollback, filing evidence, document archival/deletion, portal threads,
    # and demo-seed transactions so leaf operations never invert locks against
    # ModuleSwitch.turn_off! or EmployeeAppSwitch::DemoStop:
    #   Organization (organization_lock, default FOR KEY SHARE, when lock_organization: true;
    #      routed through OrganizationLock so any nested weaker-to-stronger upgrade
    #      fails fast with OrganizationLock::NestedUpgradeError)
    #   -> Company (FOR UPDATE by default; callers that never upgrade Company
    #      to FOR UPDATE inside the block may pass company_lock: "FOR NO KEY UPDATE"
    #      so foreign-key / trigger FOR KEY SHARE checks do not block)
    #   -> open CompanyModuleSwitch rows for sorted allowed keys in (key, id) order (FOR SHARE)
    # Yields { company: locked_company, activations: activations_by_key }.
    ALLOWED_COMPANY_LOCKS = [ true, "FOR UPDATE", "FOR NO KEY UPDATE" ].freeze

    def with_open_locks(company, keys, lock_organization: true, organization_lock: "FOR KEY SHARE", expected_organization_id: nil, requires_new: false, company_lock: true)
      raise Invalid, "Company is required" unless company
      raise Invalid, "Unsupported company lock mode" unless ALLOWED_COMPANY_LOCKS.include?(company_lock)
      normalized_org_lock = begin
        OrganizationLock.normalize_mode(organization_lock)
      rescue ArgumentError
        raise Invalid, "Unsupported organization lock mode"
      end

      sorted_keys = Array(keys).map(&:to_s).uniq.sort
      sorted_keys.each do |key|
        raise Invalid, "Unknown module key" unless KEYS.include?(key)
      end

      expected_org_id = expected_organization_id || company.organization_id
      if lock_organization && expected_org_id.blank?
        raise ArgumentError, "Company organization_id is required when lock_organization is true"
      end

      CompanyModuleSwitch.transaction(requires_new: requires_new) do
        if lock_organization
          OrganizationLock.lock_all!([ expected_org_id ], mode: normalized_org_lock, return_records: false)
        end
        locked_company = Company.lock(company_lock).find(company.id)

        if expected_org_id.present? && locked_company.organization_id != expected_org_id
          raise OrganizationChanged,
            "Company ##{locked_company.id} organization changed from #{expected_org_id} to #{locked_company.organization_id} while acquiring locks"
        end

        activations = {}
        unless locked_company.practice_copy? || sorted_keys.empty?
          allowed_keys = sorted_keys.select { |key| key_allowed_for_company?(locked_company, key) }
          if allowed_keys.any?
            CompanyModuleSwitch.where(company_id: locked_company.id, key: allowed_keys)
              .open
              .order(:key, :id)
              .lock("FOR SHARE")
              .to_a
              .each do |activation|
                next if inert_activation?(locked_company, activation)

                activations[activation.key] = activation
              end
          end
        end

        yield({ company: locked_company, activations: activations })
      end
    end

    def allowed?(actor, company)
      StaffRolePolicy.allowed?(actor, :manage_organization) &&
        actor.payroll_access_allowed? && actor.can_access_company?(company.id)
    end

    # session_claims: the actor's verified Clerk session token payload. Only
    # SECOND_FACTOR_KEYS read it; every other key ignores it.
    def turn_on!(company, key, actor:, expected_id:, checks: {}, catch_up_from: nil, session_claims: nil)
      transition(company, key, actor, expected_id, currently_on: false) do |latest, locked_company|
        PlatformEntitlements.require_switch!(locked_company, key)
        if NEW_SHAPE_DEMO_ONLY_KEYS.include?(key) && locked_company.legacy_demo?
          raise Forbidden, NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR
        end

        recorded = assisted_signing_checks!(locked_company, checks) if key == W4AssistedSigning::SWITCH_KEY
        validate_turn_on_prerequisites!(locked_company, key)

        now = Time.current
        recorded ||= recorded_checks(locked_company, key, checks)
        catch_up = catch_up_date(catch_up_from, now)
        # After every other check, so the admin isn't asked to verify for a
        # change that would be refused anyway.
        require_second_factor!(key, session_claims)
        retire_inert_activation!(latest, locked_company, actor, now)
        activation = CompanyModuleSwitch.create!(company: locked_company, key: key, turned_on_at: now, turned_on_by: actor,
          checks: recorded, catch_up_from: catch_up)
        audit!(activation, actor, "turned_on", { checks: activation.checks, catch_up_from: activation.catch_up_from })
        activation
      end
    end

    # Narrowly scoped, audited operator activation path for demo companies only.
    # Refuses non-demo companies and practice copies both before and under the
    # company row lock; never called by HTTP controllers. Real companies always
    # go through #turn_on! with admin second-factor verification intact.
    def turn_on_for_demo!(company, key, actor:, expected_id:, checks: {}, catch_up_from: nil, reason: DEMO_SETUP_REASON)
      raise Forbidden, DEMO_ONLY_ACTIVATION_ERROR unless company&.demo? && !company.practice_copy?
      if NEW_SHAPE_DEMO_ONLY_KEYS.include?(key) && !new_shape_demo?(company)
        raise Forbidden, NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR
      end

      normalized_reason = reason.is_a?(String) ? reason.strip : nil
      unless normalized_reason.present? && normalized_reason.length <= 500
        raise Invalid, "Enter a reason of up to 500 characters"
      end

      transition(company, key, actor, expected_id, currently_on: false) do |_latest, locked_company|
        raise Forbidden, DEMO_ONLY_ACTIVATION_ERROR unless locked_company.demo? && !locked_company.practice_copy?
        # Demo setup never bypasses the plan: an enforced demo company needs
        # a matching entitlement row (DemoCompany::Entitlements) first.
        PlatformEntitlements.require_switch!(locked_company, key)
        if NEW_SHAPE_DEMO_ONLY_KEYS.include?(key) && !new_shape_demo?(locked_company)
          raise Forbidden, NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR
        end

        recorded = assisted_signing_checks!(locked_company, checks) if key == W4AssistedSigning::SWITCH_KEY
        validate_turn_on_prerequisites!(locked_company, key)

        now = Time.current
        recorded ||= recorded_checks(locked_company, key, demo_setup_checks(key, checks))
        catch_up = catch_up_date(catch_up_from, now)
        activation = CompanyModuleSwitch.create!(company: locked_company, key: key, turned_on_at: now, turned_on_by: actor,
          checks: recorded, catch_up_from: catch_up)
        audit!(activation, actor, "turned_on", {
          checks: activation.checks,
          catch_up_from: activation.catch_up_from,
          demo_setup: true,
          reason: normalized_reason,
          operator_user_id: actor.id,
          second_factor_waived_for_demo: SECOND_FACTOR_KEYS.include?(key)
        })
        activation
      end
    end

    # The isolated p4.07 rehearsal has no live Clerk session, so no second
    # factor can be verified there. This fail-closed path turns Phone clock on
    # for the organization's practice company only, only while
    # RehearsalDeployment.rehearsal_time_history_allowed? holds (checked again
    # under the company lock), and never for another company or key. It keeps
    # every other gate: the plan, the client's wording approval and the single
    # clock rule. The readiness results are recorded as a rehearsal override,
    # and the audit entry says the second factor was waived for the rehearsal.
    def turn_on_for_rehearsal!(company, actor:, expected_id:, reason: REHEARSAL_SETUP_REASON)
      raise Forbidden, PHONE_CLOCK_REHEARSAL_ONLY_ERROR unless rehearsal_practice_company?(company)

      normalized_reason = reason.is_a?(String) ? reason.strip : nil
      unless normalized_reason.present? && normalized_reason.length <= 500
        raise Invalid, "Enter a reason of up to 500 characters"
      end

      key = PHONE_CLOCK_KEY
      transition(company, key, actor, expected_id, currently_on: false) do |latest, locked_company|
        raise Forbidden, PHONE_CLOCK_REHEARSAL_ONLY_ERROR unless rehearsal_practice_company?(locked_company)

        PlatformEntitlements.require_switch!(locked_company, key)
        validate_turn_on_prerequisites!(locked_company, key)

        now = Time.current
        recorded = recorded_checks(locked_company, key, rehearsal_setup_checks) + [ rehearsal_waiver_check ]
        retire_inert_activation!(latest, locked_company, actor, now)
        activation = CompanyModuleSwitch.create!(company: locked_company, key: key, turned_on_at: now, turned_on_by: actor,
          checks: recorded)
        audit!(activation, actor, "turned_on", {
          checks: activation.checks,
          rehearsal_setup: true,
          reason: normalized_reason,
          operator_user_id: actor.id,
          second_factor_waived_for_rehearsal: true
        })
        activation
      end
    end

    # Runs the block holding the lock that serializes Phone clock turn-on with
    # connecting or reactivating an external time source, in the canonical
    # order (Organization FOR SHARE -> Company FOR KEY SHARE -> the module
    # switch family advisory lock). Yields the locked company.
    def with_phone_clock_family_lock(company)
      CompanyModuleSwitch.transaction do
        OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
        locked_company = Company.lock("FOR KEY SHARE").find(company.id)
        if locked_company.organization_id != company.organization_id
          raise OrganizationChanged,
            "Company ##{locked_company.id} organization changed from #{company.organization_id} to #{locked_company.organization_id} while acquiring locks"
        end

        acquire_family_advisory_locks!([ [ locked_company.id, PHONE_CLOCK_KEY ] ])
        yield locked_company
      end
    end

    def turn_off!(company, key, actor:, expected_id:, reason:)
      reason = reason.strip if reason.is_a?(String)
      raise Invalid, "Enter a reason of up to 500 characters" unless reason.is_a?(String) && reason.present? && reason.length <= 500

      transition(company, key, actor, expected_id, currently_on: true) do |activation, locked_company|
        validate_turn_off!(locked_company, key)
        children = CompanyModuleSwitch.where(company_id: company.id, key: descendant_keys(key))
          .open.order(:id).lock.to_a
        now = Time.current
        close!(activation, actor, now, reason)
        children.each { |child| close!(child, actor, now, "Parent #{key} turned off: #{reason}") }
        activation
      end
    end

    def family_root_key(key)
      ancestor_keys(key).last || key
    end

    # The one blocker message for both the switch screen and turning on, so
    # they can't disagree (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md R2-N4).
    def loan_schedules_activation_blocker(company)
      schedule = CompanyPaySchedule.for_date(company.id, PayrollBusinessClock.today)
      return if schedule&.confirmed? && !schedule.manual_dates?

      LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER
    end

    # The one single-clock blocker for the switch screen and turning on, nil
    # when it passes. A company with no active external time source (a
    # practice company, a demo) always passes, and so does one whose active
    # source is bound by a period ownership fence (#single_clock_conflict?).
    def phone_clock_single_clock_blocker(company)
      PHONE_CLOCK_SINGLE_CLOCK_BLOCKER if single_clock_conflict?(company)
    end

    # A real company needs to be active and running live payroll; Phone clock
    # being open is the parent check every child key already gets.
    def cutoff_controls_activation_blocker(company)
      return if company.demo?

      CUTOFF_CONTROLS_READINESS_BLOCKER unless company.active? && company.operating? && !company.practice_copy?
    end

    # The same readiness rule as cutoff notices; the parent chain (cutoff
    # notices, then Phone clock) is the check every child key already gets.
    def clock_rules_activation_blocker(company)
      return if company.demo?

      CLOCK_RULES_READINESS_BLOCKER unless company.active? && company.operating? && !company.practice_copy?
    end

    # The same readiness rule as cutoff notices, with the same parent chain as
    # clock rules.
    def final_pay_rehearsal_activation_blocker(company)
      return if company.demo?

      FINAL_PAY_REHEARSAL_READINESS_BLOCKER unless company.active? && company.operating? && !company.practice_copy?
    end

    def website_publishing_activation_blocker(company)
      return "Modules stay off in practice copies." if company.practice_copy?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
      nil
    rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
      Rails.logger.warn("[ModuleSwitch] Website isolation not ready: #{error.class}")
      WEBSITE_ISOLATION_BLOCKER
    end

    # Acquires module-switch family advisory locks in strictly deterministic
    # sorted (company_id, root_key) order matching #transition.
    def acquire_family_advisory_locks!(company_and_keys)
      pairs = Array(company_and_keys)
        .map { |company_id, key| [ Integer(company_id), family_root_key(key.to_s) ] }
        .uniq
        .sort
      return if pairs.empty?

      CompanyModuleSwitch.with_connection do |connection|
        pairs.each do |company_id, root|
          lock_name = connection.quote("module-switch:#{company_id}:#{root}")
          connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{lock_name}, 0))")
        end
      end
    end

    # Recording the shared W-9 wording opens signing for every company with
    # Digital W-9 on (CeremonyApproval::W9), so that list must hold still until
    # the wording commits. Switch changes share this lock with one another;
    # recording the wording takes it alone. Held to the end of the transaction.
    def lock_w9_signing_wording!(shared: false)
      function = shared ? "pg_advisory_xact_lock_shared" : "pg_advisory_xact_lock"
      CompanyModuleSwitch.with_connection do |connection|
        connection.execute("SELECT #{function}(hashtextextended('w9-signing-wording', 0))")
      end
    end

    def parse_catch_up_date(raw_date, now: Time.current)
      raise Invalid, "Enter a valid catch-up date" unless raw_date.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      date = Date.iso8601(raw_date.to_s)
      today = PayrollBusinessClock.date_for(now)
      raise Invalid, "Catch-up must be within the last 60 Guam days" unless date.between?(today - 60, today)

      date
    rescue Date::Error
      raise Invalid, "Enter a valid catch-up date"
    end

    private

    def rehearsal_practice_company?(company)
      company.present? && !company.demo? && !company.practice_copy? && company.active? && company.operating? &&
        company.organization&.active? &&
        RehearsalDeployment.rehearsal_time_history_allowed? && Timekeeping::PracticeChoices.practice_company?(company)
    end

    def rehearsal_setup_checks
      CHECKS.fetch(PHONE_CLOCK_KEY).transform_values { |label| "Rehearsal-only readiness override — #{label}" }
    end

    def rehearsal_waiver_check
      { "key" => REHEARSAL_WAIVER_CHECK_KEY, "label" => REHEARSAL_WAIVER_CHECK_LABEL,
        "result" => "Waived for the practice company while the isolated rehearsal conditions hold" }
    end

    # Closes an open Phone clock row that never carried go-live results, in
    # the step that replaces it.
    def retire_inert_activation!(latest, locked_company, actor, now)
      return unless latest&.open? && inert_activation?(locked_company, latest)

      close!(latest, actor, now, "Replaced by a Phone clock activation with go-live readiness results")
    end

    def new_shape_demo?(company)
      company.present? && company[:demo] == true && !company.practice_copy? && !company.legacy_demo?
    end

    def with_activation(company, key, required:)
      CompanyModuleSwitch.transaction do
        activation = effective_open_activation(company, key, lock: "FOR SHARE") if key_allowed_for_company?(company, key)
        raise Off, "This module is off" if required && !activation

        yield activation if activation
      end
    end

    def switches_for(company, key)
      raise Invalid, "Unknown module key" unless KEYS.include?(key)

      CompanyModuleSwitch.where(company_id: company.id, key: key)
    end

    def open_switches_for(company, key)
      scope = switches_for(company, key).open
      phone_clock_gated?(company, key) ? scope.phone_clock_go_live_ready : scope
    end

    def history_for(company, key)
      scope = switches_for(company, key)
      phone_clock_gated?(company, key) ? scope.phone_clock_go_live_ready : scope
    end

    # Demo companies are exempt: their rows come from demo setup, including
    # rows written before general availability.
    def phone_clock_gated?(company, key)
      key == PHONE_CLOCK_KEY && !company.demo?
    end

    # The open activation that counts, or nil. The SQL scope drops rows without go-live
    # results; the Ruby check drops rehearsal rows whose conditions no longer hold.
    def effective_open_activation(company, key, lock: nil)
      scope = open_switches_for(company, key)
      scope = scope.lock(lock) if lock
      activation = scope.first
      activation unless activation && inert_activation?(company, activation)
    end

    # Company ids (of the given companies) with a row in the scope that isn't inert.
    def effective_gated_company_ids(companies, scope)
      by_id = companies.index_by(&:id)
      scope.where(company_id: by_id.keys).select(:id, :company_id, :key, :checks).to_a
        .reject { |activation| inert_activation?(by_id.fetch(activation.company_id), activation) }
        .map(&:company_id).uniq
    end

    # Strictly JSON strings that aren't only whitespace: the same rule as the SQL scope
    # CompanyModuleSwitch.phone_clock_go_live_ready, so a row counts or not identically in both.
    def readiness_result_present?(value)
      value.is_a?(String) && !value.delete(READINESS_BLANK_CHARACTERS).empty?
    end

    def go_live_checks_recorded?(checks)
      return false unless checks.is_a?(Array)

      PHONE_CLOCK_GO_LIVE_CHECK_KEYS.all? do |check_key|
        checks.any? { |check| check.is_a?(Hash) && check["key"] == check_key && readiness_result_present?(check["result"]) }
      end
    end

    def rehearsal_waiver_recorded?(checks)
      checks.is_a?(Array) && checks.any? { |check| check.is_a?(Hash) && check["key"] == REHEARSAL_WAIVER_CHECK_KEY }
    end

    def ancestor_keys(key)
      ancestors = []
      current = PARENTS[key]
      while current
        ancestors << current
        current = PARENTS[current]
      end
      ancestors
    end

    def root_key(key)
      family_root_key(key)
    end

    def descendant_keys(key)
      KEYS.select { |candidate| ancestor_keys(candidate).include?(key) }
    end

    # One lock for the key's family keeps a parent close and a child open
    # mutually exclusive. Business writers only need the activation row lock.
    # Turning on re-reads PlatformEntitlements inside the block, after these
    # locks; a company entitlement write (Organization FOR SHARE -> Company
    # FOR UPDATE) waits for Company FOR KEY SHARE, and an organization one
    # (FOR NO KEY UPDATE) for Organization FOR SHARE.
    def transition(company, key, actor, expected_id, currently_on:)
      Current.prevent_view_as_side_effects!
      raise Forbidden, "Staff administrator access required" unless allowed?(actor, company)
      raise Invalid, "Modules stay off in practice copies" if company.practice_copy?

      history = switches_for(company, key)
      CompanyModuleSwitch.transaction do
        # Canonical lock order:
        #   Organization (FOR SHARE)
        #   -> Company (FOR KEY SHARE)
        #   -> module-switch family advisory lock
        #   -> W-9 signing wording lock (shared, Digital W-9 only)
        #   -> CompanyModuleSwitch (FOR UPDATE)
        OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
        locked_company = Company.lock("FOR KEY SHARE").find(company.id)
        if locked_company.organization_id != company.organization_id
          raise OrganizationChanged,
            "Company ##{locked_company.id} organization changed from #{company.organization_id} to #{locked_company.organization_id} while acquiring locks"
        end
        raise Invalid, "Modules stay off in practice copies" if locked_company.practice_copy?

        acquire_family_advisory_locks!([ [ locked_company.id, key ] ])
        lock_w9_signing_wording!(shared: true) if key == W9Digital::KEY

        latest = history.order(id: :desc).lock.first
        # A real company's Phone clock row without go-live results is inert,
        # so for turning on it counts as off; it is replaced in the same step.
        effectively_open = latest&.open? && !inert_activation?(locked_company, latest)
        unless latest&.id == expected_id && (effectively_open || false) == currently_on
          raise Conflict, "This module changed. Reload its status and try again."
        end

        yield latest, locked_company
      end
    end

    def validate_turn_on_prerequisites!(company, key)
      raise Invalid, demo_only_blocker(key) if demo_only_refused?(company, key)
      raise Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER unless kiosk_wording_ready?(company, key)
      if key == PHONE_CLOCK_KEY && (blocker = phone_clock_single_clock_blocker(company))
        raise Invalid, blocker
      end
      # AIRE history not yet kept apart from clock time, or earlier payroll
      # the hold rule would pause (Timekeeping::GoLiveGuard).
      if key == PHONE_CLOCK_KEY && (blocker = Timekeeping::GoLiveGuard.blocker(company))
        raise Invalid, blocker
      end
      if key == CUTOFF_CONTROLS_KEY && (blocker = cutoff_controls_activation_blocker(company))
        raise Invalid, blocker
      end
      if key == CLOCK_RULES_KEY && (blocker = clock_rules_activation_blocker(company))
        raise Invalid, blocker
      end
      if key == FINAL_PAY_REHEARSAL_KEY && (blocker = final_pay_rehearsal_activation_blocker(company))
        raise Invalid, blocker
      end

      parent = PARENTS[key]
      if parent && effective_open_activation(company, parent, lock: "FOR SHARE").nil?
        raise Invalid, "Turn on #{LABELS.fetch(parent)} first"
      end
      raise Invalid, "PTO handoff requires an effective payroll PTO setting" if key == "hr.pto_handoff"
      if key == LOAN_DEDUCTION_SCHEDULES_KEY && (blocker = loan_schedules_activation_blocker(company))
        raise Invalid, blocker
      end
      if key == WEBSITE_PUBLISHING_KEY && (blocker = website_publishing_activation_blocker(company))
        raise Invalid, blocker
      end
    end

    # Runs under #transition's locks, with the activation locked FOR UPDATE:
    # a loan write holding it FOR SHARE (LoanSchedules.with_open_switch!) has
    # either committed, and is seen here, or waits and then finds it closed.
    def validate_turn_off!(company, key)
      return unless key == LOAN_DEDUCTION_SCHEDULES_KEY

      loans = EmployeeLoan.where(company_id: company.id)
      scheduled = loans.where.not(deduction_schedule: LoanSchedules::EVERY_PAYDAY).count
      carried = loans.where(id: EmployeeLoanScheduleEntry.where(company_id: company.id).select(:employee_loan_id))
        .count { |loan| LoanSchedules::Ledger.owed(loan).positive? }
      return if scheduled.zero? && carried.zero?

      parts = []
      parts << "#{loans_text(scheduled)} #{scheduled == 1 ? 'is' : 'are'} still on the second payday of the month" if scheduled.positive?
      parts << "#{loans_text(carried)} #{carried == 1 ? 'has' : 'have'} a carried amount" if carried.positive?
      steps = []
      steps << "collect or waive the carried amounts" if carried.positive?
      steps << "switch #{scheduled == 1 ? 'that loan' : 'those loans'} to every payday" if scheduled.positive?
      raise Invalid, "#{parts.join(', and ')}. To turn this off, #{steps.join(' and ')} first."
    end

    def loans_text(count)
      "#{count} #{count == 1 ? 'loan' : 'loans'}"
    end

    # The kiosk and the phone clock share the phone clock switch. A real
    # company needs the client's recorded approval of the defaults and worker
    # wording first (p1.08 B5, defaults-policy-research-memo 5.2); demo
    # companies don't.
    def kiosk_wording_ready?(company, key)
      key != PHONE_CLOCK_KEY || company.demo? ||
        Timekeeping::PolicySettings.kiosk_wording_approved_for_switch_on?(company)
    end

    # Workers must never be able to clock in two systems. A company with an
    # active external time source (AIRE, Tax, custom) keeps that source as its
    # one clock, so Phone clock stays off for it, unless a dated period
    # ownership fence (p3.16, #889) is bound to that source. Once a fence row
    # exists, in any state, every work date has exactly one writer: legacy
    # dates stay with the external source, native dates open to Phone clock
    # only in native_active, and the external receiver refuses native dates.
    # The fence must bind every active source; a second, unbound source is
    # still a second clock. Fence rows are never deleted, and a source can't
    # be connected or reactivated while Phone clock is on, so the bound set
    # can't grow behind this check.
    def single_clock_conflict?(company)
      ActiveRecord::Base.uncached do
        source_ids = TimeTrackingSource.active.where(company_id: company.id).pluck(:id)
        next false if source_ids.empty?

        bound_id = TimekeepingPeriodOwnershipFence.where(company_id: company.id).pick(:time_tracking_source_id)
        source_ids != [ bound_id ]
      end
    end

    # Demo setup supplies the walkthrough answers itself, as
    # DemoCompany::EnableFeatures does for the same key.
    def demo_setup_checks(key, checks)
      return checks unless key == PHONE_CLOCK_KEY && checks.blank?

      CHECKS.fetch(key).transform_values { |label| "Demo-only readiness override — #{label}" }
    end

    # A Clerk impersonation token ("act") carries the impersonator's session,
    # not the actor's own second factor, so it never passes.
    def require_second_factor!(key, session_claims)
      return unless SECOND_FACTOR_KEYS.include?(key)
      return if session_claims.is_a?(Hash) && !session_claims.key?("act") &&
        MfaPolicy.recently_verified_second_factor?(session_claims)

      raise StepUpRequired, "Confirm it's you with your second sign-in step to turn on #{LABELS.fetch(key)}."
    end

    def assisted_signing_checks!(company, input)
      checks = W4GoLiveGates.for(company).checks_for(W4GoLiveGates::ASSISTED)
      failures = checks.select(&:blocking?)
      raise NotReady, failures if failures.any?
      raise Invalid, "Assisted signing checks are computed by the server" unless input == {}

      checks.map { |check| { "key" => check.key, "label" => check.name, "result" => check.detail } }
    end

    def recorded_checks(company, key, values)
      return RemittanceEstimateReadiness.new(company: company).record!(values) if key == RemittanceEstimateReadiness::KEY
      return credential_readiness_checks!(company, values) if key == "hr.credentials"

      requirements = CHECKS.fetch(key, {})
      raise Invalid, "Supply a result for each readiness check" unless values.is_a?(Hash) && values.keys.to_set == requirements.keys.to_set

      requirements.map do |check, label|
        value = values.fetch(check)
        unless value.is_a?(String) && value.strip.present? && value.length <= 500
          raise Invalid, "Enter a readiness result of up to 500 characters"
        end

        { "key" => check, "label" => label, "result" => value.strip }
      end
    end

    def credential_readiness_checks!(company, values)
      active_types = CompanyCredentialType.where(company_id: company.id, status: "active")
        .order(:name, :id)
        .pluck(:id, :name)
      raise Invalid, CREDENTIALS_BLOCKER if active_types.empty?
      raise Invalid, "Supply a result for each readiness check" unless values.is_a?(Hash) && values.empty?

      preview = active_types.first(3).map(&:second).join(", ")
      preview = "#{preview} (+#{active_types.size - 3} more)" if active_types.size > 3
      [
        {
          "key" => "credential_type",
          "label" => "At least one active credential type defined",
          "result" => "#{active_types.size} active #{active_types.size == 1 ? 'type' : 'types'}: #{preview}",
          "credential_type_ids" => active_types.map(&:first)
        }
      ]
    end

    def catch_up_date(raw_date, now)
      parse_catch_up_date(raw_date, now: now) unless raw_date.blank?
    end

    def close!(activation, actor, now, reason)
      activation.update!(turned_off_at: now, turned_off_by: actor, off_reason: reason)
      audit!(activation, actor, "turned_off", { reason: reason })
    end

    def audit!(activation, actor, event, details)
      AuditLog.record!(user: actor, company_id: activation.company_id, organization_id: activation.company.organization_id,
        action: "module_switch##{event}", record_type: "CompanyModuleSwitch", record_id: activation.id,
        event_category: "configuration", metadata: { key: activation.key }.merge(details))
    end
  end
end
