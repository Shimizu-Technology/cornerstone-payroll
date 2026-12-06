# frozen_string_literal: true

module EmployeeAppSwitch
  # Whether the database really enforces company separation, and the demo
  # gate built on it (docs/DEMO_COMPANY_PLAN_2026-11-25.md §4).
  #
  # Enforcement counts only when every protected table has its policy,
  # row-level security is enabled and forced on all of them, AND the global
  # kill switch (rls_admin.rls_kill_switch) is not bypassing. Anything it
  # can't read is "unknown", which never counts.
  #
  # A demo company's employee app is open only while enforcement is
  # verified, or while an in-effect early-access window names that exact
  # company (Guam date). Expiry therefore takes effect on the next request;
  # DemoExpiry only reconciles the stored switches. Once enforcement is
  # verified, open windows are retired so a later return to shadow mode
  # doesn't revive them.
  module Enforcement
    CACHE_SECONDS = 5
    ROLE_CACHE_SECONDS = 30
    # How long this process trusts the employee service's signed answer that
    # its guard runs in raise mode, and how long a missing answer is reused
    # before asking again.
    ATTESTATION_CACHE_SECONDS = 120
    ATTESTATION_MISS_CACHE_SECONDS = 15
    # The ask is bounded tighter than the readiness screen's, since an
    # invitation or a job may be waiting on it.
    ATTESTATION_OPEN_TIMEOUT = 1
    ATTESTATION_READ_TIMEOUT = 2
    # The whole ask ends by then, however slowly a body trickles in.
    ATTESTATION_DEADLINE_SECONDS = 3
    # How long another caller waits for a refresh already under way before
    # treating the demo's app as off.
    ATTESTATION_WAIT_SECONDS = 0.5
    ATTESTATION_WAIT_STEP = 0.05
    CACHE_ONLY_KEY = :employee_app_switch_attestation_cache_only
    # Processes that may take the employee service's answer: never the
    # employee service itself.
    ATTESTATION_ROLES = [ ProcessRole::ALL, ProcessRole::PAYROLL_WEB ].freeze
    RETIRED_ACTION = "employee_app_early_access#retired"
    UNAVAILABLE_CODE = "employee_app_unavailable"
    UNAVAILABLE_MESSAGE = "Employee access is temporarily unavailable. Please try again later."
    DENIED_ACTION = "employee_app#runtime_protection_denied"
    DENIED_EVENT = "employee_app.runtime_protection_drift_denied"

    STATE_CACHE = Concurrent::AtomicReference.new
    ROLE_CACHE = Concurrent::AtomicReference.new
    ATTESTATION_CACHE = Concurrent::AtomicReference.new
    # One refresh at a time per process; the others wait briefly for it.
    ATTESTATION_LOCK = Mutex.new

    module_function

    def reset_cache!
      STATE_CACHE.set(nil)
      ROLE_CACHE.set(nil)
      ATTESTATION_CACHE.set(nil)
    end

    # Read fresh on this process (the switch screen and readiness checks).
    def database_state
      rows, bypass = ActiveRecord::Base.connection_pool.with_connection do |connection|
        [ RlsDatabase.table_status(connection), kill_switch_bypass(connection) ]
      end
      total = RlsTables::PROTECTED_TABLES.size
      installed = rows.size == total && rows.all? { |row| row.fetch("policy") }
      enforced_count = rows.count { |row| row.fetch("enabled") && row.fetch("forced") }
      untouched = rows.none? { |row| row.fetch("enabled") || row.fetch("forced") }
      phase = if !installed then "not_installed"
      elsif bypass.nil? then "unknown"
      elsif bypass then "bypassed"
      elsif enforced_count == total then "enforced"
      elsif untouched then "shadow"
      else "partial"
      end
      { phase: phase, enforced: phase == "enforced", kill_switch_bypass: bypass,
        enforced_tables: enforced_count, protected_tables: total }
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch] database state unavailable: #{error.class}")
      { phase: "unknown", enforced: false, kill_switch_bypass: nil, enforced_tables: 0,
        protected_tables: RlsTables::PROTECTED_TABLES.size }
    end

    # true, false, or nil when the switch can't be read (not installed,
    # no row, no privilege).
    def kill_switch_bypass(connection)
      RlsDatabase.kill_switch(connection)
    end

    # The demo early-access waiver accepts only the intended shadow state:
    # policies installed, no table enforced yet, and the kill switch known
    # and not bypassing (a bypass also silences the employee guard).
    def shadow?(state)
      state[:phase] == "shadow" && state[:kill_switch_bypass] == false
    end

    # The database state, cached for CACHE_SECONDS per process;
    # CompanyFeatures reads it on every demo company lookup.
    #
    # Intentional: a verified result can be reused for up to CACHE_SECONDS
    # after enforcement is turned off (RLS disabled on a table, or the kill
    # switch set to bypass), so a demo's employee app can stay open on this
    # process that long. A fresh read here would not close it any sooner:
    # the RLS guard reads the kill switch through the same 5-second cache
    # (RlsDatabase.bypass_state). The demo kill switch (DemoStop) and turning
    # a demo's app off take effect on the next request, uncached.
    def cached_state
      cached = STATE_CACHE.get
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return cached.first if cached && now < cached.last

      state = database_state.slice(:phase, :enforced, :kill_switch_bypass).freeze
      STATE_CACHE.compare_and_set(cached, [ state, now + CACHE_SECONDS ].freeze)
      state
    end

    def verified?
      cached_state[:enforced] == true
    end

    # The early-access waiver applies only in the intended shadow state; a
    # partial, bypassed, not-installed or unreadable database never counts.
    def waiver_state?
      shadow?(cached_state)
    end

    # Read-time gate for a demo company's employee app: verified
    # enforcement, or the shadow state with an in-effect window naming the
    # company.
    def demo_open?(company, today: PayrollBusinessClock.today, retire_windows: true)
      if verified?
        retire_windows! if retire_windows
        return true
      end

      waiver_state? && EmployeeAppEarlyAccessWindow.current_for(company.organization_id)&.covers?(company, today: today) == true
    end

    # Live (non-demo) company fail-closed gate (WISP addendum G-20).
    # In production, live-client employee-app and view-only support paths are
    # refused if runtime RLS enforcement or global MFA drifts off:
    #   - RLS_CONTEXT_GUARD_MODE != "raise"
    #   - RLS_DATABASE_URL missing or runtime role no longer non-bypass payroll_app
    #   - protected tables/policies or kill switch not enforced in PostgreSQL
    #   - REQUIRE_MFA not enabled
    #
    # Uses cached per-process checks (STATE_CACHE 5s TTL, ROLE_CACHE 30s TTL)
    # and in-memory ENV checks, so warm requests add zero database queries.
    # Returns [] when allowed, or internal reason symbols for telemetry/audit
    # (never returned to callers).
    def live_runtime_reasons(company = nil, env: ENV, environment: Rails.env)
      return [] if company&.demo?
      return [] unless environment.production?

      reasons = []
      if RlsConfiguration.mode(env) == "raise"
        reasons << :rls_runtime_role_invalid if RlsConfiguration.runtime_url(env).blank? || !runtime_role_verified?
      else
        reasons << :rls_guard_not_raise
      end
      reasons << :rls_database_not_enforced unless verified?
      reasons << :mfa_not_enforced unless MfaPolicy.enabled?(env: env)
      reasons
    end

    def live_runtime_allowed?(company = nil, env: ENV, environment: Rails.env)
      live_runtime_reasons(company, env: env, environment: environment).empty?
    end

    def unavailability_payload
      { error: UNAVAILABLE_MESSAGE, code: UNAVAILABLE_CODE }
    end

    def record_live_denial!(company:, surface:, reasons:, user: nil, request: nil)
      reason_strings = Array(reasons).map(&:to_s)
      request_id = request&.request_id || Current.request_id
      PayrollTelemetry.log(
        :warn,
        DENIED_EVENT,
        company_id: company&.id,
        organization_id: company&.organization_id || user&.organization_id,
        user_id: user&.id,
        surface: surface.to_s,
        reasons: reason_strings,
        request_id: request_id
      )
      return unless company || user

      record = lambda do
        AuditLog.record!(
          user: user,
          actor: user ? AuditActor.for_user(user) : AuditActor.system_job(name),
          organization_id: company&.organization_id || user&.organization_id,
          company_id: company&.id,
          action: DENIED_ACTION,
          record_type: company ? "companies" : "users",
          record_id: company&.id || user&.id,
          subject_name: company&.name || user&.name,
          event_category: "security",
          metadata: { surface: surface.to_s, reasons: reason_strings },
          ip_address: request&.remote_ip || Current.ip_address,
          user_agent: request&.user_agent || Current.user_agent,
          request_id: request_id
        )
      end

      if TenantScope.current
        record.call
      else
        TenantScope.as_system(reason: "Record live employee app protection denial", &record)
      end
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] could not audit #{DENIED_ACTION}: #{error.class}")
    end

    # The full gate every reader uses (CompanyFeatures, so requests, jobs and
    # mail alike):
    # - Demo companies keep their early-access / verified enforcement behavior
    #   (demo_open? && demo_reader_allowed?).
    # - Live companies fail closed in production whenever runtime RLS
    #   enforcement or global MFA drifts off (live_runtime_allowed?).
    def app_open?(company, today: PayrollBusinessClock.today, retire_windows: true, env: ENV, environment: Rails.env)
      return false unless company

      if company.demo?
        demo_open?(company, today: today, retire_windows: retire_windows) && demo_reader_allowed?(company, env: env)
      else
        live_runtime_allowed?(company, env: env, environment: environment)
      end
    end

    def demo_app_open?(company, today: PayrollBusinessClock.today, retire_windows: true, env: ENV, environment: Rails.env)
      app_open?(company, today: today, retire_windows: retire_windows, env: env, environment: environment)
    end

    # Company and support reads can open the demo as soon as enforcement is
    # verified. The system sweep can retire any windows those reads leave open.
    def retire_windows!(now: Time.current)
      return 0 if TenantScope.current&.mode == "company" || Current.view_as_grant

      actor = AuditActor.system_job(name)
      count = TenantScope.as_system(reason: "Retire verified demo early access and record organization audits") do
        Current.with_isolated_actor(actor) do
          EmployeeAppEarlyAccessWindow.open.distinct.order(:organization_id).pluck(:organization_id).sum do |organization_id|
            retire_organization_window!(organization_id, now: now, actor: actor)
          end
        end
      end
      Rails.logger.info("[EmployeeAppSwitch::Enforcement] retired early access windows=#{count}") if count.positive?
      count
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] could not retire early access: #{error.class}")
      0
    end

    def retire_organization_window!(organization_id, now:, actor:)
      EmployeeAppEarlyAccessWindow.transaction(requires_new: true) do
        # Set, end, and emergency stop lock the organization before the window.
        next 0 unless Organization.where(id: organization_id).lock("FOR KEY SHARE SKIP LOCKED").pick(:id)

        window = EmployeeAppEarlyAccessWindow.open.lock("FOR UPDATE SKIP LOCKED").find_by(organization_id: organization_id)
        next 0 unless window

        window.update!(retired_at: now, updated_at: now)
        audit_retired!(window, actor: actor)
        1
      end
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] could not retire early access: #{error.class}")
      0
    end
    private_class_method :retire_organization_window!

    def audit_retired!(window, actor:)
      AuditLog.record!(
        actor: actor, user: nil, organization_id: window.organization_id, company_id: nil,
        action: RETIRED_ACTION, record_type: "EmployeeAppEarlyAccessWindow", record_id: window.id,
        subject_name: EmployeeAppEarlyAccessWindow::NAME, event_category: "security",
        metadata: { reason: "The database enforces row-level security", company_ids: window.company_ids }
      )
    end

    # Request-time check for the employee portal:
    # - Live companies must satisfy live_runtime_allowed? (RLS + MFA enforced).
    # - Demo companies under the early-access waiver require THIS process to
    #   run the RLS guard in raise mode as the restricted role with no bypass.
    def demo_request_allowed?(company, env: ENV, environment: Rails.env)
      return true unless company
      return live_runtime_allowed?(company, env: env, environment: environment) unless company.demo?
      return true if verified?

      waiver_state? && current_process_guarded?(env: env)
    end

    # Whether a link's sign-up or claim may even be checked on this process:
    # - Demo links: only a process running its own guard (the employee service)
    #   serves one, in the early-access and the verified state alike.
    # - Live links: refused fail-closed before Verify locks or counts anything
    #   if runtime RLS or global MFA protections drifted off.
    def demo_sign_up_admitted?(company, env: ENV, environment: Rails.env)
      unless company&.demo?
        reasons = live_runtime_reasons(company, env: env, environment: environment)
        return true if reasons.empty?

        PayrollTelemetry.log(
          :warn,
          DENIED_EVENT,
          company_id: company&.id,
          organization_id: company&.organization_id,
          surface: "employee_sign_up",
          reasons: reasons.map(&:to_s),
          request_id: Current.request_id
        )
        return false
      end

      current_process_guarded?(env: env) && demo_request_allowed?(company, env: env, environment: environment)
    end

    # Whether a demo's app reads as on under the waiver. The employee service
    # needs its own guard, exactly as demo_request_allowed?. Staff web and
    # the worker serve no employee data on this answer, so they follow the
    # employee service's signed answer that its guard runs in raise mode as
    # the restricted role (ServiceAttestation). That path is opt-in: only an
    # `all` or `payroll_web` process with EMPLOYEE_API_URL set takes it.
    # Employee requests on any process still pass demo_request_allowed?.
    def demo_reader_allowed?(company, env: ENV)
      return true unless company&.demo?
      return true if verified?
      return false unless waiver_state?
      return true if current_process_guarded?(env: env)
      return false unless remote_attestation_allowed?(env)

      employee_service_attested?(env: env)
    end

    def remote_attestation_allowed?(env = ENV)
      ATTESTATION_ROLES.include?(env["APP_PROCESS_ROLE"].presence || ProcessRole::ALL) && env["EMPLOYEE_API_URL"].present?
    end

    # Asks for the employee service's answer ahead of a locked section (an
    # invitation), so the re-check inside it reads the cache.
    def warm_attestation!(company)
      demo_app_open?(company) if company&.demo?
      nil
    end

    # Until the current transaction ends, this thread reads only the cached
    # answer and never asks the employee service: an invitation holding the
    # company's issuance lock must not wait on the network while DemoStop
    # waits on that lock. An expired answer then reads as off.
    def cached_attestation_only!
      ActiveSupport::IsolatedExecutionState[CACHE_ONLY_KEY] = ActiveRecord::Base.current_transaction
    end

    def cached_attestation_only?
      ActiveSupport::IsolatedExecutionState[CACHE_ONLY_KEY]&.open? == true
    end

    # The employee service's live signed answer (checked for this nonce,
    # process and age), cached per process. Anything else (no secret or URL,
    # unsigned, stale, unreachable, a guard not in raise mode) is false, and
    # an expired answer is never served. One thread refreshes; another waits
    # up to ATTESTATION_WAIT_SECONDS for it, then reads the app as off.
    def employee_service_attested?(env: ENV)
      cached = fresh_attestation
      return cached.first if cached
      return false if cached_attestation_only?

      give_up_at = monotonic_now + ATTESTATION_WAIT_SECONDS
      until ATTESTATION_LOCK.try_lock
        return false if monotonic_now >= give_up_at

        sleep(ATTESTATION_WAIT_STEP)
        cached = fresh_attestation
        return cached.first if cached
      end
      begin
        cached = fresh_attestation
        return cached.first if cached

        value = fetch_attestation(env)
        ttl = value ? ATTESTATION_CACHE_SECONDS : ATTESTATION_MISS_CACHE_SECONDS
        ATTESTATION_CACHE.set([ value, monotonic_now + ttl ].freeze)
        value
      ensure
        ATTESTATION_LOCK.unlock
      end
    end

    def fresh_attestation
      cached = ATTESTATION_CACHE.get
      cached if cached && monotonic_now < cached.last
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Only the network ask runs under the deadline; nothing here touches the
    # database.
    def fetch_attestation(env)
      ping = Timeout.timeout(ATTESTATION_DEADLINE_SECONDS) do
        Readiness.ping_employee_service(env, open_timeout: ATTESTATION_OPEN_TIMEOUT, read_timeout: ATTESTATION_READ_TIMEOUT)
      end
      ping[:observation]&.rls_guard_raise? == true
    rescue StandardError => error # Timeout::Error included
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] employee service attestation failed: #{error.class}")
      false
    end

    def current_process_guarded?(env: ENV)
      return false unless RlsConfiguration.mode(env) == "raise" && RlsConfiguration.runtime_url(env)

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        # An unreadable or missing kill switch row is unknown: closed.
        runtime_role_verified?(connection) && RlsDatabase.bypass_state(connection) == false
      end
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] current process check failed: #{error.class}")
      false
    end

    def runtime_role_verified?(connection = nil)
      cached = ROLE_CACHE.get
      now = monotonic_now
      return cached.first if cached && now < cached.last

      value = if connection
        verify_runtime_role(connection)
      else
        ActiveRecord::Base.connection_pool.with_connection { |conn| verify_runtime_role(conn) }
      end
      ROLE_CACHE.compare_and_set(cached, [ value, now + ROLE_CACHE_SECONDS ].freeze)
      value
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] runtime role check failed: #{error.class}")
      false
    end

    def verify_runtime_role(connection)
      RlsDatabase.verify_runtime!(connection) == true
    rescue StandardError
      false
    end
    private_class_method :verify_runtime_role
  end
end
