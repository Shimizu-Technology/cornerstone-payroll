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
    # A check that couldn't reach the database (pool exhausted, connection
    # reset, timeout) is reused this long, measured from when it gave up, so
    # a struggling pool isn't asked twice more on every employee request.
    UNAVAILABLE_CACHE_SECONDS = 2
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
    DENIAL_AUDIT_THROTTLE_SECONDS = 60
    DENIAL_AUDIT_CACHE_MAX_ENTRIES = 1_000

    # retire_windows! called inside an open application transaction.
    class EnclosingTransactionError < StandardError; end

    STATE_CACHE = Concurrent::AtomicReference.new
    ROLE_CACHE = Concurrent::AtomicReference.new
    ATTESTATION_CACHE = Concurrent::AtomicReference.new
    # One refresh at a time per process; the others wait briefly for it.
    ATTESTATION_LOCK = Mutex.new
    DENIAL_AUDIT_CACHE = {}
    DENIAL_AUDIT_LOCK = Mutex.new

    module_function

    def reset_cache!
      STATE_CACHE.set(nil)
      ROLE_CACHE.set(nil)
      ATTESTATION_CACHE.set(nil)
      DENIAL_AUDIT_LOCK.synchronize { DENIAL_AUDIT_CACHE.clear }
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
        protected_tables: RlsTables::PROTECTED_TABLES.size, unavailable: true }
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
      now = monotonic_now
      return cached.first if cached && now < cached.last

      raw = database_state
      state = raw.slice(:phase, :enforced, :kill_switch_bypass, :unavailable).freeze
      store_check!(STATE_CACHE, cached, [ state, cache_expiry(state[:unavailable], now, CACHE_SECONDS) ].freeze)
      state
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch] database state unavailable: #{error.class}")
      { phase: "unknown", enforced: false, kill_switch_bypass: nil, unavailable: true }.freeze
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
        # Readers can run inside a payroll transaction; the system sweep
        # retires those windows later instead.
        retire_windows! if retire_windows && !enclosing_transaction?
        return true
      end

      waiver_state? && EmployeeAppEarlyAccessWindow.current_for(company.organization_id)&.covers?(company, today: today) == true
    end

    # Live (non-demo) company fail-closed gate (WISP addendum G-20).
    # In production deployments (`RAILS_ENV=production` and `DEPLOYMENT_ENV=production`,
    # or fail-closed if `DEPLOYMENT_ENV` is missing/invalid in `RAILS_ENV=production`),
    # live-client employee-app and view-only support paths are refused if runtime RLS
    # enforcement or global MFA drifts off:
    #   - RLS_CONTEXT_GUARD_MODE != "raise"
    #   - RLS_DATABASE_URL missing or runtime role no longer non-bypass payroll_app
    #   - protected tables/policies or kill switch not enforced in PostgreSQL
    #   - REQUIRE_MFA not enabled
    #
    # Explicitly contained non-production deployments (`DEPLOYMENT_ENV=local` via
    # LocalDeployment, `DEPLOYMENT_ENV=staging` via StagingOutboundPolicy) bypass
    # this gate so local-prod and staging rehearsals work without prod MFA/RLS.
    #
    # Uses cached per-process checks (STATE_CACHE 5s TTL, ROLE_CACHE 30s TTL)
    # and in-memory ENV checks, so warm requests add zero database queries.
    # Transient DB/pool errors report :rls_check_unavailable and are reused for
    # only UNAVAILABLE_CACHE_SECONDS. A role check refused for lack of privilege
    # is a verified-bad role (:rls_runtime_role_invalid).
    # Returns [] when allowed, or internal reason symbols for telemetry/audit
    # (never returned to callers).
    def live_runtime_gate_active?(env: ENV, environment: Rails.env)
      return false unless environment.production?
      return false if LocalDeployment.local?(env)

      !StagingOutboundPolicy.staging?(env)
    rescue StagingOutboundPolicy::ConfigurationError
      true
    end

    def live_runtime_reasons(company = nil, env: ENV, environment: Rails.env)
      return [] if company&.demo?
      return [] unless live_runtime_gate_active?(env: env, environment: environment)

      reasons = []
      if RlsConfiguration.mode(env) == "raise"
        if RlsConfiguration.runtime_url(env).blank?
          reasons << :rls_runtime_role_invalid
        else
          case runtime_role_status
          when :invalid then reasons << :rls_runtime_role_invalid
          when :unavailable then reasons << :rls_check_unavailable
          end
        end
      else
        reasons << :rls_guard_not_raise
      end

      state = cached_state
      if state[:unavailable]
        reasons << :rls_check_unavailable
      elsif state[:enforced] != true
        reasons << :rls_database_not_enforced
      end

      reasons << :mfa_not_enforced unless MfaPolicy.enabled?(env: env)
      reasons.uniq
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

      audit_key = [ company&.id, surface.to_s, reason_strings.sort ].freeze
      return unless live_denial_audit_due?(audit_key)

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
      hold_live_denial_audit!(audit_key, DENIAL_AUDIT_THROTTLE_SECONDS)
    rescue StandardError => error
      # A failed write (say, an exhausted pool) is retried after a brief
      # backoff, so denials during an outage don't each wait on a checkout.
      hold_live_denial_audit!(audit_key, UNAVAILABLE_CACHE_SECONDS) if audit_key
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] could not audit #{DENIED_ACTION}: #{error.class}")
      AuditLogFailure.report(error, doing: "Writing an activity log entry", action: DENIED_ACTION)
    end

    # Audit rows are throttled per (company, surface, reasons), intentionally
    # not per user: the first denied user in a company each minute gets the
    # row, and telemetry logs every denial with its user. Two requests racing
    # past the check can both write a row; an extra row is harmless.
    # DENIAL_AUDIT_CACHE maps each key to when its next audit attempt is due.
    def live_denial_audit_due?(key)
      now = monotonic_now
      DENIAL_AUDIT_LOCK.synchronize do
        due_at = DENIAL_AUDIT_CACHE[key]
        due_at.nil? || now >= due_at
      end
    end
    private_class_method :live_denial_audit_due?

    # Never shortens a hold already set, so a racing failure doesn't cut a
    # written row's window down to the failure backoff.
    def hold_live_denial_audit!(key, seconds)
      now = monotonic_now
      DENIAL_AUDIT_LOCK.synchronize do
        if DENIAL_AUDIT_CACHE.size >= DENIAL_AUDIT_CACHE_MAX_ENTRIES
          DENIAL_AUDIT_CACHE.delete_if { |_k, due_at| now >= due_at }
          DENIAL_AUDIT_CACHE.clear if DENIAL_AUDIT_CACHE.size >= DENIAL_AUDIT_CACHE_MAX_ENTRIES
        end
        DENIAL_AUDIT_CACHE[key] = [ DENIAL_AUDIT_CACHE[key], now + seconds ].compact.max
      end
    end
    private_class_method :hold_live_denial_audit!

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

    # Batch version of app_open? for company lists (zero N+1 on early-access windows).
    def open_company_ids(companies, today: PayrollBusinessClock.today, retire_windows: false, env: ENV, environment: Rails.env)
      list = Array(companies).compact
      return Set.new if list.empty?

      demo_companies, live_companies = list.partition(&:demo?)
      open_ids = Set.new

      if live_companies.any? && live_runtime_allowed?(live_companies.first, env: env, environment: environment)
        open_ids.merge(live_companies.map(&:id))
      end

      if demo_companies.any?
        if verified?
          retire_windows! if retire_windows && !enclosing_transaction?
          open_ids.merge(demo_companies.map(&:id))
        elsif waiver_state?
          windows_by_org = EmployeeAppEarlyAccessWindow.open
            .where(organization_id: demo_companies.map(&:organization_id).uniq)
            .order(:id)
            .each_with_object({}) { |window, acc| acc[window.organization_id] ||= window }
          covered = demo_companies.select { |company| windows_by_org[company.organization_id]&.covers?(company, today: today) }
          if covered.any? && demo_reader_allowed?(covered.first, env: env)
            open_ids.merge(covered.map(&:id))
          end
        end
      end

      open_ids
    end

    # Historical name kept for existing callers and specs; delegates to app_open?
    # so it gates both demo companies and live companies (G-20).
    def demo_app_open?(company, today: PayrollBusinessClock.today, retire_windows: true, env: ENV, environment: Rails.env)
      app_open?(company, today: today, retire_windows: retire_windows, env: env, environment: environment)
    end

    # Company and support reads can open the demo as soon as enforcement is
    # verified. The system sweep can retire any windows those reads leave open.
    #
    # Each organization gets its own short transaction holding a SKIP LOCKED
    # Organization FOR KEY SHARE lock. Inside an enclosing transaction those
    # locks would last until it ends, out of ascending order and too weak for
    # a later FOR SHARE (OutOfOrderLockError, NestedUpgradeError), so callers
    # must run it outside one; it raises EnclosingTransactionError otherwise.
    def retire_windows!(now: Time.current)
      if enclosing_transaction?
        raise EnclosingTransactionError, "Retire early access windows outside any open transaction"
      end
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
    rescue EnclosingTransactionError
      raise
    rescue StandardError => error
      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] could not retire early access: #{error.class}")
      0
    end

    # A joinable transaction is one application code opened. The test
    # framework's per-example transaction is not joinable, so transactional
    # specs still count as outside one.
    def enclosing_transaction?
      EmployeeAppEarlyAccessWindow.connection.current_transaction.joinable?
    end

    def retire_organization_window!(organization_id, now:, actor:)
      EmployeeAppEarlyAccessWindow.transaction(requires_new: true) do
        # Set, end, and emergency stop lock the organization before the window.
        next 0 unless OrganizationLock.acquire(organization_id, mode: "FOR KEY SHARE", skip_locked: true)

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

    # Request-time check for the employee portal.
    # Historical name kept for existing callers and specs; now gates live companies too (G-20):
    # - Live companies must satisfy live_runtime_allowed? (RLS + MFA enforced).
    # - Demo companies under the early-access waiver require THIS process to
    #   run the RLS guard in raise mode as the restricted role with no bypass.
    def demo_request_allowed?(company, env: ENV, environment: Rails.env)
      return true unless company
      return live_runtime_allowed?(company, env: env, environment: environment) unless company.demo?
      return true if verified?

      waiver_state? && current_process_guarded?(env: env)
    end

    # Whether a link's sign-up or claim may even be checked on this process.
    # Historical name kept for existing callers and specs; now gates live companies too (G-20):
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

    # Verified answers keep their TTL from when the check started. An
    # unavailable answer counts from now, since the check may have waited out
    # a pool checkout timeout longer than UNAVAILABLE_CACHE_SECONDS.
    def cache_expiry(unavailable, started_at, ttl)
      unavailable ? monotonic_now + UNAVAILABLE_CACHE_SECONDS : started_at + ttl
    end

    # Keeps a sibling's answer if it landed first, except that a verified
    # answer replaces a sibling's brief unavailable one rather than being
    # dropped for UNAVAILABLE_CACHE_SECONDS.
    def store_check!(cache, expected, entry)
      return if cache.compare_and_set(expected, entry)
      return if unavailable_check?(entry.first)

      current = cache.get
      cache.compare_and_set(current, entry) if current && unavailable_check?(current.first)
    end
    private_class_method :store_check!

    def unavailable_check?(value)
      value == :unavailable || (value.is_a?(Hash) && value[:unavailable] == true)
    end
    private_class_method :unavailable_check?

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
      runtime_role_status(connection) == :valid
    end

    # Returns :valid, :invalid (verified-bad role, including a role check the
    # database refuses for lack of privilege; cached for ROLE_CACHE_SECONDS),
    # or :unavailable (transient DB/pool error, logged and cached for only
    # UNAVAILABLE_CACHE_SECONDS).
    def runtime_role_status(connection = nil)
      cached = ROLE_CACHE.get
      now = monotonic_now
      return cached.first if cached && now < cached.last

      status = begin
        if connection
          verify_runtime_role(connection)
        else
          ActiveRecord::Base.connection_pool.with_connection { |conn| verify_runtime_role(conn) }
        end
      rescue StandardError => error
        Rails.logger.warn("[EmployeeAppSwitch::Enforcement] runtime role check failed: #{error.class}")
        :unavailable
      end
      store_check!(ROLE_CACHE, cached, [ status, cache_expiry(status == :unavailable, now, ROLE_CACHE_SECONDS) ].freeze)
      status
    end

    def verify_runtime_role(connection)
      RlsDatabase.verify_runtime!(connection) == true ? :valid : :invalid
    rescue RlsDatabase::InvalidRuntimeRoleError
      :invalid
    rescue StandardError => error
      if privilege_error?(error)
        # For example payroll_app lost USAGE on rls_admin: the runtime role is
        # misconfigured, not the database unreachable.
        Rails.logger.warn("[EmployeeAppSwitch::Enforcement] runtime role check refused: #{error.class}")
        return :invalid
      end

      Rails.logger.warn("[EmployeeAppSwitch::Enforcement] runtime role check failed: #{error.class}")
      :unavailable
    end
    private_class_method :verify_runtime_role

    # ActiveRecord wraps PG::InsufficientPrivilege in StatementInvalid.
    def privilege_error?(error)
      while error
        return true if error.is_a?(PG::InsufficientPrivilege)

        error = error.cause
      end
      false
    end
    private_class_method :privilege_error?
  end
end
