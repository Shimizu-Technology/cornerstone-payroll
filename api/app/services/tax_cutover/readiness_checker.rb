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
    MAX_ID = (1 << 63) - 1

    TAX_SWITCH_KEYS = (OrganizationModuleSwitch::TAX_PRACTICE_KEYS + [ OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY ]).freeze
    # Every Tax Practice switch stays off through dark staging (p4.08 Steps
    # 1-8): the workspace opens at Step 9, the portal at Step 10, the native
    # master and public intake in Step 11.
    DARK_UNTIL_CUTOVER_KEYS = OrganizationModuleSwitch::TAX_PRACTICE_KEYS
    # The native master stays out of the switch list until it is on
    # (OrganizationModuleSwitchService.visible_keys), so only the others must
    # be listed; its on state is read directly either way.
    HIDDEN_WHILE_OFF_KEYS = [ OrganizationModuleSwitch::TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY ].freeze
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
    # Stored strings are reported only when they match a known shape.
    KNOWN_CHOICE_SOURCES = [ Timekeeping::PracticeChoices::SOURCE, Timekeeping::PracticeChoices::NATIVE_SOURCE ].freeze
    WORDING_REVISION_FORMAT = /\Arevision-\d+\z/
    UNRECOGNIZED = "[unrecognized]"

    class InvalidArguments < ArgumentError
      attr_reader :code

      def initialize(code)
        @code = code
        super(code)
      end
    end

    # An unset MODE means pre_cutover; a set but blank or unknown MODE is
    # refused. ALLOW_DEMO is 1, or 0/unset.
    def self.from_env(env: ENV)
      mode = env.key?("MODE") ? env["MODE"].to_s.strip : "pre_cutover"
      raise InvalidArguments, "invalid_mode" unless MODES.map(&:to_s).include?(mode)

      allow_demo = if !env.key?("ALLOW_DEMO")
        false
      else
        case env["ALLOW_DEMO"].to_s.strip
        when "1" then true
        when "0" then false
        else raise InvalidArguments, "invalid_allow_demo"
        end
      end
      new(organization_id: env["ORGANIZATION_ID"], practice_company_id: env["PRACTICE_COMPANY_ID"],
        mode: mode.to_sym, allow_demo: allow_demo, env: env)
    end

    def initialize(organization_id:, practice_company_id:, mode: :pre_cutover, allow_demo: false, env: ENV)
      @organization_id = parse_id!(organization_id, "invalid_organization_id")
      @practice_company_id = parse_id!(practice_company_id, "invalid_practice_company_id")
      raise InvalidArguments, "invalid_mode" unless (mode.is_a?(Symbol) || mode.is_a?(String)) && MODES.include?(mode.to_sym)
      raise InvalidArguments, "invalid_allow_demo" unless [ true, false ].include?(allow_demo)

      @mode = mode.to_sym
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

      id = Integer(value, 10)
      raise InvalidArguments, code if id > MAX_ID

      id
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
        active_admins = grants.where(tax_role: "admin").count
        eligible_admins = User.active
          .where(organization_id: @organization.id)
          .joins(ActiveRecord::Base.sanitize_sql_array(
            [ "CROSS JOIN LATERAL tax_staff_grant_lookup(users.id, ?) AS tax_grant", @organization.id ]
          ))
          .where("tax_grant.tax_role = ?", "admin")
          .count
        record("tax_admin_grants", eligible_admins.positive?, active_grants: grants.count,
          active_admin_grants: active_admins, eligible_admin_grants: eligible_admins)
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
      # TAX_STAFF_AUTH_SHARED_SECRET, TAX_STAFF_ENTRANCE_URL and
      # TAX_STAFF_ALLOWED_ORIGINS serve every organization on the deployment,
      # so they stay until no organization still uses shared login.
      section("shared_login_dependent_organizations") do
        flagged = Organization.where(tax_staff_shared_login_enabled: true).pluck(:id)
        switched = OrganizationModuleSwitch.open.for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).distinct.pluck(:organization_id)
        ids = (flagged | switched).sort
        record("shared_login_dependent_organizations", ids.empty?, count: ids.size, organization_ids: ids)
      end
      section("legacy_env_retired") do
        present = LEGACY_ENV_KEYS.index_with { |key| @env[key].to_s.strip.present? }
        record("legacy_env_retired", present.values.none?, present: present)
      end
    end

    def module_switch_checks
      entitlements = PlatformEntitlements.for_organization(@organization)
      %w[org.tax_practice org.website].each do |module_key|
        entitled = entitlements.entitled?(module_key)
        record("#{module_key.delete_prefix('org.')}_entitled", entitled, entitled: entitled, permitted: entitlements.permits?(module_key))
      end

      status = OrganizationModuleSwitchService.status_for(@organization, readiness_memo: { org_admin_mfa: :unknown })
      rows = status[:module_switches].index_by { |row| row[:key] }
      switches = TAX_SWITCH_KEYS.map do |key|
        on = OrganizationModuleSwitchService.on?(@organization, key)
        row = rows[key]
        next { key: key, visible: false, on: on } unless row

        failing = row[:readiness_checks].select { |check| check[:status] == "failed" }.map { |check| check[:key] } - [ OFFLINE_CHECK ]
        { key: key, visible: true, on: on, entitled: row[:entitled], permitted: row[:permitted],
          ready: failing.empty? && row[:entitled], blocking_checks: failing }
      end

      missing = switches.reject { |row| row[:visible] || HIDDEN_WHILE_OFF_KEYS.include?(row[:key]) || !DARK_UNTIL_CUTOVER_KEYS.include?(row[:key]) }
      record("staging_switches_listed", missing.empty?, missing_keys: missing.map { |row| row[:key] })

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

    # Each conflict blocks whether or not Phone clock is already on.
    def phone_clock_check
      key = ModuleSwitch::PHONE_CLOCK_KEY
      on = ModuleSwitch.on?(@company, key)
      blocking = []
      blocking << "demo_only_key" if ModuleSwitch.demo_only_key?(key)
      blocking << "practice_copy" if @company.practice_copy?
      blocking << "timekeeping_not_entitled" unless PlatformEntitlements.for_company(@company).entitled?("company.timekeeping")
      blocking << "company_not_live" unless @company.active? && @company.operating?
      blocking << "kiosk_wording_not_approved" if !@company.demo? && !Timekeeping::PolicySettings.for(@company).kiosk_wording_approved?
      blocking << "single_clock_conflict" if ModuleSwitch.phone_clock_single_clock_blocker(@company)
      blocking << Timekeeping::GoLiveGuard::AIRE_CODE if Timekeeping::GoLiveGuard.aire_history_blocker(@company)
      blocking << Timekeeping::GoLiveGuard::CODE if Timekeeping::GoLiveGuard.held_runs_blocker(@company)
      record("phone_clock", blocking.empty?, on: on, ready: blocking.empty?, blocking_checks: blocking)
    end

    def kiosk_wording_check
      approved_at, revision = TimekeepingPolicySetting.where(company_id: @company.id)
        .pick(:kiosk_wording_approved_at, :kiosk_wording_approved_revision)
      current = revision == Timekeeping::PolicySettings::KIOSK_WORDING_REVISION
      reported = (revision.nil? || WORDING_REVISION_FORMAT.match?(revision)) ? revision : UNRECOGNIZED
      record("kiosk_wording_approval", approved_at.present? && current, approved: approved_at.present?,
        approved_revision: reported, current_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION,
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
      # kind is limited to client, category and task by a check constraint;
      # source_instance isn't, so an unknown source counts under "other".
      by_source = counts.each_with_object(Hash.new { |hash, key| hash[key] = Hash.new(0) }) do |((source, kind), count), acc|
        acc[KNOWN_CHOICE_SOURCES.include?(source) ? source : "other"][kind] += count
      end
      legacy = by_source.fetch(Timekeeping::PracticeChoices::SOURCE, {})
      record("practice_choices", legacy.values.sum.positive?, active_by_source: by_source.transform_values(&:to_h))
    end

    def staff_time_history_check
      scope = TimekeepingHistoryImport.where(company_id: @company.id)
      imports = scope.group(:status).count
      latest_status = scope.recent_first.pick(:status)
      reported_latest = TimekeepingHistoryImport::STATUSES.include?(latest_status) ? latest_status : (latest_status && UNRECOGNIZED)
      open_items = TimekeepingHistoryReconciliationItem.unresolved.where(company_id: @company.id).count
      completed = imports.fetch("completed", 0)
      in_progress = imports.fetch("in_progress", 0)
      passed = completed.positive? && in_progress.zero? && latest_status == "completed" && open_items.zero?
      record("staff_time_history", passed,
        completed_imports: completed, in_progress_imports: in_progress, stopped_imports: imports.fetch("stopped", 0),
        latest_import_status: reported_latest, open_review_items: open_items)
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
