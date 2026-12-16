# frozen_string_literal: true

module TaxCutover
  # Read-only readiness report for one firm's Tax move
  # (docs/runbooks/TAX_LIVE_CUTOVER_P4_08.md and
  # docs/runbooks/TAX_BURN_IN_AND_RETIREMENT_P4_09.md), run by
  # operations:tax_cutover:preflight.
  #
  # :pre_cutover covers Steps 1-8 and the Step 11D publishing settings;
  # :post_cutover_retirement covers p4.09 burn-in and retirement. Every read
  # runs in one READ ONLY transaction that is rolled back, so a check that
  # tried to write would fail instead of writing, and nothing here calls
  # Clerk, the static host or any other network service.
  #
  # The report holds IDs, counts, booleans, revision strings and status
  # codes only: no names, email, taxpayer data, URLs, tokens or env values.
  class ReadinessChecker
    MODES = %i[pre_cutover post_cutover_retirement].freeze
    SYSTEM_REASON = "tax_cutover_preflight"
    POSITIVE_ID = /\A[1-9]\d{0,18}\z/

    TAX_SWITCH_KEYS = (OrganizationModuleSwitch::TAX_PRACTICE_KEYS + [ OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY ]).freeze
    # Opened at Step 11C/11D, so on before then means the order slipped.
    DARK_UNTIL_CUTOVER_KEYS = [
      OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY,
      OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY
    ].freeze
    # Readiness checks that fail by design during dark staging: clearance
    # waits for Step 5 and the native master needs the Step 9 workspace.
    EXPECTED_DARK_FAILURES = %w[tax_practice_counsel_clearance tax_practice_workspace_on].freeze
    # Needs a live Clerk lookup, so the preflight never asks; the operator
    # reads it on the organization's module switches screen instead.
    OFFLINE_CHECK = "org_admin_mfa_enrolled"
    LEGACY_ENV_KEYS = %w[
      TAX_STAFF_AUTH_SHARED_SECRET TAX_STAFF_ENTRANCE_URL TAX_STAFF_ALLOWED_ORIGINS
      CORNERSTONE_TAX_API_URL PAYROLL_WORK_HOURS_SECRET LEGACY_TAX_DATABASE_URL
    ].freeze

    class InvalidArguments < ArgumentError
      attr_reader :code

      def initialize(code)
        @code = code
        super(code)
      end
    end

    def self.from_env(env: ENV)
      mode = env["MODE"].to_s.strip.presence || "pre_cutover"
      raise InvalidArguments, "invalid_mode" unless MODES.map(&:to_s).include?(mode)

      new(organization_id: env["ORGANIZATION_ID"], practice_company_id: env["PRACTICE_COMPANY_ID"],
        mode: mode.to_sym, allow_demo: env["ALLOW_DEMO"].to_s.strip == "1", env: env)
    end

    def initialize(organization_id:, practice_company_id:, mode: :pre_cutover, allow_demo: false, env: ENV)
      @organization_id = parse_id!(organization_id, "invalid_organization_id")
      @practice_company_id = parse_id!(practice_company_id, "invalid_practice_company_id")
      @mode = mode.to_s.to_sym
      raise InvalidArguments, "invalid_mode" unless MODES.include?(@mode)

      @allow_demo = allow_demo
      @env = env
    end

    # Raises InvalidArguments when the organization or practice company
    # can't be checked; otherwise returns the report.
    def call
      @checks = []
      @blockers = []
      @invalid = nil
      TenantScope.as_system(reason: SYSTEM_REASON) do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
          load_scope!
          @mode == :pre_cutover ? pre_cutover_checks : post_cutover_retirement_checks
          raise ActiveRecord::Rollback
        end
      end
      raise @invalid if @invalid

      { ok: @blockers.empty?, mode: @mode.to_s, organization_id: @organization_id,
        practice_company_id: @practice_company_id, checks: @checks, blockers: @blockers }
    end

    private

    def parse_id!(raw, code)
      value = raw.to_s.strip
      raise InvalidArguments, code unless POSITIVE_ID.match?(value)

      Integer(value, 10)
    end

    # Recorded and re-raised after the rollback, so the transaction never
    # leaves on an exception.
    def load_scope!
      @organization = Organization.find_by(id: @organization_id)
      @company = Company.find_by(id: @practice_company_id)
      code = if @organization.nil? then "organization_not_found"
      elsif !@organization.active? then "organization_not_active"
      elsif @organization.demo? && !@allow_demo then "demo_organization_refused"
      elsif @company.nil? || @company.organization_id != @organization.id then "practice_company_not_in_organization"
      end
      @invalid = InvalidArguments.new(code) if code
      raise ActiveRecord::Rollback if code
    end

    def pre_cutover_checks
      record("organization_active", true, demo: @organization.demo?)
      section("tax_admin_grants") do
        grants = TaxStaffAccessGrant.active.for_organization(@organization.id)
        admins = grants.where(tax_role: "admin").count
        record("tax_admin_grants", admins.positive?, active_grants: grants.count, active_admin_grants: admins)
      end
      section("practice_company_matches_profitability") do
        setting_company_id = ClientProfitabilitySetting.where(organization_id: @organization.id).pick(:practice_company_id)
        record("practice_company_matches_profitability", setting_company_id == @company.id,
          profitability_practice_company_id: setting_company_id)
      end
      section("module_switches") { module_switch_checks }
      section("tax_portal_email_hold") do
        status = TaxPortal::EmailHold.status_for(@organization)
        record("tax_portal_email_hold", status[:held] && status[:reason] != "invalid_configuration",
          held: status[:held], reason: status[:reason])
      end
      section("native_master_off") do
        enabled = TaxPracticeNativeMaster.enabled?(@organization)
        record("native_master_off", !enabled, native_master_enabled: enabled)
      end
      section("tax_staff_shared_login") { shared_login_check(required_off: false) }
      section("phone_clock") { phone_clock_check }
      section("kiosk_wording_approval") { kiosk_wording_check }
      section("work_hour_staff_links") { staff_link_check }
      section("practice_choices") { practice_choice_check }
      section("staff_time_history") { staff_time_history_check }
      section("website_publisher") { website_publisher_check }
    end

    def post_cutover_retirement_checks
      record("organization_active", true, demo: @organization.demo?)
      section("native_master_on") do
        enabled = TaxPracticeNativeMaster.enabled?(@organization)
        record("native_master_on", enabled, native_master_enabled: enabled)
      end
      section("legacy_feed_organizations") do
        org_ids = ClientProfitabilitySetting.where.not(practice_company_id: nil).order(:organization_id).pluck(:organization_id)
        remaining = org_ids.reject { |id| TaxPracticeNativeMaster.enabled?(id) }
        record("legacy_feed_organizations", remaining.empty?, count: remaining.size, organization_ids: remaining)
      end
      section("tax_staff_shared_login") { shared_login_check(required_off: true) }
      section("legacy_env_retired") do
        present = LEGACY_ENV_KEYS.index_with { |key| @env[key].to_s.strip.present? }
        record("legacy_env_retired", present.values.none?, present: present)
      end
    end

    def module_switch_checks
      status = OrganizationModuleSwitchService.status_for(@organization, readiness_memo: { org_admin_mfa: :unknown })
      rows = status[:module_switches].index_by { |row| row[:key] }
      switches = TAX_SWITCH_KEYS.map do |key|
        row = rows[key]
        next { key: key, visible: false } unless row

        failing = row[:readiness_checks].select { |check| check[:status] == "failed" }.map { |check| check[:key] }
        { key: key, visible: true, on: row[:on], entitled: row[:entitled], permitted: row[:permitted],
          ready: (failing - [ OFFLINE_CHECK ]).empty? && row[:permitted], blocking_checks: failing - [ OFFLINE_CHECK ] }
      end
      entitlements = PlatformEntitlements.for_organization(@organization)
      tax_entitled = entitlements.permits?("org.tax_practice")
      website_entitled = entitlements.permits?("org.website")
      record("tax_practice_entitled", tax_entitled, entitled: entitlements.entitled?("org.tax_practice"), permitted: tax_entitled)
      record("website_entitled", website_entitled, entitled: entitlements.entitled?("org.website"), permitted: website_entitled)

      dark_on = switches.select { |row| DARK_UNTIL_CUTOVER_KEYS.include?(row[:key]) && row[:on] }.map { |row| row[:key] }
      record("dark_switches_off", dark_on.empty?, on_keys: dark_on)

      unexpected = switches.select { |row| row[:visible] && !row[:on] }
        .flat_map { |row| row[:blocking_checks].map { |check| "#{row[:key]}:#{check}" } }
        .reject { |entry| EXPECTED_DARK_FAILURES.include?(entry.split(":").last) }.uniq
      record("tax_switch_readiness", unexpected.empty?, switches: switches, unexpected_blocking_checks: unexpected,
        org_admin_mfa: "not_checked_offline")
    end

    def shared_login_check(required_off:)
      switch_on = OrganizationModuleSwitchService.on?(@organization, OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)
      flag = @organization.tax_staff_shared_login_enabled?
      details = { switch_on: switch_on, flag_enabled: flag }
      unless required_off
        record("tax_staff_shared_login", true, **details)
        return
      end

      grants = TaxStaffAccessGrant.active.for_organization(@organization.id).count
      record("tax_staff_shared_login_retired", !switch_on && !flag, **details)
      record("tax_staff_grants_kept", grants.positive?, active_grants: grants)
    end

    def phone_clock_check
      key = ModuleSwitch::PHONE_CLOCK_KEY
      on = ModuleSwitch.on?(@company, key)
      blocking = []
      blocking << "demo_only_key" if ModuleSwitch.demo_only_key?(key)
      blocking << "practice_copy" if @company.practice_copy?
      blocking << "kiosk_wording_not_approved" if !@company.demo? && !Timekeeping::PolicySettings.for(@company).kiosk_wording_approved?
      blocking << "single_clock_conflict" if ModuleSwitch.phone_clock_single_clock_blocker(@company)
      record("phone_clock", on || blocking.empty?, on: on, ready: blocking.empty?, blocking_checks: blocking)
    end

    def kiosk_wording_check
      approved_at, revision = TimekeepingPolicySetting.where(company_id: @company.id)
        .pick(:kiosk_wording_approved_at, :kiosk_wording_approved_revision)
      current = revision == Timekeeping::PolicySettings::KIOSK_WORDING_REVISION
      record("kiosk_wording_approval", approved_at.present? && current, approved: approved_at.present?,
        approved_revision: revision, current_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION,
        revision_current: current)
    end

    def staff_link_check
      links = WorkHourStaffLink.active.where(organization_id: @organization.id)
      counts = links.group(:disposition).count
      off_company = links.where(disposition: "employee").joins(:employee).where.not(employees: { company_id: @company.id }).count
      record("work_hour_staff_links", links.exists? && off_company.zero?, active: counts.values.sum,
        employee: counts.fetch("employee", 0), no_payroll: counts.fetch("no_payroll", 0),
        employee_outside_practice_company: off_company)
    end

    def practice_choice_check
      counts = TimekeepingPracticeChoice.active.where(company_id: @company.id).group(:source_instance, :kind).count
      by_source = counts.each_with_object(Hash.new { |hash, key| hash[key] = {} }) do |((source, kind), count), acc|
        acc[source][kind] = count
      end
      legacy = by_source.fetch(Timekeeping::PracticeChoices::SOURCE, {})
      record("practice_choices", legacy.values.sum.positive?, active_by_source: by_source.to_h)
    end

    def staff_time_history_check
      imports = TimekeepingHistoryImport.where(company_id: @company.id).group(:status).count
      open_items = TimekeepingHistoryReconciliationItem.unresolved.where(company_id: @company.id).count
      completed = imports.fetch("completed", 0)
      in_progress = imports.fetch("in_progress", 0)
      record("staff_time_history", completed.positive? && in_progress.zero? && open_items.zero?,
        completed_imports: completed, in_progress_imports: in_progress, stopped_imports: imports.fetch("stopped", 0),
        open_review_items: open_items)
    end

    def website_publisher_check
      provider = WebsitePublisher.provider(@env)
      prefix = WebsitePublisher::Netlify.site_name_prefix(@env)
      prefix_valid = WebsitePublisher::Netlify::PREFIX_PATTERN.match?(prefix)
      token_present = @env["NETLIFY_API_TOKEN"].to_s.strip.present?
      configured = WebsitePublisher.configuration_failure(env: @env).nil?
      record("website_publisher", configured && provider == "netlify",
        provider: WebsitePublisher::PROVIDERS.include?(provider) ? provider : (provider && "unsupported"),
        configured: configured, netlify_site_name_prefix_valid: prefix_valid, netlify_api_token_present: token_present)
      record("netlify_site_name_prefix", prefix_valid, valid: prefix_valid)
      record("netlify_api_token", token_present, present: token_present)
    end

    # A failing check names only its error class, never the message.
    def section(key)
      ActiveRecord::Base.transaction(requires_new: true) { yield }
    rescue StandardError => error
      record(key, false, error_class: error.class.name)
    end

    def record(key, passed, **details)
      @checks << { key: key, status: passed ? "pass" : "fail", **details }
      @blockers << key unless passed
    end
  end
end
