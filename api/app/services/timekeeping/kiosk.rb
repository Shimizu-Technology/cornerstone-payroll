# frozen_string_literal: true

require "base64"
require "digest"
require "json"

module Timekeeping
  class Kiosk
    include ManagementAudience

    def initialize(audience: :staff, now: nil)
      super(audience: audience)
      @now = now
    end

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    PAIRING_CODE_TTL = 15.minutes
    DEFAULT_DEVICE_TTL_DAYS = TimekeepingKioskSetting::DEFAULT_PAIRING_DURATION_DAYS
    # Annual device-token rotation ceiling: renew never keeps a pairing past 1 year
    # from original pairing; after that the tablet must be paired again with a new code.
    MAX_PAIRING_AGE = 365.days
    UNSET = Object.new.freeze
    # A PIN that is both a Payroll worker's and an AIRE worker's still waiting
    # to move. The tablet shows "You can't use this time clock right now. Ask
    # your manager." until staff give the AIRE worker a Payroll PIN.
    SHARED_PIN_CODE = "shared_pin_needs_manager"
    SHARED_PIN_MESSAGE = "This PIN can't be used right now. Please see your manager."
    SESSION_TTL = 2.minutes
    MAX_ACTION_KEY_LENGTH = Timekeeping::PhoneClock::MAX_ACTION_KEY_LENGTH
    ACTION_KEY_PATTERN = Timekeeping::PhoneClock::ACTION_KEY_PATTERN
    POSITIVE_ID_PATTERN = Timekeeping::PhoneClock::POSITIVE_ID_PATTERN
    # The worker's answers to the long-break and stale-shift checks (spec 4.19,
    # 4.20). They're recorded, never required.
    BREAK_CHECKS = %w[still_on_break forgot_break_end].freeze
    SHIFT_CHECKS = %w[still_working forgot_clock_out].freeze
    # Failures of the tablet itself; extend leaves them on their usual path.
    DEVICE_FAILURE_CODES = %w[kiosk_device_unauthorized kiosk_device_expired].freeze
    # Errors from a work choice the tablet chose from an old list (spec 8.4).
    STALE_CATEGORY_CODES = %w[assignment_changed work_category_archived work_category_not_assigned].freeze
    UNSAVED_PAGE_SIZE = 50
    # Durable tap-time punch undo window: the tablet offers Undo until 12 s after the tap; the
    # server accepts an immediate undo up to 15 seconds after the punch so slow
    # networks on the tap still succeed, while triggers cap reopen/undo at 30s.
    UNDO_WINDOW_SECONDS = 15
    PIN_ASSIGN_MODES = %w[generate custom worker_self_set].freeze
    # A worker only ever sees this: naming the reason could reveal a
    # coworker's PIN (spec 6.2). Staff who type a PIN see the reasons below.
    PIN_UNAVAILABLE_MESSAGE = "That PIN can't be used. Pick a different one."
    PIN_IN_USE_MESSAGE = "That PIN is already in use at this company. Pick a different one."
    PIN_MATCHES_WORKER_NUMBER_MESSAGE = "That PIN matches this worker's time clock number. Pick a different one."

    class Error < StandardError
      attr_reader :code, :status, :details, :retry_after
      # Set by the punch lock helpers once they hold the session, so a raised
      # refusal can still be recorded on its intent (spec 8.10, "Outcomes").
      attr_accessor :kiosk_context

      def initialize(code, message, status:, details: {}, retry_after: nil)
        @code = code
        @status = status
        @details = details
        @retry_after = retry_after
        super(message)
      end
    end

    class UnauthorizedError < Error
      def initialize(code = "kiosk_unauthorized", message = "Kiosk authorization failed.")
        super(code, message, status: :unauthorized)
      end
    end

    class ForbiddenError < Error
      def initialize(code = "kiosk_forbidden", message = "You are not authorized to use this site kiosk.")
        super(code, message, status: :forbidden)
      end
    end

    class NotFoundError < Error
      def initialize(code = "not_found", message = "Record not found.")
        super(code, message, status: :not_found)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    class RateLimitError < Error
      def initialize(code = "pin_attempts_limited", message = "Too many incorrect PIN attempts. Try again later.", retry_after: 900, details: {})
        super(code, message, status: :too_many_requests, details: { "retry_after_seconds" => retry_after }.merge(details), retry_after: retry_after)
      end
    end

    Result = Data.define(:status_code, :payload, :replayed)

    # One punch's delivery (spec 8.10): whether it came on the commit grant,
    # whether the worker was still at the screen, the intent its key names,
    # and when it arrived and is recorded.
    class Delivery
      attr_reader :attended, :queued_ms, :session, :intent, :kind, :action_key, :arrival, :recorded_at

      def initialize(grant:, attended:, queued_ms:)
        @grant = grant
        @attended = attended
        @queued_ms = queued_ms
      end

      def grant?
        @grant
      end

      def begun?
        !@kind.nil?
      end

      def bind!(session)
        @session = session
      end

      def begin!(kind:, action_key:, intent:)
        @kind = kind
        @action_key = action_key
        @intent = intent
      end

      def record!(arrival)
        @arrival = arrival
        @recorded_at = KioskDelivery.recorded_at(arrival: arrival, session_started_at: session.started_at,
          intent: intent, queued_ms: queued_ms)
      end

      # threshold_seconds is the company's setting, read by the action in its
      # own transaction.
      def late?(threshold_seconds)
        !arrival.nil? && KioskDelivery.late?(arrival: arrival, recorded_at: recorded_at, threshold_seconds: threshold_seconds)
      end
    end

    class << self
      # Companies that have properly turned the switch on at least once keep
      # listing and revocation after a pause (so staff can still revoke tablets).
      def manageable_while_paused?(company)
        ModuleSwitch.ever_activated?(company, SWITCH_KEY)
      end

      # Narrow system lookup returning only [id, company_id] so all real work
      # runs inside TenantScope.with_company(company_id) under enforced RLS.
      def resolve_company_for_pairing_code(raw_code)
        digest = KioskPinVerifier.digest_pairing_code(raw_code)
        return nil unless digest

        TenantScope.as_system(reason: "Resolve kiosk company for pairing code") do
          TimekeepingKioskDevice.where(pairing_code_digest: digest).pick(:id, :company_id)
        end
      end

      def resolve_company_for_device_token(raw_token)
        digest = KioskPinVerifier.digest_token(raw_token)
        return nil unless digest

        TenantScope.as_system(reason: "Resolve kiosk company for device token") do
          TimekeepingKioskDevice.where(device_token_digest: digest).pick(:id, :company_id)
        end
      end
    end

    # --- Admin / Operator Operations ---

    # Staff can still list and revoke kiosks while the switch is paused; only
    # new devices and credentials need it open.
    def workspace_payload(company:)
      raise ModuleSwitch::Off, "This module is off" unless self.class.manageable_while_paused?(company)

      # Devices paired or issued under any other activation never work again.
      open_activation_id = ModuleSwitch.open_activation_id(company, SWITCH_KEY)
      module_open = open_activation_id.present?

      sites = TimekeepingSite.where(company_id: company.id).ordered.to_a
      devices = TimekeepingKioskDevice.where(company_id: company.id)
        .includes(:site, :created_by_user, :revoked_by_user)
        .ordered
        .to_a
      active_session_device_ids = TimekeepingKioskSession.where(company_id: company.id)
        .active
        .where("expires_at > ?", Time.current)
        .distinct
        .pluck(:kiosk_device_id)
        .to_set

      employees = Employee.where(company_id: company.id)
        .order(Arel.sql("lower(last_name) ASC, lower(first_name) ASC, id ASC"))
        .to_a
      credentials_by_emp = TimekeepingKioskWorkerCredential.where(company_id: company.id)
        .index_by(&:employee_id)
      assignments_by_emp = TimekeepingWorkerAssignment.active
        .where(company_id: company.id)
        .includes(:review_group, assignment_sites: :site)
        .index_by(&:employee_id)
      app_links_by_emp = employee_app_links_by_employee(company)
      portal_on = EmployeeAccountLink.portal_enabled_for?(company, retire_windows: false)

      # Typed-number locks for the worker list; one instance shares the key
      # versions across every credential.
      settings = KioskSettings.for(company)
      code_lockout = code_lockout_for(company, settings: settings)
      legacy_waiting = KioskLegacyPins.waiting_employee_ids(company.id)

      {
        company_id: company.id,
        module_open: module_open,
        kiosk_url: EmployeeLinks::AppUrl.origin_for(company)&.then { |origin| "#{origin}/kiosk" },
        settings: serialize_settings(settings),
        pin_only_limit: KioskSettings::PIN_ONLY_LIMIT,
        pin_only_warning_at: KioskSettings::PIN_ONLY_WARNING_AT,
        active_credential_count: credentials_by_emp.values.count(&:active?),
        # What Give PINs would do now, so the Workers list counts what the button covers.
        bulk_pins: bulk_pin_summary(bulk_pin_plan(company, settings, Time.current)),
        # AIRE PINs not yet moved (KioskLegacyPins): counts only.
        legacy_pins: KioskLegacyPins.summary(company.id),
        # PINs shorter than the company minimum or carried over from AIRE,
        # which staff should replace (KioskPinLength).
        pin_rotation_count: KioskPinLength.state(company.id, minimum: settings.pin_length).rotate_count,
        # The Didn't save badge (spec 8.8).
        unsaved_open_count: KioskDelivery.unsaved_scope(company_id: company.id, state: "open", now: Time.current).count,
        sites: sites.map do |site|
          {
            id: site.id.to_s,
            name: site.name,
            code: site.code,
            timezone: site.timezone,
            status: site.status
          }
        end,
        devices: devices.map do |device|
          serialize_admin_device(
            device,
            active_session: active_session_device_ids.include?(device.id),
            current_activation_id: open_activation_id,
            # A revoked device can never sign in again, so it shows no lock.
            lockout: device.revoked? ? nil : KioskLockout.new(company: company, device: device,
              identification_mode: settings.identification_mode)
          )
        end,
        company_lock: company_lock_payload(company),
        workers: employees.map do |emp|
          cred = credentials_by_emp[emp.id]
          assignment = assignments_by_emp[emp.id]
          assigned_sites = assignment ? assignment.assignment_sites.select { |as| as.site&.active? }.map(&:site) : []
          {
            employee_id: emp.id.to_s,
            full_name: emp.full_name,
            status: emp.status,
            credential: cred ? serialize_admin_credential(cred, lockout: code_lockout) : nil,
            legacy_pin_waiting: legacy_waiting.include?(emp.id),
            **worker_roster_summary(emp, assignment, app_links_by_emp[emp.id], portal_on: portal_on),
            assigned_sites: assigned_sites.sort_by { |s| [ s.name.downcase, s.id ] }.map do |s|
              { id: s.id.to_s, name: s.name }
            end
          }
        end
      }
    end

    def create_device!(company:, site_id:, name:, authorize:)
      parsed_site_id = parse_positive_id!(site_id, code: "invalid_site", message: "Choose a valid active site.")
      clean_name = name.to_s.strip
      unless clean_name.present? && clean_name.length <= 120
        raise ValidationError.new("invalid_device_name", "Enter a kiosk name between 1 and 120 characters.")
      end

      with_admin_locked_company(company, authorize: authorize) do |locked_company, activation, actor|
        site = TimekeepingSite.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: parsed_site_id)
        unless site&.active?
          raise ValidationError.new("site_unavailable", "Choose an active site in this company.")
        end

        now = Time.current
        raw_code = KioskPinVerifier.generate_pairing_code
        code_digest = KioskPinVerifier.digest_pairing_code(raw_code)

        device = TimekeepingKioskDevice.create!(
          company: locked_company,
          site: site,
          module_switch: activation,
          name: clean_name,
          status: "pending_pairing",
          pairing_code_digest: code_digest,
          pairing_expires_at: now + PAIRING_CODE_TTL,
          created_by_user: actor
        )

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#device_created",
          record_type: "TimekeepingKioskDevice",
          record_id: device.id,
          event_category: "configuration",
          metadata: {
            kiosk_device_id: device.id,
            site_id: site.id,
            site_name: site.name,
            name: device.name,
            pairing_expires_at: device.pairing_expires_at.iso8601
          }
        )

        {
          device: serialize_admin_device(device, active_session: false, current_activation_id: activation.id),
          pairing_code: raw_code,
          pairing_expires_at: device.pairing_expires_at.iso8601
        }
      end
    end

    def revoke_device!(company:, device_id:, reason: nil, pending_only: false, authorize:)
      parsed_device_id = parse_positive_id!(device_id, code: "invalid_device", message: "Invalid kiosk device ID.")
      clean_reason = reason.is_a?(String) ? reason.strip.presence : nil
      if clean_reason && clean_reason.length > 240
        raise ValidationError.new("invalid_reason", "Revocation reason must be 240 characters or fewer.")
      end

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, activation, actor|
        device = TimekeepingKioskDevice.where(company_id: locked_company.id)
          .lock("FOR UPDATE")
          .find_by(id: parsed_device_id)
        raise NotFoundError.new("device_not_found", "Kiosk device not found.") unless device
        if device.revoked?
          raise ConflictError.new("already_revoked", "This kiosk device has already been revoked.")
        end
        if pending_only && !device.pending_pairing?
          raise ConflictError.new("already_paired", "This time clock is already paired. Refresh the list before revoking it.")
        end

        now = Time.current
        closed_count = close_active_sessions_for_device!(
          company_id: locked_company.id,
          device_id: device.id,
          status: "revoked",
          reason: "device_revoked",
          now: now
        )
        revoke_commit_grants!(
          TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id),
          reason: "device_revoked",
          now: now
        )

        device.update!(
          status: "revoked",
          pairing_code_digest: nil,
          device_token_digest: nil,
          revoked_at: now,
          revoked_by_user: actor,
          revocation_reason: clean_reason
        )

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#device_revoked",
          record_type: "TimekeepingKioskDevice",
          record_id: device.id,
          event_category: "configuration",
          metadata: {
            kiosk_device_id: device.id,
            site_id: device.site_id,
            name: device.name,
            closed_sessions_count: closed_count,
            reason: clean_reason
          }
        )

        serialize_admin_device(device, active_session: false, current_activation_id: activation&.id)
      end
    end

    # Moves an active (paired or pending) kiosk to another active site in the
    # same company. Because timekeeping_kiosk_devices.site_id and session FKs
    # are immutable for historical audit integrity, this atomically closes
    # active sessions, revokes live commit grants, closes open action intents,
    # revokes the old site-bound device row, and transfers the device's paired
    # token (or pending pairing code) to a replacement row at the target site so
    # the physical tablet picks up the new site on its next status poll without
    # re-pairing while past shifts and punches remain bound to the original site.
    def change_device_site!(company:, device_id:, site_id:, authorize:)
      parsed_device_id = parse_positive_id!(device_id, code: "invalid_device", message: "Invalid kiosk device ID.")
      parsed_site_id = parse_positive_id!(site_id, code: "invalid_site", message: "Choose a valid active site.")

      with_admin_locked_company(company, authorize: authorize) do |locked_company, activation, actor|
        device = TimekeepingKioskDevice.where(company_id: locked_company.id)
          .lock("FOR UPDATE")
          .find_by(id: parsed_device_id)
        raise NotFoundError.new("device_not_found", "Kiosk device not found.") unless device

        now = Time.current
        if device.revoked?
          raise ValidationError.new("device_revoked", "Revoked kiosks can't be moved to another site.")
        end
        if device.module_switch_id != activation.id
          raise ValidationError.new("re_pair_required", "This pairing was made before phone clock was paused and can't be moved. Remove it and pair again.")
        end
        if device.expired?(now)
          raise ValidationError.new("device_expired", "Expired kiosks can't be moved to another site. Pair a new kiosk instead.")
        end
        if device.pairing_expired?(now)
          raise ValidationError.new("pairing_code_expired", "This pending pairing code has expired. Create a new pairing code at the target site instead.")
        end

        target_site = TimekeepingSite.where(company_id: locked_company.id)
          .lock("FOR SHARE")
          .find_by(id: parsed_site_id)
        raise NotFoundError.new("site_not_found", "Site not found.") unless target_site
        unless target_site.active?
          raise ValidationError.new("site_archived", "Archived sites can't receive time clocks. Restore the site or choose an active site.")
        end

        lockout = KioskLockout.new(
          company: locked_company,
          device: device,
          identification_mode: identification_mode_for(locked_company),
          now: now
        )
        lockout.acquire!
        if lockout.public_state["state"] == "paused" || device.pin_locked?(now) || device.pause_requires_manager?
          raise ValidationError.new(
            "device_paused",
            "Unlock this paused time clock before moving it to another site."
          )
        end

        if device.site_id == target_site.id
          active_session = TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id)
            .active
            .where("expires_at > ?", now)
            .exists?
          next serialize_admin_device(
            device,
            active_session: active_session,
            current_activation_id: activation.id,
            lockout: lockout
          )
        end

        from_site_id = device.site_id
        from_site_name = TimekeepingSite.where(company_id: locked_company.id, id: from_site_id).pick(:name)

        closed_sessions_count = close_active_sessions_for_device!(
          company_id: locked_company.id,
          device_id: device.id,
          status: "revoked",
          reason: "device_site_changed",
          now: now
        )
        revoke_commit_grants!(
          TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id),
          reason: "device_revoked",
          now: now
        )
        closed_intents_count = close_open_intents_for_device!(
          company_id: locked_company.id,
          device_id: device.id,
          reason: "device_site_changed",
          now: now
        )

        transfer_attrs = {
          failed_pin_attempts: device.failed_pin_attempts,
          failed_pin_window_started_at: device.failed_pin_window_started_at,
          consecutive_pin_failures: device.consecutive_pin_failures,
          pin_retry_not_before: device.pin_retry_not_before
        }.merge(
          if device.paired?
            {
              status: "paired",
              device_token_digest: device.device_token_digest,
              paired_at: device.paired_at,
              expires_at: device.expires_at,
              last_seen_at: device.last_seen_at,
              renewal_7d_reminded_at: device.renewal_7d_reminded_at,
              renewal_1d_reminded_at: device.renewal_1d_reminded_at
            }
          else
            {
              status: "pending_pairing",
              pairing_code_digest: device.pairing_code_digest,
              pairing_expires_at: device.pairing_expires_at
            }
          end
        )

        device.update!(
          status: "revoked",
          pairing_code_digest: nil,
          device_token_digest: nil,
          revoked_at: now,
          revoked_by_user: actor,
          revocation_reason: "Moved to #{target_site.name}"[0, 240]
        )

        moved_device = TimekeepingKioskDevice.create!(
          transfer_attrs.merge(
            company: locked_company,
            site: target_site,
            module_switch_id: device.module_switch_id,
            name: device.name,
            created_by_user: actor
          )
        )

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#device_site_changed",
          record_type: "TimekeepingKioskDevice",
          record_id: moved_device.id,
          event_category: "configuration",
          metadata: {
            kiosk_device_id: moved_device.id,
            previous_kiosk_device_id: device.id,
            name: moved_device.name,
            from_site_id: from_site_id,
            from_site_name: from_site_name,
            to_site_id: target_site.id,
            to_site_name: target_site.name,
            closed_sessions_count: closed_sessions_count,
            closed_intents_count: closed_intents_count
          }
        )

        serialize_admin_device(
          moved_device,
          active_session: false,
          current_activation_id: activation.id,
          lockout: KioskLockout.new(company: locked_company, device: moved_device,
            identification_mode: identification_mode_for(locked_company))
        )
      end
    end

    def configure_worker_credential!(company:, employee_id:, worker_code:, pin:, authorize:)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      clean_code = worker_code.to_s.strip.upcase
      unless clean_code.match?(TimekeepingKioskWorkerCredential::WORKER_CODE_PATTERN)
        raise ValidationError.new(
          "invalid_worker_code",
          "Worker code must be 2 to 24 uppercase letters, numbers, or hyphens."
        )
      end
      unless KioskPinVerifier.valid_pin_format?(pin)
        raise ValidationError.new("invalid_pin", "PIN must be 4 to 8 digits.")
      end

      verifier = KioskPinVerifier.hash_pin(pin)

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, actor|
        # The settings row serializes this with a switch to PIN only, which
        # counts credentials without a lookup digest.
        KioskLockout.acquire!(locked_company.id)
        if KioskSettings.lock!(locked_company).pin_only?
          raise ValidationError.new("pin_assigned_by_system",
            "In PIN-only mode the system assigns every PIN. Use Reset PIN to give this worker a new one.")
        end

        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: parsed_employee_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee
        unless employee_eligible_for_kiosk?(employee, Time.current)
          raise ValidationError.new("employee_ineligible", "Only active non-terminated workers can be configured for kiosk clock-in.")
        end

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: true)
        now = Time.current

        credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id)
          .lock("FOR UPDATE")
          .first

        # A manager-chosen PIN has no lookup digest: it can repeat another
        # worker's PIN, which number + PIN allows. A switch to PIN only
        # counts it as missing a digest.
        if credential
          credential.update!(
            worker_code: clean_code,
            pin_verifier: verifier,
            pin_lookup_digest: nil,
            pin_lookup_key_version: nil,
            pin_self_set_pending: false,
            status: "active",
            failed_attempts: 0,
            failed_window_started_at: nil,
            locked_until: nil,
            configured_by_user: actor,
            configured_at: now,
            disabled_at: nil,
            disabled_by_user: nil
          )
        else
          credential = TimekeepingKioskWorkerCredential.create!(
            company: locked_company,
            clock_subject: subject,
            employee: employee,
            worker_code: clean_code,
            pin_verifier: verifier,
            pin_self_set_pending: false,
            status: "active",
            configured_by_user: actor,
            configured_at: now
          )
        end

        close_active_sessions_for_subject!(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          status: "revoked",
          reason: "credential_updated",
          now: now
        )
        revoke_commit_grants_for_subject!(company_id: locked_company.id, clock_subject_id: subject.id,
          reason: "credential_updated", now: now)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_credential_configured",
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "configuration",
          metadata: {
            employee_id: employee.id,
            clock_subject_id: subject.id,
            worker_code: credential.worker_code
          }
        )

        serialize_admin_credential(credential, lockout: code_lockout_for(locked_company))
      end
    rescue ActiveRecord::RecordNotUnique => error
      if error.message.to_s.include?("idx_tk_kiosk_creds_company_code")
        raise ConflictError.new("worker_code_taken", "That worker code is already assigned to another worker in this company.")
      end

      raise
    end

    def disable_worker_credential!(company:, employee_id:, authorize:)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: parsed_employee_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

        # Worker lock order: Employee -> ClockSubject -> credential -> sessions,
        # the same order kiosk sign-in and punches use.
        subject = lock_clock_subject!(locked_company, employee, create_if_missing: false)
        credential = if subject
          TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id, clock_subject_id: subject.id)
            .lock("FOR UPDATE")
            .first
        end
        raise NotFoundError.new("credential_not_found", "Kiosk credential not found for this worker.") unless credential

        now = Time.current
        credential.update!(
          status: "disabled",
          disabled_at: now,
          disabled_by_user: actor
        )

        close_active_sessions_for_subject!(
          company_id: locked_company.id,
          clock_subject_id: credential.clock_subject_id,
          status: "revoked",
          reason: "credential_disabled",
          now: now
        )
        revoke_commit_grants_for_subject!(company_id: locked_company.id, clock_subject_id: credential.clock_subject_id,
          reason: "credential_disabled", now: now)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_credential_disabled",
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "configuration",
          metadata: {
            employee_id: employee.id,
            clock_subject_id: credential.clock_subject_id,
            worker_code: credential.worker_code
          }
        )

        serialize_admin_credential(credential, lockout: code_lockout_for(locked_company))
      end
    end

    # Identification mode, break types, and pairing duration (spec 6.1, 8.8, p1.17).
    # A switch to PIN only is refused above the size limit and while any active
    # credential lacks a lookup digest or shares one.
    def update_settings!(company:, authorize:, identification_mode: nil, break_types: nil, pairing_duration_days: UNSET,
                         pin_length: UNSET)
      unless identification_mode.nil? || TimekeepingKioskSetting::IDENTIFICATION_MODES.include?(identification_mode)
        raise ValidationError.new("invalid_identification_mode", "Choose PIN only or worker number + PIN.")
      end
      unless break_types.nil? || (break_types.is_a?(Array) && break_types.all?(String) &&
          (break_types - TimekeepingBreak::BREAK_TYPES).empty? && break_types.uniq.size == break_types.size)
        raise ValidationError.new("invalid_break_types", "Choose each offered break type at most once.")
      end
      unless pairing_duration_days == UNSET ||
          (pairing_duration_days.is_a?(Integer) && TimekeepingKioskSetting::PAIRING_DURATION_OPTIONS.include?(pairing_duration_days))
        raise ValidationError.new(
          "invalid_pairing_duration",
          "Choose 30 days, 90 days, 6 months, or 1 year for time-clock setup length."
        )
      end
      unless pin_length == UNSET || (pin_length.is_a?(Integer) && TimekeepingKioskSetting::PIN_LENGTH_OPTIONS.include?(pin_length))
        raise ValidationError.new("invalid_pin_length", "Choose 4, 5 or 6 digits for the shortest PIN allowed.")
      end

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, actor|
        # Canonical order: the policy row (FOR UPDATE) before the kiosk
        # lockout and settings, as PolicySettings and BreakTypes take them.
        policy_row = TimekeepingPolicySetting.where(company_id: locked_company.id).lock("FOR UPDATE").first if break_types
        KioskLockout.acquire!(locked_company.id)
        setting = KioskSettings.lock!(locked_company)
        # The shortest PIN allowed sets how guessable every PIN is, so only
        # Cornerstone staff change it, as with who may lock time.
        if pin_length != UNSET && pin_length != setting.pin_length && @audience != :staff
          raise ForbiddenError.new("pin_length_staff_only", "Only Cornerstone staff can change the shortest PIN allowed.")
        end
        mode = identification_mode || setting.identification_mode
        assert_pin_only_allowed!(locked_company) if mode == "pin_only" && !setting.pin_only?

        previous = {
          identification_mode: setting.identification_mode,
          break_types: setting.break_types,
          pairing_duration_days: setting.pairing_duration_days,
          pin_length: setting.pin_length
        }
        next_duration = pairing_duration_days == UNSET ? setting.pairing_duration_days : pairing_duration_days
        # Changing the minimum touches no PIN: shorter ones keep working and
        # Workers counts them to rotate (KioskPinLength).
        setting.update!(
          identification_mode: mode,
          break_types: break_types || setting.break_types,
          pairing_duration_days: next_duration,
          pin_length: pin_length == UNSET ? setting.pin_length : pin_length,
          updated_by_user: actor
        )
        # A company with its own break types keeps them in step (W-B).
        # Changing them advances the shared policy version, so a break-list
        # editor loaded before this save gets a 409 instead of archiving a
        # break added here.
        if break_types
          begin
            policy = policy_row ? PolicySettings.value_of(policy_row) : PolicySettings.default
            if BreakTypes.sync_kinds!(company: locked_company, kinds: break_types, actor: actor, policy: policy)
              policy_row ||= TimekeepingPolicySetting.new(company: locked_company)
              policy_row.assign_attributes("updated_by_user" => actor, "version" => (policy_row.version || 1) + 1)
              PolicySettings.save_row!(policy_row)
            end
          rescue BreakTypes::Error => error
            raise ValidationError.new(error.code, error.message, details: error.details)
          end
        end

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#settings_updated",
          record_type: "TimekeepingKioskSetting",
          record_id: setting.id,
          event_category: "configuration",
          metadata: {
            identification_mode_from: previous[:identification_mode],
            identification_mode_to: setting.identification_mode,
            break_types_from: previous[:break_types],
            break_types_to: setting.break_types,
            pairing_duration_days_from: previous[:pairing_duration_days],
            pairing_duration_days_to: setting.pairing_duration_days,
            pin_length_from: previous[:pin_length],
            pin_length_to: setting.pin_length
          }
        )

        {
          settings: serialize_settings(KioskSettings.value_of(setting)),
          pin_only_limit: KioskSettings::PIN_ONLY_LIMIT,
          active_credential_count: KioskSettings.active_credential_count(locked_company.id)
        }
      end
    end

    # Assigns or resets one worker's PIN (spec 6.2 + 3-way admin choice):
    # - mode: "generate" (default): system generates a collision-free PIN of the
    #   company's minimum length (PIN-only mode).
    # - mode: "custom": admin types a unique PIN from the company minimum to 8
    #   digits (PIN-only mode). Weak PINs (KioskPinPolicy.weak?) are
    #   pin_too_simple; a PIN any active worker uses (this one included) is
    #   pin_in_use.
    # - mode: "worker_self_set": enables the worker's kiosk credential in pending
    #   state so they choose their own PIN in the employee app (works in either mode).
    # Only activating a credential (creating one or re-enabling a disabled
    # one) counts against the PIN-only limit; resetting an active worker's PIN
    # never does. Raw PINs are never stored or audited.
    def assign_worker_pin!(company:, employee_id:, authorize:, mode: nil, pin: nil, worker_code: nil)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      normalized_mode = mode.nil? || mode.to_s.strip.empty? ? "generate" : mode.to_s.strip
      unless PIN_ASSIGN_MODES.include?(normalized_mode)
        raise ValidationError.new("invalid_pin_mode", "Choose generate, custom, or worker_self_set.")
      end

      clean_code = if worker_code.present?
        code = worker_code.to_s.strip.upcase
        unless code.match?(TimekeepingKioskWorkerCredential::WORKER_CODE_PATTERN)
          raise ValidationError.new(
            "invalid_worker_code",
            "Worker code must be 2 to 24 uppercase letters, numbers, or hyphens."
          )
        end
        code
      end

      # The company minimum and the weak-PIN check run under the lock
      # (staff_custom_pin_problem).
      if normalized_mode == "custom" && !KioskPinLookup.valid_format?(pin)
        raise ValidationError.new("invalid_pin", KioskPinPolicy.length_message(KioskPinLength::MIN))
      end

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, actor|
        # Settings row first, under the advisory lock, so two activations at
        # 99 credentials serialize and the second sees 100.
        KioskLockout.acquire!(locked_company.id)
        settings = KioskSettings.lock!(locked_company)
        if normalized_mode != "worker_self_set" && !settings.pin_only?
          raise ValidationError.new("pin_only_required",
            "System PINs are for PIN-only time clocks. In worker number + PIN mode, set the worker's number and PIN.")
        end

        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: parsed_employee_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee
        unless employee_eligible_for_kiosk?(employee, Time.current)
          raise ValidationError.new("employee_ineligible", "Only active non-terminated workers can be configured for kiosk clock-in.")
        end

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: true)
        credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id)
          .lock("FOR UPDATE")
          .first
        activating = !credential&.active?
        assert_pin_only_capacity!(locked_company, employee_id: employee.id) if activating && settings.pin_only?

        now = Time.current
        target_worker_code = if credential
          clean_code && !settings.pin_only? ? clean_code : credential.worker_code
        else
          clean_code && !settings.pin_only? ? clean_code : next_worker_code(locked_company)
        end
        returned_pin = nil
        attributes = case normalized_mode
        when "generate"
          returned_pin = KioskPinLookup.generate!(company_id: locked_company.id, worker_code: target_worker_code)
          system_pin_attributes(locked_company, returned_pin, actor: actor, now: now)
        when "custom"
          problem = staff_custom_pin_problem(locked_company, pin, worker_code: target_worker_code, minimum: settings.pin_length)
          raise problem if problem

          system_pin_attributes(locked_company, pin, actor: actor, now: now)
        when "worker_self_set"
          assert_worker_self_set_eligible!(locked_company, employee)
          self_set_pending_attributes(actor: actor, now: now)
        end

        if credential
          update_attrs = clean_code && !settings.pin_only? ? attributes.merge(worker_code: clean_code) : attributes
          credential.update!(update_attrs)
        else
          credential = TimekeepingKioskWorkerCredential.create!(
            attributes.merge(
              company: locked_company,
              clock_subject: subject,
              employee: employee,
              worker_code: target_worker_code
            )
          )
        end
        closed_count = close_active_sessions_for_subject!(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          status: "revoked",
          reason: "pin_reset",
          now: now
        )
        revoke_commit_grants_for_subject!(company_id: locked_company.id, clock_subject_id: subject.id,
          reason: "pin_reset", now: now)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_pin_assigned",
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "configuration",
          metadata: {
            credential_id: credential.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            mode: normalized_mode,
            activated: activating,
            closed_sessions_count: closed_count
          }
        )

        {
          pin: returned_pin,
          mode: normalized_mode,
          credential: serialize_admin_credential(credential, lockout: code_lockout_for(locked_company))
        }
      end
    rescue ActiveRecord::RecordNotUnique => error
      if error.message.to_s.include?("idx_tk_kiosk_creds_pin_lookup")
        raise ValidationError.new("pin_in_use", PIN_IN_USE_MESSAGE)
      end
      if error.message.to_s.include?("idx_tk_kiosk_creds_company_code")
        raise ConflictError.new("worker_code_taken", "That worker code is already assigned to another worker in this company.")
      end

      raise
    end

    # Lets the admin dialog say why a typed PIN can't be used before Save
    # (PIN-only mode). Same gate as assign_worker_pin!; it changes nothing, and
    # assign_worker_pin! checks again on save.
    def check_custom_worker_pin(company:, employee_id:, pin:, authorize:)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      unless KioskPinLookup.valid_format?(pin)
        raise ValidationError.new("invalid_pin", KioskPinPolicy.length_message(KioskPinLength::MIN))
      end

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, _actor|
        unless KioskSettings.for(locked_company).pin_only?
          raise ValidationError.new("pin_only_required",
            "System PINs are for PIN-only time clocks. In worker number + PIN mode, set the worker's number and PIN.")
        end
        employee = Employee.find_by(company_id: locked_company.id, id: parsed_employee_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

        credential = TimekeepingKioskWorkerCredential.find_by(company_id: locked_company.id, employee_id: employee.id)
        worker_code = credential ? credential.worker_code : next_worker_code(locked_company)
        problem = staff_custom_pin_problem(locked_company, pin, worker_code: worker_code)
        # A PIN of the wrong length is a bad request, as before the minimum moved here.
        raise problem if problem&.code == "invalid_pin"

        problem ? { available: false, code: problem.code, error: problem.message } : { available: true }
      end
    end

    # Give PINs to workers who need one (spec 6.2, 8.8): active credentials
    # of eligible workers (active, not terminated) with a missing or duplicate
    # lookup digest, plus active eligible workers
    # who have no credential yet (so the Workers list's "needs a PIN" count and
    # this button agree). A disabled credential stays disabled, and a worker
    # waiting to set their own PIN is left alone. Rotating valid PINs too needs
    # confirm "ROTATE <n>", n being the valid PINs that change. In PIN only,
    # new credentials stop at the limit and the rest are reported as skipped.
    # Works in either mode, so a company can get ready to switch.
    def assign_all_worker_pins!(company:, authorize:, rotate_valid: false, confirm: nil)
      rotate = rotate_valid == true

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, actor|
        KioskLockout.acquire!(locked_company.id)
        settings = KioskSettings.lock!(locked_company)

        now = Time.current
        plan = bulk_pin_plan(locked_company, settings, now)
        eligible_credentials = plan[:eligible_credentials]
        needing = plan[:needing]
        valid_count = plan[:valid_count]
        if rotate && confirm != "ROTATE #{valid_count}"
          raise ValidationError.new("rotation_confirmation_mismatch", "Type ROTATE #{valid_count} to give every worker a new PIN.",
            details: { "valid_pin_count" => valid_count, "slip_count" => bulk_pin_summary(plan)[:rotate_slip_count] })
        end

        slips = (rotate ? eligible_credentials : needing).filter_map do |candidate|
          # Worker lock order per credential, as sign-in and punches take it.
          employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: candidate.employee_id)
          TimekeepingClockSubject.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: candidate.clock_subject_id)
          credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: candidate.id)
          # Eligibility is rechecked with the clock as of now: the locks above can wait.
          next unless employee && employee_eligible_for_kiosk?(employee, Time.current) && credential&.active? && !credential.pin_self_set_pending?

          pin = KioskPinLookup.generate!(company_id: locked_company.id)
          credential.update!(system_pin_attributes(locked_company, pin, actor: actor, now: now))
          close_active_sessions_for_subject!(
            company_id: locked_company.id,
            clock_subject_id: credential.clock_subject_id,
            status: "revoked",
            reason: "pin_reset",
            now: now
          )
          revoke_commit_grants_for_subject!(company_id: locked_company.id, clock_subject_id: credential.clock_subject_id,
            reason: "pin_reset", now: now)
          {
            employee_id: employee.id.to_s,
            full_name: employee.full_name,
            worker_code: credential.worker_code,
            credential_id: credential.id.to_s,
            pin: pin
          }
        end

        created_slips, skipped_count, skipped_unsealed = issue_pins_for_workers_without_credentials!(locked_company, plan, actor: actor, now: now)
        slips += created_slips

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_pins_assigned",
          record_type: "Company",
          record_id: locked_company.id,
          event_category: "configuration",
          metadata: {
            rotate_valid: rotate,
            assigned_count: slips.size,
            needing_count: needing.size,
            valid_count: valid_count,
            created_count: created_slips.size,
            skipped_for_limit_count: skipped_count,
            skipped_for_unsealed_payroll_count: skipped_unsealed,
            credential_ids: slips.map { |slip| slip[:credential_id].to_i }
          }
        )

        { pins: slips, assigned_count: slips.size, created_count: created_slips.size, skipped_for_limit_count: skipped_count,
          skipped_for_unsealed_payroll_count: skipped_unsealed }
      end
    end

    # "Expire AIRE PINs" (KioskLegacyPins): deletes every AIRE PIN copy for
    # the company, moved or not. Works while the switch is paused, like
    # revoking, so a manager can always take them away.
    def expire_legacy_pins!(company:, authorize:)
      raise ForbiddenError.new("forbidden", "Only Cornerstone staff can expire AIRE PINs.") unless @audience == :staff

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        KioskLockout.acquire!(locked_company.id)
        deleted = KioskLegacyPins.expire_all!(company: locked_company, actor: actor)
        { deleted_count: deleted, legacy_pins: KioskLegacyPins.summary(locked_company.id) }
      end
    end

    # Renew (spec 8.8, p1.17): moves a paired tablet's expiry to
    # min(now + configured pairing duration, paired_at + 1 year) and clears both
    # renewal reminders in the same update. Past 1 year from original pairing
    # (including 365-day setups once paired), the tablet must be paired again
    # with a new code to rotate its device token. Existing paired tablets never
    # lose remaining time if the configured duration was lowered.
    def renew_device!(company:, device_id:, authorize:)
      parsed_device_id = parse_positive_id!(device_id, code: "invalid_device", message: "Invalid kiosk device ID.")

      with_admin_locked_company(company, authorize: authorize) do |locked_company, activation, actor|
        device = TimekeepingKioskDevice.where(company_id: locked_company.id)
          .lock("FOR UPDATE")
          .find_by(id: parsed_device_id)
        raise NotFoundError.new("device_not_found", "Kiosk device not found.") unless device

        site = TimekeepingSite.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: device.site_id)
        now = Time.current
        limit = device.paired_at && device.paired_at + MAX_PAIRING_AGE
        reason = if device.revoked? then "revoked"
        elsif device.pending_pairing? then "pending"
        elsif device.module_switch_id != activation.id then "re_pair_required"
        elsif device.expired?(now) then "expired"
        elsif !site&.active? then "site_archived"
        elsif now >= limit then "pairing_age_limit"
        end
        raise renew_not_allowed_error(reason) if reason

        duration_days = KioskSettings.for(locked_company).pairing_duration_days
        new_expires_at = [ now + duration_days.days, limit ].min
        extended = false
        if new_expires_at > device.expires_at
          previous_expires_at = device.expires_at
          device.update!(expires_at: new_expires_at, renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)
          extended = true

          AuditLog.record!(
            user: actor,
            organization_id: locked_company.organization_id,
            company_id: locked_company.id,
            action: "timekeeping_kiosk#device_renewed",
            record_type: "TimekeepingKioskDevice",
            record_id: device.id,
            event_category: "configuration",
            metadata: {
              kiosk_device_id: device.id,
              site_id: device.site_id,
              name: device.name,
              pairing_duration_days: duration_days,
              previous_expires_at: previous_expires_at.iso8601,
              expires_at: new_expires_at.iso8601
            }
          )
        # Already at the 1-year token-rotation ceiling (including 365-day setups
        # once paired): renewing again can't move it. A repeat that doesn't
        # advance a tablet short of the limit (same instant as pairing, or after
        # lowering the company setting) returns extended: false without mutating.
        elsif device.expires_at >= limit
          raise renew_not_allowed_error("pairing_age_limit")
        end

        active_session = TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id)
          .active
          .where("expires_at > ?", now)
          .exists?
        {
          device: serialize_admin_device(device, active_session: active_session, current_activation_id: activation.id),
          extended: extended
        }
      end
    end

    # Manager unlocks (spec 7.2, 8.8). Each writes an append-only unlock event
    # and an audit row; counts covered by it start again. They work while the
    # switch is paused so a paused site can always be reopened.
    def unlock_device!(company:, device_id:, authorize:)
      parsed_device_id = parse_positive_id!(device_id, code: "invalid_device", message: "Invalid kiosk device ID.")

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        device = TimekeepingKioskDevice.where(company_id: locked_company.id)
          .lock("FOR UPDATE")
          .find_by(id: parsed_device_id)
        raise NotFoundError.new("device_not_found", "Kiosk device not found.") unless device
        if device.revoked?
          raise ConflictError.new("already_revoked", "This kiosk device has been revoked and can't be unlocked.")
        end

        lockout = KioskLockout.new(company: locked_company, device: device, identification_mode: identification_mode_for(locked_company))
        lockout.acquire!
        event = lockout.unlock_device!(actor: actor)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#device_unlocked",
          record_type: "TimekeepingKioskDevice",
          record_id: device.id,
          event_category: "security",
          metadata: { kiosk_device_id: device.id, site_id: device.site_id, name: device.name, lock_event_id: event.id }
        )

        open_activation_id = ModuleSwitch.open_activation_id(locked_company, SWITCH_KEY)
        active_session = TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id)
          .active
          .where("expires_at > ?", Time.current)
          .exists?
        serialize_admin_device(device, active_session: active_session, current_activation_id: open_activation_id, lockout: lockout)
      end
    end

    def unlock_all_devices!(company:, authorize:)
      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        devices = TimekeepingKioskDevice.where(company_id: locked_company.id).order(:id).lock("FOR UPDATE").to_a
        event = KioskLockout.unlock_company!(company: locked_company, devices: devices, actor: actor)
        # Retired per-credential locks, cleared after the advisory lock as
        # sign-in orders them.
        TimekeepingKioskWorkerCredential.where(company_id: locked_company.id)
          .where("failed_attempts > 0 OR locked_until IS NOT NULL")
          .update_all(failed_attempts: 0, failed_window_started_at: nil, locked_until: nil, updated_at: Time.current)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#company_unlocked",
          record_type: "Company",
          record_id: locked_company.id,
          event_category: "security",
          metadata: { lock_event_id: event.id, devices_count: devices.count { |device| !device.revoked? } }
        )

        { unlocked: true, devices_count: devices.count { |device| !device.revoked? } }
      end
    end

    # "Lock all time clocks" (AP-2): one audited company pause that only a
    # manager's Unlock all lifts. No one can sign in, and every signed-in
    # worker is signed out at once; a session closed this way can't deliver
    # its commit grant either (GRANT_DELIVERABLE_ENDED_REASONS). A punch a
    # worker tapped and finished before the lock may still finish saving.
    # A second tap while the lock is in force changes nothing. Works while
    # the switch is paused, like Unlock all.
    def lock_all_devices!(company:, reason:, authorize:)
      clean_reason = reason.is_a?(String) ? reason.strip : ""
      if clean_reason.empty?
        raise ValidationError.new("reason_required", "Say why you're locking every time clock.")
      end
      if clean_reason.length > TimekeepingKioskLockEvent::REASON_MAX
        raise ValidationError.new("invalid_reason",
          "The reason must be #{TimekeepingKioskLockEvent::REASON_MAX} characters or fewer.")
      end

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        devices = TimekeepingKioskDevice.where(company_id: locked_company.id).order(:id).lock("FOR UPDATE").to_a
        live = devices.reject(&:revoked?)
        KioskLockout.acquire!(locked_company.id)
        if (existing = KioskLockout.manager_lock_in_force(locked_company.id))
          next { locked: true, already_locked: true, devices_count: live.size, company_lock: company_lock_payload(locked_company) }
            .merge(lock_event_id: existing.id.to_s)
        end

        now = Time.current
        event = KioskLockout.lock_company!(company: locked_company, actor: actor, reason: clean_reason, now: now)
        # Company-wide, after the lockout row: a tablet paired while the
        # device rows above were being locked can't keep a session either.
        sessions = TimekeepingKioskSession.where(company_id: locked_company.id).active.order(:id).lock("FOR UPDATE").to_a
        sessions.each do |session|
          session.update!(status: "revoked", session_token_digest: nil, ended_at: now, ended_reason: "manager_lock")
        end
        closed = sessions.size

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#company_locked",
          record_type: "Company",
          record_id: locked_company.id,
          event_category: "security",
          metadata: { lock_event_id: event.id, devices_count: live.size, closed_sessions_count: closed, reason: clean_reason }
        )

        { locked: true, already_locked: false, devices_count: live.size, lock_event_id: event.id.to_s,
          company_lock: company_lock_payload(locked_company) }
      end
    end

    # Clears a typed-number lock for this worker's number; no device involved.
    def unlock_worker_code!(company:, employee_id:, authorize:)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        # Advisory lock before the worker rows, the order sign-in uses.
        KioskLockout.acquire!(locked_company.id)
        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: parsed_employee_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: false)
        credential = if subject
          TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id, clock_subject_id: subject.id)
            .lock("FOR UPDATE")
            .first
        end
        raise NotFoundError.new("credential_not_found", "Kiosk credential not found for this worker.") unless credential

        events = KioskLockout.unlock_worker_code!(company: locked_company, code: credential.worker_code, actor: actor)
        # Retired per-credential counters; cleared so an old lock can't linger.
        if credential.failed_attempts.positive? || credential.locked_until.present?
          credential.update!(failed_attempts: 0, failed_window_started_at: nil, locked_until: nil)
        end

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_code_unlocked",
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "security",
          metadata: { employee_id: employee.id, clock_subject_id: subject.id, lock_event_ids: events.map(&:id) }
        )

        serialize_admin_credential(credential, lockout: code_lockout_for(locked_company))
      end
    end

    # --- Kiosk Tablet Operations (employee_web only) ---

    def pair_device!(company_id:, device_id:, pairing_code:)
      code_digest = KioskPinVerifier.digest_pairing_code(pairing_code)
      raise UnauthorizedError.new("invalid_pairing_code", "Invalid or expired pairing code.") unless code_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = TimekeepingKioskDevice.where(company_id: locked_company.id)
          .lock("FOR UPDATE")
          .find_by(id: device_id)
        unless device&.pending_pairing? && device.module_switch_id == activation.id && device.pairing_code_digest.present? &&
            ActiveSupport::SecurityUtils.secure_compare(device.pairing_code_digest, code_digest)
          raise UnauthorizedError.new("invalid_pairing_code", "Invalid or expired pairing code.")
        end

        now = Time.current
        if device.pairing_expired?(now)
          raise UnauthorizedError.new("pairing_code_expired", "This pairing code has expired. Ask a site manager for a new one.")
        end

        site = TimekeepingSite.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: device.site_id)
        unless site&.active?
          raise ForbiddenError.new("site_archived", "This kiosk site is no longer active.")
        end

        # The site lock can wait past the code's expiry; recheck before issuing a token.
        now = Time.current
        if device.pairing_expired?(now)
          raise UnauthorizedError.new("pairing_code_expired", "This pairing code has expired. Ask a site manager for a new one.")
        end

        settings = KioskSettings.for(locked_company)
        duration_days = settings.pairing_duration_days
        raw_token = KioskPinVerifier.generate_device_token
        token_digest = KioskPinVerifier.digest_token(raw_token)
        expires_at = now + duration_days.days

        device.update!(
          status: "paired",
          pairing_code_digest: nil,
          device_token_digest: token_digest,
          paired_at: now,
          expires_at: expires_at,
          last_seen_at: now,
          renewal_7d_reminded_at: nil,
          renewal_1d_reminded_at: nil
        )

        audit_kiosk_event!(
          company: locked_company,
          device: device,
          action: "timekeeping_kiosk#device_paired",
          record_type: "TimekeepingKioskDevice",
          record_id: device.id,
          metadata: {
            kiosk_device_id: device.id,
            site_id: site.id,
            site_name: site.name,
            pairing_duration_days: duration_days,
            expires_at: expires_at.iso8601
          }
        )

        {
          "device_token" => raw_token,
          "device" => serialize_public_device(locked_company, device, site),
          "lock" => public_lock_state(locked_company, device, now, settings: settings)
        }.merge(kiosk_configuration_fields(locked_company, device, site.timezone, settings: settings))
      end
    end

    def device_status(company_id:, device_id:, device_token:)
      token_digest = KioskPinVerifier.digest_token(device_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless token_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: token_digest,
          lock_mode: "FOR SHARE"
        )
        site = lock_and_verify_active_site!(company: locked_company, site_id: device.site_id)

        # The site lock can wait past the pairing's expiry.
        now = Time.current
        assert_device_current!(device, now)
        calendar = resolve_calendar(locked_company.id, now)
        settings = KioskSettings.for(locked_company)
        {
          "device" => serialize_public_device(locked_company, device, site),
          "timezone" => calendar[:timezone],
          "server_now" => format_instant(now, calendar[:timezone]),
          "local_date" => calendar[:work_date].iso8601,
          "lock" => public_lock_state(locked_company, device, now, settings: settings)
        }.merge(kiosk_configuration_fields(locked_company, device, calendar[:timezone], settings: settings))
      end
    end

    # PIN only takes {pin}; number + PIN takes {worker_code, pin}. The
    # controller passes worker_code_present from the raw body, so a body that
    # doesn't fit the company's mode gets identification_mode_changed and the
    # tablet redraws its steps (spec 6.1, 8.3).
    def start_worker_session!(company_id:, device_id:, device_token:, pin:, worker_code: nil,
      worker_code_present: !worker_code.nil?)
      token_digest = KioskPinVerifier.digest_token(device_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless token_digest

      failure_to_raise = nil
      pending_alert = nil
      conflict_alert = nil
      response_payload = nil
      notice_company = notice_employee = nil

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: token_digest,
          lock_mode: "FOR UPDATE"
        )
        site = lock_and_verify_active_site!(company: locked_company, site_id: device.site_id)

        # The lockout counts run under the company advisory lock, which can
        # wait on another sign-in; take the time and check the device after it.
        # Device checks come first and reveal nothing about any PIN.
        # The advisory lock also orders this read after any mode switch.
        KioskLockout.acquire!(locked_company.id)
        now = Time.current
        assert_device_current!(device, now)
        settings = KioskSettings.for(locked_company)
        raise identification_mode_changed_error(settings, locked_company) if worker_code_present == settings.pin_only?

        clean_code = settings.pin_only? ? nil : worker_code.to_s.strip.upcase
        unless pin.is_a?(String) && (settings.pin_only? || clean_code.present?)
          message = settings.pin_only? ? "Enter your PIN." : "Enter your worker code and 4 to 8 digit PIN."
          raise ValidationError.new("invalid_credentials_format", message)
        end

        # While a PIN-only PIN can be shorter than 6 digits, the budgets are
        # tighter and every pause emails the admins (KioskPinLength).
        strict = settings.pin_only? && KioskPinLength.state(locked_company.id, minimum: settings.pin_length, now: now).strict
        lockout = KioskLockout.new(
          company: locked_company,
          device: device,
          identification_mode: settings.identification_mode,
          now: now,
          strict: strict
        )
        lockout_code = clean_code
        lockout.assert_attempt_allowed!(code: lockout_code)

        credential = employee = subject = assignment = nil
        # An AIRE PIN waiting to move (KioskLegacyPins), and the credential
        # row it will update, if the worker already has one without a PIN.
        legacy_pin = legacy_credential = nil
        # An AIRE row whose PIN is also this Payroll worker's, while the AIRE
        # worker could still use it: nobody can tell who typed it.
        shared_pin = nil
        # A Payroll PIN an AIRE worker also had: they know it, so it is
        # refused until staff replace it (KioskLegacyPins.replacement_needed?).
        replace_pin = false
        # An AIRE row matching a Payroll PIN whose worker couldn't sign in
        # anyway. It is retired, and the Payroll PIN flagged, only once the
        # typed PIN is verified at the Payroll worker's site.
        retire_pin = nil
        # Any 4 to 8 digits in PIN only, whatever the company minimum, so a
        # PIN set before the minimum was raised still works. Every other
        # attempt fails the same way as a wrong PIN.
        format_ok = if settings.pin_only?
          KioskPinLookup.valid_format?(pin)
        else
          KioskPinVerifier.valid_pin_format?(pin)
        end
        if format_ok
          credential, employee, subject = if settings.pin_only?
            lock_worker_by_pin(locked_company, pin)
          else
            lock_worker_by_code(locked_company, clean_code)
          end
          if settings.pin_only?
            legacy_match = KioskLegacyPins.find_live(pin, company_id: locked_company.id, now: now)
            if legacy_match && credential && legacy_match.employee_id != credential.employee_id
              # The PIN is both a Payroll worker's and an AIRE worker's. If the
              # AIRE worker can't sign in anyway, their copy is retired below.
              # Otherwise nobody can tell who typed it, so the PIN is refused
              # for both, every time, until staff give the AIRE worker a
              # Payroll PIN (that deletes the row). The row stays so a second
              # try can't reach the Payroll worker's session. Either way the
              # AIRE worker knows the Payroll PIN, so it must be replaced.
              legacy_row, usable = shared_legacy_pin(locked_company, legacy_match, now)
              usable ? (shared_pin = legacy_row) : (retire_pin = legacy_row)
            elsif legacy_match && credential.nil?
              legacy_pin, legacy_credential, employee, subject = lock_worker_by_legacy_pin(locked_company, device, legacy_match, pin, now)
            end
            replace_pin = shared_pin.nil? && retire_pin.nil? && KioskLegacyPins.replacement_needed?(credential)
          end
          if subject && (credential&.active? || legacy_pin)
            assignment = lock_site_assignment(company: locked_company, clock_subject: subject, site_id: site.id)
          end
        end
        now = Time.current
        assert_device_current!(device, now)
        # A per-credential lock from before the lock events table still
        # holds, as it does for punches, so no one signs in only to be
        # refused at clock-in. In PIN only a distinct answer would confirm
        # that the PIN is someone's, so it fails like any other miss.
        if credential&.active? && credential.locked?(now)
          raise lockout.code_locked_error(credential.locked_until) unless settings.pin_only?

          assignment = nil
        end

        # Only a kiosk authorized for this worker can check their PIN. Every
        # other attempt (unknown number, wrong site, wrong-length PIN, or a
        # worker who hasn't finished choosing their own PIN yet) runs the same
        # one scrypt derivation and counts as a miss.
        # The shared-PIN refusal is only for a tablet at a site one of the two
        # workers is assigned to; anywhere else it is an ordinary miss, so the
        # tablet learns nothing about either worker. The same goes for a
        # Payroll PIN waiting to be replaced, at the Payroll worker's sites.
        # A retired or replaced PIN is only the Payroll worker's to answer
        # for: if that worker can't sign in anyway it is an ordinary miss.
        conflict_pin = shared_pin || ((retire_pin || replace_pin) && employee_eligible_for_kiosk?(employee, now))
        shared_on_site = conflict_pin &&
          (assignment.present? || (shared_pin && legacy_worker_on_site?(locked_company, shared_pin, site)))
        pin_valid = if conflict_pin && shared_on_site
          # Confirms the typed PIN really is the Payroll worker's before the
          # tablet says to see a manager; the same one scrypt check as a
          # normal sign-in.
          KioskPinVerifier.verify_pin(pin, credential.pin_verifier)
        elsif conflict_pin
          KioskPinVerifier.dummy_verify!
          false
        elsif assignment && legacy_pin && employee_eligible_for_kiosk?(employee, now)
          KioskLegacyPins.verify_digest(pin, legacy_pin.pin_digest)
        elsif assignment && credential && !credential.pin_self_set_pending? && employee_eligible_for_kiosk?(employee, now)
          KioskPinVerifier.verify_pin(pin, credential.pin_verifier)
        else
          KioskPinVerifier.dummy_verify!
        end
        now = Time.current
        assert_device_current!(device, now)
        if conflict_pin && pin_valid
          # Counts as a strike, so the shared PIN can't be tried without
          # limit. Staff hear once per AIRE row (audit plus email).
          failure_lockout = KioskLockout.new(
            company: locked_company,
            device: device,
            identification_mode: lockout.identification_mode,
            now: now,
            strict: lockout.strict
          )
          # A pause or wait the strike trips still wins; otherwise the tablet
          # says to see a manager instead of "wrong PIN".
          failure_to_raise = failure_lockout.record_failure!(code: lockout_code)
          if failure_to_raise.nil? || failure_to_raise.code == "invalid_credentials"
            failure_to_raise = ForbiddenError.new(SHARED_PIN_CODE, SHARED_PIN_MESSAGE)
          end
          pending_alert = failure_lockout.pending_alert
          if shared_pin
            conflict_alert = record_shared_legacy_pin!(locked_company, device, shared_pin, credential, site, now)
          elsif retire_pin
            conflict_alert = retire_shared_legacy_pin!(locked_company, device, retire_pin, credential, site, now)
          end
          next
        end
        unless pin_valid && employee_eligible_for_kiosk?(employee, now)
          failure_lockout = KioskLockout.new(
            company: locked_company,
            device: device,
            identification_mode: lockout.identification_mode,
            now: now,
            strict: lockout.strict
          )
          failure_to_raise = failure_lockout.record_failure!(code: lockout_code)
          pending_alert = failure_lockout.pending_alert
          next
        end

        lockout.record_success!
        device.update!(last_seen_at: now)
        move_legacy_pin!(locked_company, device, legacy_pin, legacy_credential, employee, subject, pin, now) if legacy_pin

        # End any prior open session on this kiosk so no two worker sessions ever overlap.
        close_active_sessions_for_device!(
          company_id: locked_company.id,
          device_id: device.id,
          status: "ended",
          reason: "superseded_by_next_worker",
          now: now
        )

        # Closing the prior session can wait on a staff PIN change that holds
        # its row. Recheck with fresh time; raising rolls back the whole sign-in.
        now = Time.current
        assert_device_current!(device, now)
        assert_worker_eligible_for_sign_in!(employee, now)

        raw_session_token = KioskPinVerifier.generate_session_token
        raw_commit_grant = KioskPinVerifier.generate_commit_grant
        session = TimekeepingKioskSession.create!(
          company: locked_company,
          kiosk_device: device,
          site: site,
          clock_subject: subject,
          employee: employee,
          module_switch: activation,
          session_token_digest: KioskPinVerifier.digest_token(raw_session_token),
          status: "active",
          started_at: now,
          expires_at: [ now + SESSION_TTL, device.expires_at ].min,
          **commit_grant_attributes(raw_commit_grant, device, now)
        )

        active_shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active
          .includes(:punches, work_choice_record: %i[site work_category schedule review_group])
          .first

        allowed_categories = allowed_work_categories(assignment)

        active_break = active_break_for(locked_company, active_shift)
        calendar = resolve_calendar(locked_company.id, now)
        policy = PolicySettings.for(locked_company)
        problem = KioskDelivery.last_action_problem(company_id: locked_company.id, clock_subject_id: subject.id, now: now,
          clocked_out: active_shift.nil?, current_session_id: session.id)

        audit_kiosk_event!(
          company: locked_company,
          device: device,
          action: "timekeeping_kiosk#session_started",
          record_type: "TimekeepingKioskSession",
          record_id: session.id,
          metadata: {
            kiosk_device_id: device.id,
            kiosk_session_id: session.id,
            site_id: site.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            expires_at: session.expires_at.iso8601
          }
        )

        response_at = Time.current
        assert_worker_session_current!(device, session, response_at)
        assert_worker_eligible_for_sign_in!(employee, response_at)
        response_payload = {
          "session_token" => raw_session_token,
          "expires_at" => session.expires_at.in_time_zone(calendar[:timezone]).iso8601(3),
          "ttl_seconds" => (session.expires_at - now).floor,
          "timezone" => calendar[:timezone],
          "server_now" => now.in_time_zone(calendar[:timezone]).iso8601(3),
          "local_date" => calendar[:work_date].iso8601,
          "site" => {
            "id" => site.id.to_s,
            "name" => site.name,
            "timezone" => site.timezone
          },
          "worker" => {
            "display_name" => worker_display_name(employee),
            "status" => active_shift ? active_shift.status : "clocked_out",
            "active_shift" => active_shift ? serialize_shift(active_shift).merge(
              "open_check" => StaleShiftCheck.open_check(active_shift, at: now, policy: policy),
              "ended_unpaid_break_seconds" => ended_unpaid_break_seconds(locked_company, active_shift)
            ) : nil,
            "active_break" => active_break ? serialize_active_break(active_break, at: now, policy: policy) : nil,
            "last_action_problem" => KioskDelivery.serialize_problem(problem, calendar[:timezone]),
            "assignment_version" => assignment.version,
            "allowed_work_categories" => allowed_categories,
            "work_switch" => kiosk_work_switch_state(locked_company, active_shift, allowed_categories, calendar[:timezone]),
            "stop_earlier" => stop_earlier_bounds(locked_company, active_shift, active_break),
            **policy.break_configuration(settings.break_types, company: locked_company),
            "hours_summary" => worker_hours_summary(locked_company, subject, calendar: calendar),
            "reportable_lunches" => kiosk_reportable_lunches(locked_company, subject, now),
            # "Send me my pay stub" is offered only where it can be fulfilled (#880).
            "pay_stub_requests" => WorkerStatements.company_usable?(locked_company.organization, locked_company)
          },
          "session_max_expires_at" => session_max_expires_at(session, device).in_time_zone(calendar[:timezone]).iso8601(3),
          "commit_grant" => serialize_commit_grant(raw_commit_grant, session, calendar[:timezone])
        }
        notice_company = locked_company
        notice_employee = employee
      end

      # Alerts go out after the commit, never while holding the advisory lock.
      PortalNotifications.timekeeping_kiosk_paused!(**pending_alert) if pending_alert
      PortalNotifications.timekeeping_kiosk_pin_conflict!(**conflict_alert) if conflict_alert
      raise failure_to_raise if failure_to_raise

      attach_cutoff_notice!(response_payload, notice_company, notice_employee) if notice_company
      response_payload
    end

    # The worker's own unpaid lunches from the last KIOSK_LOOKBACK they can
    # still say they worked through (W-B): the button after lunch and at the
    # next PIN entry.
    def kiosk_reportable_lunches(company, subject, now)
      shifts = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id).not_undone
        .where(clocked_in_at: (now - WorkedDuringMeal::KIOSK_LOOKBACK - 1.day)..).to_a
      WorkedDuringMeal.reportable_breaks(company_id: company.id, shifts: shifts)
        .select { |brk| brk.ended_at >= now - WorkedDuringMeal::KIOSK_LOOKBACK }
        .map { |brk| WorkedDuringMeal.serialize_reportable(brk) }
    end

    def end_worker_session!(company_id:, device_id:, device_token:, session_token:)
      device_digest = KioskPinVerifier.digest_token(device_token)
      session_digest = KioskPinVerifier.digest_token(session_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless device_digest
      raise UnauthorizedError.new("kiosk_session_unauthorized", "No active worker session.") unless session_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: device_digest,
          lock_mode: "FOR SHARE"
        )
        session = TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id)
          .where(session_token_digest: session_digest)
          .lock("FOR UPDATE")
          .first
        raise UnauthorizedError.new("kiosk_session_unauthorized", "Worker session is no longer active.") unless session&.active?

        now = Time.current
        final_status = session.expired?(now) ? "expired" : "ended"
        session.update!(
          status: final_status,
          session_token_digest: nil,
          ended_at: now,
          ended_reason: final_status == "expired" ? "session_expired" : "worker_done"
        )

        { "ended" => true }
      end
    end

    # "Still here?" (spec 8.5): moves the session's expiry to
    # min(now + 2 min, started_at + 15 min, device expiry), under the punch
    # lock order with every punch check. A failed check closes the session
    # and the close commits before the error is raised. Repeating it is
    # harmless, so it takes no idempotency key and writes no audit row.
    def extend_worker_session!(company_id:, device_id:, device_token:, session_token:)
      with_fenced_kiosk_punch_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token,
        on_revalidation_failure: :close_session
      ) do |locked_company, _activation, device, session, _site, _employee, _subject, _assignment, _recheck, now|
        calendar = resolve_calendar(locked_company.id, now)
        max_expires_at = session_max_expires_at(session, device)
        if session.expires_at >= max_expires_at
          raise ConflictError.new(
            "session_extension_limit",
            "This sign-in can't be extended any further. Sign in again.",
            details: { "session_max_expires_at" => max_expires_at.in_time_zone(calendar[:timezone]).iso8601(3) }
          )
        end

        # Before the cap, a same-instant repeat or a small clock step-back
        # can't move the expiry forward; the stored expiry stays and the
        # repeat is harmless.
        expires_at = [ now + SESSION_TTL, max_expires_at ].min
        if expires_at > session.expires_at
          session.update!(expires_at: expires_at)
        else
          expires_at = session.expires_at
        end
        {
          "expires_at" => expires_at.in_time_zone(calendar[:timezone]).iso8601(3),
          "server_now" => now.in_time_zone(calendar[:timezone]).iso8601(3),
          "ttl_seconds" => (expires_at - now).floor,
          "session_max_expires_at" => max_expires_at.in_time_zone(calendar[:timezone]).iso8601(3)
        }
      end
    end

    # Every punch also takes the delivery fields of spec 8.10: commit_grant
    # (header X-Kiosk-Commit-Grant, used when the session is no longer live),
    # attended (header X-Kiosk-Attended) and queued_ms, the tablet's
    # monotonic time since the count ended.
    def clock_in!(company_id:, device_id:, device_token:, session_token:, action_key:, work_category_id: nil, assignment_version: nil,
                  commit_grant: nil, attended: true, queued_ms: nil)
      key = normalize_action_key!(action_key)
      queued = normalize_queued_ms!(queued_ms)
      parsed_category_id = normalize_optional_positive_id!(
        work_category_id,
        code: "invalid_work_category",
        message: "Choose a valid assigned work category."
      )
      parsed_version = normalize_optional_positive_id!(
        assignment_version,
        code: "invalid_assignment_version",
        message: "Supply a valid assignment version."
      )

      with_fenced_kiosk_delivery_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token,
        commit_grant: commit_grant,
        attended: attended,
        queued_ms: queued
      ) do |locked_company, activation, device, session, site, employee, subject, assignment, recheck, delivery|
        fingerprint = build_fingerprint(
          action_type: "clock_in",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          kiosk_device_id: device.id,
          site_id: site.id,
          shift_id: nil,
          work_category_id: parsed_category_id,
          assignment_version: parsed_version
        )

        # Replay check happens ONLY AFTER full org/company/switch/device/session/site/worker/assignment revalidation.
        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_in", fingerprint))
          next replayed
        end
        begin_delivery!(delivery, locked_company: locked_company, device: device, subject: subject, action_key: key,
          kind: "clock_in")

        validated_choice = if parsed_category_id
          begin
            validate_kiosk_work_choice!(
              company: locked_company,
              subject: subject,
              site_id: site.id,
              work_category_id: parsed_category_id,
              assignment_version: parsed_version
            )
          rescue ConflictError, ValidationError => error
            raise unless STALE_CATEGORY_CODES.include?(error.code)

            # The current choices, read under the same locks, so the tablet
            # can redraw them without signing in again.
            worker = { "assignment_version" => assignment.version, "allowed_work_categories" => allowed_work_categories(assignment) }
            raise error.class.new(error.code, error.message, details: error.details.merge("worker" => worker))
          end
        end

        active = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active
          .includes(:punches, work_choice_record: %i[site work_category schedule review_group])
          .first
        if active
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: "already_clocked_in",
            message: "You are already clocked in.",
            details: worker_state_details(locked_company, active, current_time),
            company: locked_company,
            subject: subject,
            employee: employee,
            device: device,
            session: session,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        occurred_at = delivery.record!(recheck.call(capture_punch_at!(employee)))
        refuse_fenced_punch!(employee, occurred_at, kind: :open)
        calendar = resolve_calendar(locked_company.id, occurred_at)
        Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: calendar[:work_date], to: calendar[:work_date],
          error_class: ConflictError)

        overlapping = subject.shifts.where(company_id: locked_company.id)
          .overlapping_raw_or_effective_interval(occurred_at, nil)
          .includes(:punches, work_choice_record: %i[site work_category schedule review_group])
          .order(:id)
          .first
        if overlapping
          next record_rejected_outcome!(
            action_type: "clock_in",
            code: "overlapping_shift",
            message: "This clock-in overlaps an existing shift.",
            details: worker_state_details(locked_company, nil, current_time).merge("conflicting_shift" => serialize_shift(overlapping)),
            company: locked_company,
            subject: subject,
            employee: employee,
            device: device,
            session: session,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        # The kiosk follows the company's scheduled clocking rules once either
        # is set (p3.02): the early window and, when required, a scheduled
        # shift. Without them it clocks in as before.
        rules = Timekeeping::ClockRules.for(locked_company)
        if rules.scheduled_rules_on?
          attendance = Timekeeping::Attendance.evaluate_clock_in(company: locked_company, clock_subject: subject, at: occurred_at, rules: rules)
          if attendance.refused?
            next record_rejected_outcome!(
              action_type: "clock_in",
              code: attendance.code,
              message: attendance.message,
              details: attendance.details,
              company: locked_company,
              subject: subject,
              employee: employee,
              device: device,
              session: session,
              action_key: key,
              fingerprint: fingerprint
            )
          end
        end

        shift = TimekeepingShift.create!(
          company: locked_company,
          clock_subject: subject,
          module_switch: activation,
          status: "working",
          timezone: calendar[:timezone],
          clocked_in_at: occurred_at,
          clock_in_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on]
        )
        reviews = [
          record_late_delivery_review!(delivery, shift: shift, employee: employee, brk: nil, device: device, session: session)
        ].compact

        record_kiosk_clock_evidence!(
          action_type: "clock_in",
          response_status: 201,
          company: locked_company,
          activation: activation,
          subject: subject,
          employee: employee,
          shift: shift,
          device: device,
          session: session,
          site: site,
          occurred_at: occurred_at,
          calendar: calendar,
          action_key: key,
          fingerprint: fingerprint,
          existing_punches: [],
          validated_choice: validated_choice,
          extra_payload: reviews.any? ? { "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) } } : {},
          extra_audit_metadata: delivery_audit_metadata(delivery, reviews)
        )
      end
    end

    # shift_check is the answer to the stale-shift question (spec 4.20, 8.4).
    # It is recorded, never required: a forgotten clock-out, or no answer on a
    # shift that is stale at the recorded time, saves and writes a
    # stale_shift_review in the same transaction, and so does a clock-out of
    # a long unscheduled shift (8.12).
    def clock_out!(company_id:, device_id:, device_token:, session_token:, action_key:, shift_id: nil, shift_check: nil,
                   commit_grant: nil, attended: true, queued_ms: nil)
      key = normalize_action_key!(action_key)
      queued = normalize_queued_ms!(queued_ms)
      requested_shift_id = normalize_optional_positive_id!(
        shift_id,
        code: "invalid_shift_id",
        message: "Supply a valid shift ID."
      )
      normalized_shift_check = normalize_optional_choice!(
        shift_check, SHIFT_CHECKS,
        code: "invalid_shift_check",
        message: "Supply still_working or forgot_clock_out for shift_check."
      )

      with_fenced_kiosk_delivery_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token,
        commit_grant: commit_grant,
        attended: attended,
        queued_ms: queued
      ) do |locked_company, activation, device, session, site, employee, subject, _assignment, recheck, delivery|
        fingerprint = build_fingerprint(
          action_type: "clock_out",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          kiosk_device_id: device.id,
          site_id: site.id,
          shift_id: requested_shift_id,
          extra: normalized_shift_check ? { shift_check: normalized_shift_check } : {}
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_out", fingerprint))
          next replayed
        end
        begin_delivery!(delivery, locked_company: locked_company, device: device, subject: subject, action_key: key,
          kind: "clock_out")

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active
          .lock("FOR UPDATE")
          .first
        occurred_at = delivery.record!(recheck.call(capture_punch_at!(employee, kind: :close, shift: shift)))
        refuse_fenced_punch!(employee, occurred_at, kind: :close, shift: shift)
        if shift
          Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: shift.clock_in_work_date,
            to: [ shift.clock_in_work_date, PayrollBusinessClock.date_for(occurred_at) ].max, error_class: ConflictError)
        end

        reject = lambda do |code, message, details = nil|
          record_rejected_outcome!(
            action_type: "clock_out",
            code: code,
            message: message,
            details: details || worker_state_details(locked_company, shift, occurred_at),
            company: locked_company,
            subject: subject,
            employee: employee,
            device: device,
            session: session,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        next reject.call("not_clocked_in", "You are not currently clocked in.") unless shift
        next reject.call("shift_on_break", "End your break before clocking out.") if shift.on_break?
        if requested_shift_id && shift.id != requested_shift_id
          next reject.call("shift_mismatch", "Your active shift changed. Refresh and try again.")
        end
        if occurred_at < shift.clocked_in_at
          next reject.call("invalid_clock_out_time", "Clock-out time cannot be earlier than clock-in time.")
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        overlapping = subject.shifts.where(company_id: locked_company.id)
          .where.not(id: shift.id)
          .overlapping_raw_or_effective_interval(shift.clocked_in_at, occurred_at)
          .includes(:punches)
          .order(:id)
          .first
        if overlapping
          next reject.call(
            "overlapping_shift",
            "This clock-out overlaps an existing shift.",
            worker_state_details(locked_company, shift, occurred_at).merge("conflicting_shift" => serialize_shift(overlapping))
          )
        end

        # Decided before the shift completes, from the clock-in and its
        # captured schedule only.
        policy = PolicySettings.for(locked_company)
        stale_check = StaleShiftCheck.call(shift: shift, at: occurred_at, policy: policy)

        # Same policy totals as phone clock-out, including breaks taken by phone.
        completed_breaks = shift.breaks.where(company_id: locked_company.id).completed.chronological.to_a
        computed = PolicyEvaluator.worked_seconds_for(
          clocked_in_at: shift.clocked_in_at,
          clocked_out_at: occurred_at,
          breaks: completed_breaks
        )

        shift.update!(
          status: "completed",
          clocked_out_at: occurred_at,
          clock_out_work_date: calendar[:work_date],
          worked_seconds: computed[:worked_seconds],
          paid_break_seconds: computed[:paid_break_seconds],
          unpaid_break_seconds: computed[:unpaid_break_seconds]
        )

        reviews = [
          record_automatic_stale_review!(
            shift: shift,
            employee: employee,
            action_kind: "clock_out",
            brk: nil,
            clock_out: true,
            check: stale_check,
            shift_check: normalized_shift_check,
            recorded_at: occurred_at,
            action_key: key,
            channel: kiosk_review_channel(device, session)
          ),
          record_late_delivery_review!(delivery, shift: shift, employee: employee, brk: nil, device: device, session: session,
            policy: policy)
        ].compact

        result = record_kiosk_clock_evidence!(
          action_type: "clock_out",
          response_status: 200,
          company: locked_company,
          activation: activation,
          subject: subject,
          employee: employee,
          shift: shift,
          device: device,
          session: session,
          site: site,
          occurred_at: occurred_at,
          calendar: calendar,
          action_key: key,
          fingerprint: fingerprint,
          existing_punches: nil,
          extra_payload: { "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) } },
          extra_audit_metadata: { shift_check: normalized_shift_check, review_exception_ids: reviews.map(&:id) }
            .merge(delivery_audit_metadata(delivery))
        )
        next result unless normalized_shift_check == "forgot_clock_out" && !delivery.grant?

        with_next_session(result, replace_session_for_new_shift!(locked_company, device, session, site))
      end
    end

    # "Switch work" on the shared tablet (AP-2, AIRE parity): the signed-in
    # worker's open, working shift changes work category through the same
    # CategorySwitches.record! the phone and staff recovery use, so the 1-minute
    # segment guard, the assigned-category check, period locks and the shift's
    # single history hold here too. Dark unless clock rules are available for
    # the company (ClockRules.available?). Idempotent on the action key: the
    # same key and request answers the saved switch again; the key with another
    # request is refused. The row names the tablet and session, never a user.
    # "Worked during lunch? Tell your manager" (W-B safety valve): the worker
    # in this kiosk session files the same append-only report as the phone,
    # on one of their own unpaid lunches from the last KIOSK_LOOKBACK (the
    # post-lunch screen or the next PIN entry). Never changes the break or
    # the review; one report per lunch, and a retry replays it.
    def report_worked_meal!(company_id:, device_id:, device_token:, session_token:, action_key:, break_id:)
      key = normalize_action_key!(action_key)
      requested_break_id = parse_positive_id!(break_id, code: "invalid_break_id", message: "Choose the lunch you worked through.")

      with_fenced_kiosk_punch_locks(
        company_id: company_id, device_id: device_id, device_token: device_token, session_token: session_token
      ) do |locked_company, activation, device, session, _site, _employee, subject, _assignment, _recheck, _verified_at|
        recent = TimekeepingBreak.where(company_id: locked_company.id, clock_subject_id: subject.id, id: requested_break_id)
          .where(ended_at: (Time.current - WorkedDuringMeal::KIOSK_LOOKBACK)..).exists?
        replay = TimekeepingShiftException.exists?(company_id: locked_company.id, clock_subject_id: subject.id, client_action_key: key)
        unless recent || replay
          raise ConflictError.new("break_not_reportable_here",
            "That lunch is too old to report at the time clock. Ask your manager to mark it paid.")
        end

        outcome = WorkedDuringMeal.file!(
          company: locked_company, activation: activation, subject: subject, break_id: requested_break_id,
          action_key: key, note: nil, error_class: ConflictError,
          channel: { capture_channel: "kiosk", kiosk_device: device, kiosk_session: session }
        )
        unless outcome.replayed
          audit_kiosk_event!(
            company: locked_company, device: device, action: "timekeeping_shift#worked_during_lunch_reported",
            record_type: "TimekeepingShiftException", record_id: outcome.exception.id,
            metadata: { shift_id: outcome.exception.shift_id, break_id: requested_break_id, action_key: key, capture_channel: "kiosk",
                        kiosk_device_id: device.id }
          )
        end
        Result.new(
          status_code: outcome.replayed ? 200 : 201,
          payload: { "lunch_report" => WorkedDuringMeal.serialize(outcome.exception) },
          replayed: outcome.replayed
        )
      end
    end

    def switch_work_category!(company_id:, device_id:, device_token:, session_token:, action_key:, shift_id:, work_category_id:)
      key = normalize_action_key!(action_key)
      requested_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      requested_category = work_category_id.to_s.strip

      with_fenced_kiosk_punch_locks(
        company_id: company_id, device_id: device_id, device_token: device_token, session_token: session_token
      ) do |locked_company, _activation, device, session, site, employee, subject, assignment, recheck, _verified_at|
        unless Timekeeping::ClockRules.available?(locked_company)
          raise NotFoundError.new("work_switch_unavailable", "Switching work isn't available on this time clock.")
        end

        fingerprint = build_fingerprint(
          action_type: "switch_work_category", company_id: locked_company.id, clock_subject_id: subject.id,
          kiosk_device_id: device.id, site_id: site.id, shift_id: requested_shift_id,
          extra: { work_category_id: requested_category }
        )
        existing = TimekeepingWorkCategorySwitch.find_by(company_id: locked_company.id, clock_subject_id: subject.id,
          client_action_key: key)
        if existing
          unless existing.capture_channel == "kiosk" &&
              ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("clock_action_key_reused", "This action key was already used for a different clock action.")
          end

          next Result.new(status_code: 201, payload: kiosk_switch_payload(locked_company, existing, assignment), replayed: true)
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).active.lock("FOR UPDATE").first
        raise ConflictError.new("not_clocked_in", "You are not currently clocked in.") unless shift
        raise ConflictError.new("shift_mismatch", "Your active shift changed. Refresh and try again.") if shift.id != requested_shift_id

        switched_at = recheck.call(capture_punch_at!(employee, shift: shift))
        # The fence already holds Phone clock open, so Off here means clock
        # rules closed meanwhile. Say the switch is unavailable, never
        # module_switched_off: the tablet reads that as a shutdown and unpairs.
        row = begin
          Timekeeping::CategorySwitches.record!(
            company: locked_company, subject: subject, shift: shift, employee: employee, work_category_id: requested_category,
            at: switched_at, channel: "kiosk", actor: nil, key: key, fingerprint: fingerprint, errors: self.class,
            kiosk_device: device, kiosk_session: session
          )
        rescue ModuleSwitch::Off
          raise NotFoundError.new("work_switch_unavailable", "Switching work isn't available on this time clock.")
        end
        Result.new(status_code: 201, payload: kiosk_switch_payload(locked_company, row, assignment), replayed: false)
      end
    end

    # "I stopped earlier" on the shared tablet (AP-2b): the signed-in worker
    # closes their open shift at the earlier time they actually stopped, and
    # an open break at the time it actually ended, through the same
    # EarlierClockOut rules the phone's missed clock-out recovery uses.
    #
    # Lock order: company and the kiosk switch, the tablet, the clock subject
    # (FOR UPDATE) and the session, then the shift FOR UPDATE. Period locks,
    # the ownership fence and the future are checked on the stated times.
    # Idempotent on the action key: the same key and request answers the
    # saved result again; the key with another request is refused (409).
    #
    # Never auto-approved: the clock-out is a kiosk punch at the stated time,
    # with a stale_shift_review (worker answer stopped_earlier) that sends the
    # shift to a supervisor. The punch, clock action, review and audit row all
    # name the tablet and session, the stated times and when they were
    # entered. No recovery event: that table requires a signed-in user, and a
    # tablet has none. Undo is never offered for it.
    def stopped_earlier!(company_id:, device_id:, device_token:, session_token:, action_key:, shift_id:, clocked_out_at:,
                         break_id: nil, break_ended_at: nil, fully_relieved: nil)
      key = normalize_action_key!(action_key)
      requested_shift_id = parse_positive_id!(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      stated_out_at = parse_kiosk_instant!(clocked_out_at, code: "invalid_clock_out_time",
        message: "Supply the time you stopped working.")
      requested_break_id = normalize_optional_positive_id!(break_id, code: "invalid_break_id", message: "Supply a valid break ID.")
      stated_break_end = break_ended_at.nil? ? nil : parse_kiosk_instant!(break_ended_at, code: "invalid_break_time",
        message: "Supply the time your break ended.")
      requested_relief = normalize_optional_boolean!(fully_relieved, code: "invalid_break_relief",
        message: "Supply true or false for fully_relieved.")

      with_fenced_kiosk_punch_locks(
        company_id: company_id, device_id: device_id, device_token: device_token, session_token: session_token
      ) do |locked_company, activation, device, session, site, employee, subject, _assignment, recheck, _verified_at|
        stated = { clocked_out_at: stated_out_at.iso8601(6) }
        stated[:break_id] = requested_break_id if requested_break_id
        stated[:break_ended_at] = stated_break_end.iso8601(6) if stated_break_end
        stated[:fully_relieved] = requested_relief unless requested_relief.nil?
        fingerprint = build_fingerprint(
          action_type: "clock_out", company_id: locked_company.id, clock_subject_id: subject.id,
          kiosk_device_id: device.id, site_id: site.id, shift_id: requested_shift_id,
          extra: { stopped_earlier: stated }
        )
        if (replayed = replay_or_conflict!(locked_company, subject, key, "clock_out", fingerprint))
          next replayed
        end

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active.lock("FOR UPDATE").first
        reported_at = recheck.call(capture_punch_at!(employee, kind: :close, shift: shift))
        [ stated_out_at, stated_break_end ].compact.each do |instant|
          refuse_fenced_punch!(employee, instant, kind: :close, shift: shift)
        end
        if shift
          Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: shift.clock_in_work_date,
            to: [ shift.clock_in_work_date, PayrollBusinessClock.date_for(stated_out_at) ].max, error_class: ConflictError)
        end
        if stated_out_at > reported_at
          raise ValidationError.new("future_recovery_time", "The time you stopped can't be in the future.")
        end
        if stated_break_end && stated_break_end > reported_at
          raise ValidationError.new("future_recovery_time", "The time your break ended can't be in the future.")
        end

        reject = lambda do |code, message, details = nil|
          record_rejected_outcome!(
            action_type: "clock_out", code: code, message: message,
            details: details || worker_state_details(locked_company, shift, reported_at),
            company: locked_company, subject: subject, employee: employee, device: device, session: session,
            action_key: key, fingerprint: fingerprint
          )
        end
        next reject.call("not_clocked_in", "You are not currently clocked in.") unless shift
        next reject.call("shift_mismatch", "Your active shift changed. Refresh and try again.") if shift.id != requested_shift_id

        policy = PolicySettings.for(locked_company)
        plan = EarlierClockOut.plan(
          shift: shift, clocked_out_at: stated_out_at, active_break_id: requested_break_id,
          active_break_ended_at: stated_break_end, active_break_fully_relieved: requested_relief, policy: policy
        )
        if plan.is_a?(EarlierClockOut::Rejection)
          raise ValidationError.new(plan.code, plan.message) if plan.invalid_request

          details = worker_state_details(locked_company, shift, reported_at)
          details["conflicting_shift"] = serialize_shift(plan.conflicting_shift) if plan.conflicting_shift
          next reject.call(plan.code, plan.message, details)
        end
        # The tablet asks the meal question before saving, as a live break end
        # does, only when the company asks it (meal_relief_question).
        brk = plan.active_break
        if MealReliefPolicy.asks?(policy) && brk&.unpaid_meal? && !plan.break_rule[:long] && requested_relief.nil? &&
            (stated_break_end.to_r - brk.started_at.to_r) >= brk.minimum_unpaid_meal_seconds
          raise ValidationError.new(
            "meal_relief_required",
            "Answer whether you did any work on your break.",
            details: { "active_break" => serialize_active_break(brk, at: reported_at, policy: policy) }
          )
        end

        stale_check = StaleShiftCheck.call(shift: shift, at: stated_out_at, policy: policy)
        review_channel = kiosk_review_channel(device, session)
        reviews = EarlierClockOut.apply!(
          plan,
          break_end_key: key,
          review_key: derived_child_action_key(key, "long_break_review"),
          capture_channel: "kiosk",
          review_channel: review_channel,
          recorded_at: reported_at
        )
        reviews << record_stopped_earlier_review!(
          shift: shift, employee: employee, brk: brk, check: stale_check, stated_out_at: stated_out_at,
          reported_at: reported_at, action_key: key, channel: review_channel
        )

        stopped = {
          "clocked_out_at" => format_instant(stated_out_at, shift.timezone),
          "reported_at" => format_instant(reported_at, shift.timezone)
        }
        if brk
          stopped["break"] = serialize_kiosk_break(brk)
          stopped["break_ended_at"] = format_instant(stated_break_end, shift.timezone)
        end
        result = record_kiosk_clock_evidence!(
          action_type: "clock_out",
          response_status: 200,
          company: locked_company,
          activation: activation,
          subject: subject,
          employee: employee,
          shift: shift,
          device: device,
          session: session,
          site: site,
          occurred_at: stated_out_at,
          calendar: resolve_calendar(locked_company.id, stated_out_at),
          action_key: key,
          fingerprint: fingerprint,
          existing_punches: nil,
          auto_approve: false,
          extra_punch_metadata: { "stopped_earlier" => true, "reported_at" => reported_at.iso8601(6) },
          extra_payload: {
            "action" => "stopped_earlier",
            "stopped_earlier" => stopped,
            "undo_available" => false,
            "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
          },
          extra_audit_metadata: {
            stopped_earlier: true,
            stated_clock_out_at: stated_out_at.iso8601(6),
            reported_at: reported_at.iso8601(6),
            active_break_id: brk&.id,
            stated_break_ended_at: stated_break_end&.iso8601(6),
            fully_relieved: brk ? brk.fully_relieved : nil,
            auto_approved: false,
            review_exception_ids: reviews.map(&:id)
          }.compact
        )
        result
      end
    end

    # Breaks mirror PhoneClock#start_break! and #end_break! inside the punch
    # lock order, with the replay check after full revalidation (spec 8.6).
    # A break started on a stale shift with no answer starts anyway and
    # writes a stale_shift_review naming the new break.
    def start_break!(company_id:, device_id:, device_token:, session_token:, action_key:, break_type: nil, shift_id: nil,
                     shift_check: nil, commit_grant: nil, attended: true, queued_ms: nil, company_break_type_id: nil)
      key = normalize_action_key!(action_key)
      queued = normalize_queued_ms!(queued_ms)
      requested_type_id = if company_break_type_id.nil? || company_break_type_id == ""
        nil
      else
        normalize_optional_positive_id!(company_break_type_id, code: "invalid_break_type", message: "Choose a break this time clock offers.")
      end
      normalized_type = requested_type_id && (break_type.nil? || break_type == "") ? nil : normalize_kiosk_break_type!(break_type)
      requested_shift_id = normalize_optional_positive_id!(
        shift_id,
        code: "invalid_shift_id",
        message: "Supply a valid shift ID."
      )
      # A forgotten clock-out is a clock-out, never a break start.
      normalized_shift_check = normalize_optional_choice!(
        shift_check, %w[still_working],
        code: "invalid_shift_check",
        message: "Supply still_working for shift_check, or leave it out."
      )

      with_fenced_kiosk_delivery_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token,
        commit_grant: commit_grant,
        attended: attended,
        queued_ms: queued
      ) do |locked_company, activation, device, session, site, employee, subject, _assignment, recheck, delivery|
        fingerprint = build_fingerprint(
          action_type: "break_start",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          kiosk_device_id: device.id,
          site_id: site.id,
          shift_id: requested_shift_id,
          extra: { break_type: normalized_type, shift_check: normalized_shift_check, company_break_type_id: requested_type_id }.compact
        )

        if (replayed = replay_or_conflict!(locked_company, subject, key, "break_start", fingerprint))
          next replayed
        end
        begin_delivery!(delivery, locked_company: locked_company, device: device, subject: subject, action_key: key,
          kind: "break_start")

        start = BreakTypes.resolve_start!(
          company: locked_company, break_type: normalized_type, company_break_type_id: requested_type_id,
          policy: PolicySettings.for(locked_company), error_class: ValidationError
        )

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active
          .lock("FOR UPDATE")
          .first
        occurred_at = delivery.record!(recheck.call(capture_punch_at!(employee, shift: shift)))
        refuse_fenced_punch!(employee, occurred_at, kind: :open, shift: shift)
        reject = lambda do |code, message|
          record_rejected_outcome!(
            action_type: "break_start",
            code: code,
            message: message,
            details: worker_state_details(locked_company, shift, occurred_at),
            company: locked_company,
            subject: subject,
            employee: employee,
            device: device,
            session: session,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        next reject.call("not_clocked_in", "You are not currently clocked in.") unless shift
        next reject.call("already_on_break", "You are already on a break.") if shift.on_break?
        if requested_shift_id && shift.id != requested_shift_id
          next reject.call("shift_mismatch", "Your active shift changed. Refresh and try again.")
        end
        if occurred_at < shift.clocked_in_at
          next reject.call("invalid_break_time", "Break start time cannot be earlier than clock-in time.")
        end
        if shift.breaks.where(company_id: locked_company.id).overlapping_interval(occurred_at, nil).exists?
          next reject.call("overlapping_break", "This break overlaps an existing break on this shift.")
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        policy = PolicySettings.for(locked_company)
        stale_check = StaleShiftCheck.call(shift: shift, at: occurred_at, policy: policy)
        shift.update!(status: "on_break")
        brk = TimekeepingBreak.create!(
          company: locked_company,
          clock_subject: subject,
          employee: employee,
          shift: shift,
          module_switch: activation,
          actor_user: nil,
          employee_account_link: nil,
          kiosk_device: device,
          kiosk_session: session,
          break_type: start.break_type,
          minimum_unpaid_meal_seconds: start.minimum_unpaid_meal_seconds,
          company_break_type_id: start.company_break_type_id,
          break_type_label: start.label,
          capture_channel: "kiosk",
          status: "active",
          started_at: occurred_at,
          start_work_date: calendar[:work_date],
          workweek_started_on: calendar[:workweek_started_on],
          timezone: calendar[:timezone],
          fully_relieved: nil,
          paid: true,
          qualifying_unpaid_meal: false,
          start_action_key: key,
          metadata: { "site_id" => site.id, "site_name" => site.name, "kiosk_device_name" => device.name }
        )
        reviews = [
          record_automatic_stale_review!(
            shift: shift,
            employee: employee,
            action_kind: "break_start",
            brk: brk,
            clock_out: false,
            check: stale_check,
            shift_check: normalized_shift_check,
            recorded_at: occurred_at,
            action_key: key,
            channel: kiosk_review_channel(device, session)
          ),
          record_late_delivery_review!(delivery, shift: shift, employee: employee, brk: brk, device: device, session: session,
            policy: policy)
        ].compact

        payload = {
          "action" => "break_start",
          "action_key" => key,
          "saved" => true,
          "status" => shift.status,
          "timezone" => shift.timezone,
          "site" => { "id" => site.id.to_s, "name" => site.name },
          "break" => serialize_kiosk_break(brk),
          "shift" => serialize_shift(shift),
          "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
        }
        record_kiosk_break_action!(
          action_type: "break_start",
          response_status: 201,
          company: locked_company,
          subject: subject,
          employee: employee,
          shift: shift,
          device: device,
          session: session,
          site: site,
          action_key: key,
          fingerprint: fingerprint,
          payload: payload,
          audit_metadata: {
            break_id: brk.id,
            break_type: brk.break_type,
            shift_check: normalized_shift_check,
            review_exception_ids: reviews.map(&:id),
            work_date: brk.start_work_date.iso8601
          }.merge(delivery_audit_metadata(delivery))
        )
      end
    end

    # The employee behind a live worker session on a current paired device,
    # for side features that never touch clock state (the cutoff notice,
    # #879). Read only: takes no worker or session row lock.
    def verified_session_employee(company_id:, device_id:, device_token:, session_token:)
      device_digest = KioskPinVerifier.digest_token(device_token)
      session_digest = KioskPinVerifier.digest_token(session_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless device_digest
      raise UnauthorizedError.new("kiosk_session_unauthorized", "No active worker session.") unless session_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company, activation: activation, device_id: device_id, token_digest: device_digest, lock_mode: "FOR SHARE"
        )
        session = TimekeepingKioskSession.where(company_id: locked_company.id, kiosk_device_id: device.id, session_token_digest: session_digest).first
        unless session&.active? && session.module_switch_id == activation.id
          raise UnauthorizedError.new("kiosk_session_unauthorized", "Your kiosk session is no longer active. Sign in again.")
        end

        assert_worker_session_current!(device, session, Time.current)
        [ locked_company, session.employee ]
      end
    end

    # Ends a break, and with clock_out: true also clocks out at the same
    # recorded time, in one transaction (Go home). Every refusal is decided
    # before the first write, so a refused request saves only its stored
    # rejection [R2-NB4]. The long-break rule (spec 8.11) runs here: a break
    # over its limit saves paid with a long_break_review whatever the worker
    # answered.
    def end_break!(company_id:, device_id:, device_token:, session_token:, action_key:, shift_id: nil, break_id: nil,
                   fully_relieved: nil, clock_out: nil, break_check: nil, shift_check: nil,
                   commit_grant: nil, attended: true, queued_ms: nil)
      key = normalize_action_key!(action_key)
      queued = normalize_queued_ms!(queued_ms)
      requested_shift_id = normalize_optional_positive_id!(
        shift_id,
        code: "invalid_shift_id",
        message: "Supply a valid shift ID."
      )
      requested_break_id = normalize_optional_positive_id!(
        break_id,
        code: "invalid_break_id",
        message: "Supply a valid break ID."
      )
      requested_relief = normalize_optional_boolean!(
        fully_relieved,
        code: "invalid_break_relief",
        message: "Supply true or false for fully_relieved."
      )
      clock_out_requested = normalize_clock_out!(clock_out)
      normalized_break_check = normalize_optional_choice!(
        break_check, BREAK_CHECKS,
        code: "invalid_break_check",
        message: "Supply still_on_break or forgot_break_end for break_check."
      )
      normalized_shift_check = normalize_optional_choice!(
        shift_check, SHIFT_CHECKS,
        code: "invalid_shift_check",
        message: "Supply still_working or forgot_clock_out for shift_check."
      )
      forgot_clock_out = normalized_shift_check == "forgot_clock_out"
      if forgot_clock_out && !clock_out_requested
        raise ValidationError.new("invalid_shift_check", "A forgotten clock-out also clocks out: send clock_out: true.")
      end

      with_fenced_kiosk_delivery_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token,
        commit_grant: commit_grant,
        attended: attended,
        queued_ms: queued
      ) do |locked_company, activation, device, session, site, employee, subject, _assignment, recheck, delivery|
        extra = { break_id: requested_break_id }
        extra[:fully_relieved] = requested_relief unless requested_relief.nil?
        extra[:clock_out] = true if clock_out_requested
        extra[:break_check] = normalized_break_check if normalized_break_check
        extra[:shift_check] = normalized_shift_check if normalized_shift_check
        fingerprint = build_fingerprint(
          action_type: "break_end",
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          kiosk_device_id: device.id,
          site_id: site.id,
          shift_id: requested_shift_id,
          extra: extra
        )

        # (1) Replay, after full revalidation.
        if (replayed = replay_or_conflict!(locked_company, subject, key, "break_end", fingerprint))
          next replayed
        end
        begin_delivery!(delivery, locked_company: locked_company, device: device, subject: subject, action_key: key,
          kind: clock_out_requested ? "break_end_clock_out" : "break_end")

        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .active
          .lock("FOR UPDATE")
          .first
        occurred_at = delivery.record!(recheck.call(capture_punch_at!(employee, kind: :close, shift: shift)))
        refuse_fenced_punch!(employee, occurred_at, kind: :close, shift: shift)
        reject = lambda do |code, message, details = nil|
          record_rejected_outcome!(
            action_type: "break_end",
            code: code,
            message: message,
            details: details || worker_state_details(locked_company, shift, occurred_at),
            company: locked_company,
            subject: subject,
            employee: employee,
            device: device,
            session: session,
            action_key: key,
            fingerprint: fingerprint
          )
        end

        # (2) The break checks.
        next reject.call("not_clocked_in", "You are not currently clocked in.") unless shift
        next reject.call("not_on_break", "You are not currently on a break.") unless shift.on_break?
        if requested_shift_id && shift.id != requested_shift_id
          next reject.call("shift_mismatch", "Your active shift changed. Refresh and try again.")
        end
        brk = shift.breaks.where(company_id: locked_company.id).active.lock("FOR UPDATE").first
        next reject.call("not_on_break", "You are not currently on a break.") unless brk
        if requested_break_id && brk.id != requested_break_id
          next reject.call("break_mismatch", "Your active break changed. Refresh and try again.")
        end
        if occurred_at < brk.started_at
          next reject.call("invalid_break_time", "Break end time cannot be earlier than break start time.")
        end
        if shift.breaks.where(company_id: locked_company.id).where.not(id: brk.id)
            .overlapping_interval(brk.started_at, occurred_at).exists?
          next reject.call("overlapping_break", "This break overlaps an existing break on this shift.")
        end
        if brk.on_duty_meal? && requested_relief == true
          raise ValidationError.new("invalid_break_relief", "An on-duty meal cannot be marked as fully relieved of duty.")
        end

        # The company's policy, read once for this break end (p1.08 B5).
        policy = PolicySettings.for(locked_company)
        rule = LongBreakRule.apply(
          break_type: brk.break_type,
          started_at: brk.started_at,
          ended_at: occurred_at,
          requested_relief: requested_relief,
          worker_answer: normalized_break_check,
          policy: policy,
          break_id: brk.id
        )
        # A forgotten clock-out ends the break at the report time, not the
        # real one, so the meal is evaluated as unknown: paid, never asked,
        # and never given the company's no-question default.
        meal_relief = MealReliefPolicy.resolve(
          policy: policy, break_type: brk.break_type, started_at: brk.started_at, ended_at: occurred_at,
          requested_relief: requested_relief, rule: rule, minimum_unpaid_meal_seconds: brk.minimum_unpaid_meal_seconds,
          allow_default: !forgot_clock_out
        )
        relief = forgot_clock_out ? nil : meal_relief.fully_relieved
        if MealReliefPolicy.asks?(policy) && brk.unpaid_meal? && !rule[:long] && !forgot_clock_out && requested_relief.nil? &&
            (occurred_at.to_r - brk.started_at.to_r) >= brk.minimum_unpaid_meal_seconds
          raise ValidationError.new(
            "meal_relief_required",
            "Answer whether you did any work on your break.",
            details: { "active_break" => serialize_active_break(brk, at: occurred_at, policy: policy) }
          )
        end

        # (3) Every clock-out check, against the shift as it will be once the
        # break ends at the recorded time.
        if clock_out_requested
          if occurred_at < shift.clocked_in_at
            next reject.call("invalid_clock_out_time", "Clock-out time cannot be earlier than clock-in time.")
          end
          overlapping = subject.shifts.where(company_id: locked_company.id)
            .where.not(id: shift.id)
            .overlapping_raw_or_effective_interval(shift.clocked_in_at, occurred_at)
            .includes(:punches)
            .order(:id)
            .first
          if overlapping
            next reject.call(
              "overlapping_shift",
              "This clock-out overlaps an existing shift.",
              worker_state_details(locked_company, shift, occurred_at).merge("conflicting_shift" => serialize_shift(overlapping))
            )
          end
        end

        calendar = resolve_calendar(locked_company.id, occurred_at)
        stale_check = StaleShiftCheck.call(shift: shift, at: occurred_at, policy: policy)
        comp = TimekeepingBreak.evaluate_compensation(
          minimum_unpaid_meal_seconds: brk.minimum_unpaid_meal_seconds,
          break_type: brk.break_type,
          started_at: brk.started_at,
          ended_at: occurred_at,
          fully_relieved: relief
        )
        brk.update!(
          status: "completed",
          ended_at: occurred_at,
          end_work_date: calendar[:work_date],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
          end_action_key: key,
          end_capture_channel: "kiosk",
          **(forgot_clock_out ? {} : meal_relief.attributes)
        )
        completed_breaks = shift.breaks.where(company_id: locked_company.id).completed.chronological.to_a
        totals = PolicyEvaluator.break_totals(completed_breaks)
        shift.update!(
          status: "working",
          paid_break_seconds: totals.fetch("paid_break_seconds"),
          unpaid_break_seconds: totals.fetch("unpaid_break_seconds")
        )

        review_channel = kiosk_review_channel(device, session)
        reviews = []
        if rule[:long]
          reviews << LongBreakRule.record_review!(
            brk: brk,
            exception: rule[:exception],
            recorded_at: occurred_at,
            client_action_key: derived_child_action_key(key, "long_break_review"),
            channel: review_channel
          )
        end

        # Recorded before the clock-out, as clock_out! does, so auto-approval
        # at the clock-out sees a stale or late-delivery review and holds the shift.
        stale_review = record_automatic_stale_review!(
          shift: shift,
          employee: employee,
          action_kind: clock_out_requested ? "break_end_clock_out" : "break_end",
          brk: brk,
          clock_out: clock_out_requested == true,
          check: stale_check,
          shift_check: normalized_shift_check,
          recorded_at: occurred_at,
          action_key: key,
          channel: review_channel
        )
        reviews << stale_review if stale_review
        late_review = record_late_delivery_review!(delivery, shift: shift, employee: employee, brk: brk, device: device,
          session: session, policy: policy)
        reviews << late_review if late_review

        clock_out_payload = nil
        if clock_out_requested
          computed = PolicyEvaluator.worked_seconds_for(
            clocked_in_at: shift.clocked_in_at,
            clocked_out_at: occurred_at,
            breaks: completed_breaks
          )
          shift.update!(
            status: "completed",
            clocked_out_at: occurred_at,
            clock_out_work_date: calendar[:work_date],
            worked_seconds: computed[:worked_seconds],
            paid_break_seconds: computed[:paid_break_seconds],
            unpaid_break_seconds: computed[:unpaid_break_seconds]
          )
          child_key = derived_child_action_key(key, "clock_out")
          clock_out_payload = record_kiosk_clock_evidence!(
            action_type: "clock_out",
            response_status: 200,
            company: locked_company,
            activation: activation,
            subject: subject,
            employee: employee,
            shift: shift,
            device: device,
            session: session,
            site: site,
            occurred_at: occurred_at,
            calendar: calendar,
            action_key: child_key,
            fingerprint: Digest::SHA256.hexdigest("#{fingerprint}/clock_out"),
            existing_punches: nil
          ).payload
        end

        payload = {
          "action" => clock_out_requested ? "break_end_clock_out" : "break_end",
          "action_key" => key,
          "saved" => true,
          "status" => shift.status,
          "timezone" => shift.timezone,
          "site" => { "id" => site.id.to_s, "name" => site.name },
          "break" => serialize_kiosk_break(brk),
          "shift" => clock_out_payload ? clock_out_payload["shift"] : serialize_shift(shift),
          "review_exceptions" => reviews.map { |exception| ReviewExceptions.serialize_reference(exception) }
        }
        if clock_out_payload
          payload["punch"] = clock_out_payload["punch"]
          # An automatic approval ended the Undo window (record_kiosk_clock_evidence!).
          # Saved with the action, so a replay says so too.
          payload["undo_available"] = clock_out_payload["undo_available"] if clock_out_payload.key?("undo_available")
        end
        result = record_kiosk_break_action!(
          action_type: "break_end",
          response_status: 200,
          company: locked_company,
          subject: subject,
          employee: employee,
          shift: shift,
          device: device,
          session: session,
          site: site,
          action_key: key,
          fingerprint: fingerprint,
          payload: payload,
          audit_metadata: {
            break_id: brk.id,
            break_type: brk.break_type,
            duration_seconds: comp[:duration_seconds],
            fully_relieved: comp[:fully_relieved],
            paid: comp[:paid],
            qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
            clock_out: clock_out_requested == true,
            break_check: normalized_break_check,
            shift_check: normalized_shift_check,
            review_exception_ids: reviews.map(&:id),
            work_date: brk.end_work_date.iso8601
          }.merge(delivery_audit_metadata(delivery))
        )
        next result unless forgot_clock_out && !delivery.grant?

        with_next_session(result, replace_session_for_new_shift!(locked_company, device, session, site))
      end
    end

    # --- Delivery (spec 8.10) ---

    # The countdown started. Writes no timecard row. Idempotent on the
    # device and key; a repeat must name the same kind, session and worker.
    def record_action_intent!(company_id:, device_id:, device_token:, session_token:, action_key:, kind:, elapsed_ms:)
      key = normalize_action_key!(action_key)
      action_kind = normalize_action_kind!(kind)
      elapsed = normalize_ms!(elapsed_ms, max: KioskDelivery::MAX_ELAPSED_MS, code: "invalid_elapsed_ms",
        message: "Supply elapsed_ms as a whole number of milliseconds.")

      with_kiosk_notice_session(company_id: company_id, device_id: device_id, device_token: device_token,
        session_token: session_token, commit_grant: nil) do |locked_company, device, session, now|
        unless session.usable?(now)
          raise UnauthorizedError.new("kiosk_session_expired", "Your kiosk session expired. Sign in again.")
        end

        existing = lock_intent(locked_company, device, key)
        if existing
          assert_intent_matches!(existing, kind: action_kind, session: session, clock_subject_id: session.clock_subject_id)
          next({})
        end

        trusted = elapsed <= KioskDelivery::TRUSTED_ELAPSED_MS
        insert_intent!(
          {
            company_id: locked_company.id,
            kiosk_device_id: device.id,
            kiosk_session_id: session.id,
            clock_subject_id: session.clock_subject_id,
            employee_id: session.employee_id,
            action_key: key,
            action_kind: action_kind,
            created_by: "notice",
            elapsed_ms: elapsed,
            received_at: now,
            commit_due_at: trusted ? now + KioskDelivery::COUNTDOWN : now,
            timing_trusted: trusted,
            grant_expires_at: grant_expires_at_for(session)
          },
          match: { kind: action_kind, session: session }
        )
        {}
      end
    end

    # Cancel, or the screen slept or closed during the count. Changes only an
    # intent with no outcome yet, of this session.
    def cancel_action_intent!(company_id:, device_id:, device_token:, session_token:, commit_grant:, action_key:, reason:)
      key = normalize_action_key!(action_key)
      unless reason.is_a?(String) && TimekeepingKioskActionIntent::CANCEL_REASONS.include?(reason)
        raise ValidationError.new("invalid_cancel_reason", "Supply canceled, slept or closed_mid_count for reason.")
      end

      with_kiosk_notice_session(company_id: company_id, device_id: device_id, device_token: device_token,
        session_token: session_token, commit_grant: commit_grant) do |locked_company, device, session, now|
        intent = lock_intent(locked_company, device, key)
        raise intent_not_found_error unless intent && intent.kiosk_session_id == session.id

        if intent.outcome.nil?
          intent.update!(outcome: reason == "canceled" ? "canceled" : "dropped", outcome_reason: reason, outcome_at: now)
        end
        {}
      end
    end

    # The tablet gave up. While the grant is live a retry may still be in
    # flight, so nothing changes and the sweep decides later [R4-B1d]. The
    # session row is locked before the intent, as a punch locks them, so a
    # late retry and this report can't both win.
    def report_action_failed!(company_id:, device_id:, device_token:, session_token:, commit_grant:, action_key:, kind:, queued_ms:)
      key = normalize_action_key!(action_key)
      action_kind = normalize_action_kind!(kind)
      queued = normalize_queued_ms!(queued_ms)

      with_kiosk_notice_session(company_id: company_id, device_id: device_id, device_token: device_token,
        session_token: session_token, commit_grant: commit_grant) do |locked_company, device, session, now|
        next({ "state" => "grant_live" }) if now < grant_expires_at_for(session)

        intent = lock_intent(locked_company, device, key)
        if intent
          raise intent_not_found_error unless intent.kiosk_session_id == session.id

          assert_intent_matches!(intent, kind: action_kind, session: session, clock_subject_id: session.clock_subject_id)
          intent.update!(outcome: "unresolved", outcome_reason: "tablet_gave_up", outcome_at: now) if intent.outcome.nil?
        else
          insert_intent!(
            {
              company_id: locked_company.id,
              kiosk_device_id: device.id,
              kiosk_session_id: session.id,
              clock_subject_id: session.clock_subject_id,
              employee_id: session.employee_id,
              action_key: key,
              action_kind: action_kind,
              created_by: "failure_report",
              received_at: now,
              commit_due_at: [ session.started_at, now - Rational(queued, 1000) ].max,
              timing_trusted: false,
              grant_expires_at: grant_expires_at_for(session),
              outcome: "unresolved",
              outcome_reason: "tablet_gave_up",
              outcome_at: now
            },
            match: { kind: action_kind, session: session }
          )
        end
        {}
      end
    end

    # "I'm going home now" after a clock-in that didn't save (spec 8.10).
    # Recomputes the worker's notice under the punch locks, saves the report
    # and ends the session. A repeat with the same key replays, even though
    # the first one ended the session.
    def report_leaving!(company_id:, device_id:, device_token:, session_token:, action_key:)
      key = normalize_action_key!(action_key)
      # A replay still needs the worker's own session token, so a request that
      # carries only the device token can't read a report back.
      unless KioskPinVerifier.digest_token(session_token)
        raise UnauthorizedError.new("kiosk_session_unauthorized", "Sign in with your worker code and PIN first.")
      end

      if (replayed = replay_leaving_report(company_id: company_id, device_id: device_id, device_token: device_token, action_key: key))
        return replayed
      end

      with_fenced_kiosk_punch_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token
      ) do |locked_company, _activation, device, session, _site, employee, subject, _assignment, _recheck, now|
        existing = TimekeepingKioskLeavingReport.find_by(company_id: locked_company.id, kiosk_device_id: device.id, action_key: key)
        next leaving_report_result(existing, replayed: true) if existing

        active_shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).active.exists?
        problem = KioskDelivery.last_action_problem(company_id: locked_company.id, clock_subject_id: subject.id, now: now,
          clocked_out: !active_shift, current_session_id: session.id)
        unless problem && problem[:state] == "not_saved" && problem[:intent].action_kind == "clock_in" && problem[:can_report_leaving]
          raise ConflictError.new("leaving_report_not_allowed", "There's no lost clock-in to report leaving for.")
        end

        intent = problem[:intent]
        report = TimekeepingKioskLeavingReport.create!(
          company: locked_company,
          kiosk_device: device,
          kiosk_session: session,
          clock_subject: subject,
          employee: employee,
          intent: intent,
          action_key: key,
          reported_at: now
        )
        session.update!(status: "ended", session_token_digest: nil, ended_at: now, ended_reason: "worker_done")

        audit_kiosk_event!(
          company: locked_company,
          device: device,
          action: "timekeeping_kiosk#leaving_report",
          record_type: "TimekeepingKioskLeavingReport",
          record_id: report.id,
          metadata: {
            intent_id: intent.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            kiosk_device_id: device.id,
            kiosk_session_id: session.id,
            lost_clock_in_at: intent.commit_due_at.iso8601,
            reported_at: now.iso8601
          }
        )
        leaving_report_result(report, replayed: false)
      end
    end

    # Immediate durable worker undo for a just-saved kiosk punch.
    # Saves happen at tap time so a dropped network or closed tab never loses a
    # punch; tapping Undo within UNDO_WINDOW_SECONDS reverses the latest punch
    # on this worker's active kiosk session, marks the reversed evidence cleanly
    # in the database, audits the undo, and returns the restored worker state.
    def undo_action!(company_id:, device_id:, device_token:, session_token:, action_key:)
      original_key = normalize_action_key!(action_key)

      with_fenced_kiosk_punch_locks(
        company_id: company_id,
        device_id: device_id,
        device_token: device_token,
        session_token: session_token
      ) do |locked_company, _activation, device, session, site, employee, subject, assignment, recheck|
        original_action = TimekeepingClockAction.find_by(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          action_key: original_key,
          capture_channel: "kiosk",
          outcome_kind: "succeeded"
        )
        unless original_action &&
            original_action.kiosk_device_id == device.id &&
            original_action.kiosk_session_id == session.id &&
            %w[clock_in clock_out break_start break_end].include?(original_action.action_type) &&
            original_action.shift_id.present?
          raise NotFoundError.new("action_not_found", "That punch could not be found to undo.")
        end

        original_kind = original_action.outcome_payload["action"].presence || original_action.action_type
        # "I stopped earlier" waits for a supervisor; the worker can't take it back.
        if original_action.outcome_payload.key?("stopped_earlier")
          raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
        end
        shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
          .lock("FOR UPDATE")
          .find_by(id: original_action.shift_id)
        raise NotFoundError.new("action_not_found", "That punch could not be found to undo.") unless shift

        target_break = if %w[break_start break_end break_end_clock_out].include?(original_kind)
          break_id = original_action.outcome_payload.dig("break", "id")
          scope = shift.breaks.where(company_id: locked_company.id).lock("FOR UPDATE")
          if break_id.present?
            scope.find_by(id: break_id)
          elsif original_kind == "break_start"
            scope.find_by(start_action_key: original_key)
          else
            scope.find_by(end_action_key: original_key)
          end
        end

        # Undo rewrites the original shift, so its own work dates must still
        # be ones the native writer owns.
        now = recheck.call(capture_punch_at!(employee, shift: shift))
        calendar = resolve_calendar(locked_company.id, now)
        policy = PolicySettings.for(locked_company)
        settings = KioskSettings.for(locked_company)

        # Idempotent replay check: this exact action was already undone.
        already_undone = case original_kind
        when "clock_in"
          shift.undone? && shift.undone_action_key == original_key
        when "clock_out"
          shift.undo_reopened_action_key == original_key
        when "break_start"
          target_break&.undone? && target_break.undone_action_key == original_key
        when "break_end"
          target_break&.undo_reopened_action_key == original_key
        when "break_end_clock_out"
          shift.undo_reopened_action_key == original_key && target_break&.undo_reopened_action_key == original_key
        else
          false
        end
        if already_undone
          next Result.new(
            status_code: 200,
            payload: build_undo_response_payload(
              locked_company: locked_company, subject: subject, assignment: assignment,
              calendar: calendar, policy: policy, settings: settings, now: now,
              original_kind: original_kind, original_key: original_key
            ),
            replayed: true
          )
        end

        # Verify no later succeeded action occurred for this worker.
        child_clock_out_key = derived_child_action_key(original_key, "clock_out")
        later_exists = TimekeepingClockAction.where(
          company_id: locked_company.id,
          clock_subject_id: subject.id,
          outcome_kind: "succeeded"
        ).where("id > ?", original_action.id)
          .where.not(action_key: child_clock_out_key)
          .exists?
        if later_exists
          raise ConflictError.new("undo_not_latest", "Another punch was recorded after this one, so it can't be undone.")
        end

        # Manager corrections, review decisions, or recovery events lock out worker undo.
        if shift.corrections.exists? || shift.review_decisions.exists? || shift.recovery_events.exists?
          raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
        end

        punch = nil
        reference_timestamp = case original_kind
        when "clock_in"
          punch = TimekeepingPunch.where(company_id: locked_company.id, shift_id: shift.id)
            .lock("FOR UPDATE")
            .find_by(id: original_action.punch_id)
          unless shift.working? && punch && !punch.undone? && !shift.breaks.not_undone.exists?
            raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
          end
          shift.clocked_in_at
        when "clock_out"
          punch = TimekeepingPunch.where(company_id: locked_company.id, shift_id: shift.id)
            .lock("FOR UPDATE")
            .find_by(id: original_action.punch_id)
          unless shift.completed? && shift.undo_reopened_at.nil? && punch && !punch.undone? &&
              !TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).active.exists?
            raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
          end
          shift.clocked_out_at
        when "break_start"
          unless shift.on_break? && target_break&.active? && target_break.start_action_key == original_key
            raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
          end
          target_break.started_at
        when "break_end"
          unless shift.working? && target_break&.completed? && target_break.end_action_key == original_key &&
              target_break.undo_reopened_at.nil?
            raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
          end
          target_break.ended_at
        when "break_end_clock_out"
          punch = TimekeepingPunch.where(
            company_id: locked_company.id,
            shift_id: shift.id,
            punch_type: "clock_out",
            client_action_key: child_clock_out_key
          ).lock("FOR UPDATE").first
          unless shift.completed? && shift.undo_reopened_at.nil? &&
              target_break&.completed? && target_break.end_action_key == original_key &&
              target_break.undo_reopened_at.nil? && punch && !punch.undone? &&
              !TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).active.exists?
            raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
          end
          shift.clocked_out_at
        else
          raise ConflictError.new("undo_not_available", "This punch can no longer be undone.")
        end

        elapsed = now.to_r - reference_timestamp.to_r
        if elapsed.negative? || elapsed > UNDO_WINDOW_SECONDS
          raise ConflictError.new("undo_window_expired", "The undo window has closed. Ask your manager to fix this punch.")
        end

        if TimekeepingShiftException.where(company_id: locked_company.id, shift_id: shift.id)
            .where("recorded_at >= ?", reference_timestamp).exists?
          raise ConflictError.new("undo_not_available", "This punch was flagged for manager review and can't be undone.")
        end

        case original_kind
        when "clock_in"
          punch.update!(undone_at: now, undone_action_key: original_key)
          shift.update!(
            status: "undone",
            clocked_out_at: shift.clocked_in_at,
            clock_out_work_date: shift.clock_in_work_date,
            worked_seconds: 0,
            paid_break_seconds: 0,
            unpaid_break_seconds: 0,
            undone_at: now,
            undone_action_key: original_key
          )
        when "clock_out"
          punch.update!(undone_at: now, undone_action_key: original_key)
          shift.update!(
            status: "working",
            clocked_out_at: nil,
            clock_out_work_date: nil,
            worked_seconds: nil,
            undo_reopened_at: now,
            undo_reopened_action_key: original_key
          )
        when "break_start"
          # Update break to undone first, then shift to working so shift-break triggers stay satisfied.
          target_break.update!(
            status: "undone",
            ended_at: target_break.started_at,
            end_work_date: target_break.start_work_date,
            duration_seconds: 0,
            paid: false,
            qualifying_unpaid_meal: false,
            fully_relieved: nil,
            undone_at: now,
            undone_action_key: original_key
          )
          shift.update!(status: "working")
        when "break_end"
          remaining_completed = shift.breaks.where(company_id: locked_company.id).completed
            .where.not(id: target_break.id).chronological.to_a
          totals = PolicyEvaluator.break_totals(remaining_completed)
          # Update shift to on_break first, then reopen break to active so break-lifecycle trigger passes.
          shift.update!(
            status: "on_break",
            paid_break_seconds: totals.fetch("paid_break_seconds"),
            unpaid_break_seconds: totals.fetch("unpaid_break_seconds")
          )
          target_break.update!(
            status: "active",
            ended_at: nil,
            end_work_date: nil,
            duration_seconds: nil,
            end_action_key: nil,
            end_capture_channel: nil,
            fully_relieved: nil,
            meal_relief_source: nil,
            paid: true,
            qualifying_unpaid_meal: false,
            undo_reopened_at: now,
            undo_reopened_action_key: original_key
          )
        when "break_end_clock_out"
          remaining_completed = shift.breaks.where(company_id: locked_company.id).completed
            .where.not(id: target_break.id).chronological.to_a
          totals = PolicyEvaluator.break_totals(remaining_completed)
          punch.update!(undone_at: now, undone_action_key: original_key)
          shift.update!(
            status: "on_break",
            clocked_out_at: nil,
            clock_out_work_date: nil,
            worked_seconds: nil,
            paid_break_seconds: totals.fetch("paid_break_seconds"),
            unpaid_break_seconds: totals.fetch("unpaid_break_seconds"),
            undo_reopened_at: now,
            undo_reopened_action_key: original_key
          )
          target_break.update!(
            status: "active",
            ended_at: nil,
            end_work_date: nil,
            duration_seconds: nil,
            end_action_key: nil,
            end_capture_channel: nil,
            fully_relieved: nil,
            meal_relief_source: nil,
            paid: true,
            qualifying_unpaid_meal: false,
            undo_reopened_at: now,
            undo_reopened_action_key: original_key
          )
        end

        restored_status = shift.undone? ? "clocked_out" : shift.status
        audit_kiosk_event!(
          company: locked_company,
          device: device,
          action: "timekeeping_kiosk#action_undone",
          record_type: "TimekeepingShift",
          record_id: shift.id,
          metadata: {
            original_action_key: original_key,
            original_action_type: original_kind,
            shift_id: shift.id,
            punch_id: punch&.id,
            break_id: target_break&.id,
            clock_subject_id: subject.id,
            employee_id: employee.id,
            kiosk_device_id: device.id,
            kiosk_session_id: session.id,
            site_id: site.id,
            elapsed_since_action_seconds: elapsed.floor,
            restored_status: restored_status
          }
        )

        Result.new(
          status_code: 200,
          payload: build_undo_response_payload(
            locked_company: locked_company, subject: subject, assignment: assignment,
            calendar: calendar, policy: policy, settings: settings, now: now,
            original_kind: original_kind, original_key: original_key
          ),
          replayed: false
        )
      end
    end

    # A raised 4xx rolls the punch transaction back, and a refusal written
    # inside it would vanish with it, so the controller records it here, in
    # a new transaction that verifies only the device (spec 8.10,
    # "Outcomes"). A 401 is never recorded: the grant or session is gone,
    # and the sweep marks the intent unresolved, which is true. A key reused
    # for another action names someone else's intent, so it's left alone.
    # When nothing can be written (module off, device revoked) nothing is.
    def record_intent_refusal!(company_id:, device_id:, device_token:, action_key:, kind:, error:, attended:)
      status = Rack::Utils.status_code(error.status == :unprocessable_entity ? :unprocessable_content : error.status)
      return false unless status.between?(400, 499) && status != 401 && error.code != "clock_action_key_reused"
      return false unless TimekeepingKioskActionIntent::ACTION_KINDS.include?(kind)

      key = begin
        normalize_action_key!(action_key)
      rescue ValidationError
        nil
      end
      token_digest = KioskPinVerifier.digest_token(device_token)
      return false unless key && token_digest

      # No context means the request never authenticated a session or grant
      # (a pre-auth 422 carries only the device token), so it names no intent.
      context = error.kiosk_context
      return false unless context

      reason = error.code.to_s.match?(/\A[a-z][a-z_]{1,63}\z/) ? error.code : "refused"
      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(company: locked_company, activation: activation, device_id: device_id,
          token_digest: token_digest, lock_mode: "FOR SHARE")
        now = Time.current
        refusal = { outcome: "refused", outcome_reason: reason, outcome_attended: attended, outcome_at: now }
        session = lock_session_for_intent(locked_company, TimekeepingKioskSession.where(company_id: locked_company.id,
          kiosk_device_id: device.id, id: context[:kiosk_session_id], clock_subject_id: context[:clock_subject_id]))
        next false unless session

        intent = lock_intent(locked_company, device, key)
        if intent
          next false unless intent.outcome.nil? && intent.action_kind == kind
          next false unless context[:kiosk_session_id] == intent.kiosk_session_id &&
            context[:clock_subject_id] == intent.clock_subject_id

          intent.update!(refusal)
        else
          # A concurrent /actions/intent notice can win the insert; the row it
          # left is checked against this kind and session, then refused if open.
          row = insert_intent!(
            {
              company_id: locked_company.id,
              kiosk_device_id: device.id,
              kiosk_session_id: session.id,
              clock_subject_id: session.clock_subject_id,
              employee_id: session.employee_id,
              action_key: key,
              action_kind: kind,
              created_by: "commit",
              received_at: now,
              commit_due_at: now,
              timing_trusted: false,
              grant_expires_at: grant_expires_at_for(session)
            }.merge(refusal),
            match: { kind: kind, session: session }
          )
          row.update!(refusal) if row.outcome.nil?
        end
        true
      end
    rescue ModuleSwitch::Off, Error
      false
    end

    # Payroll › Site kiosks › Didn't save (spec 8.8): 50 a page, newest
    # first, with an opaque cursor. Readable after the module is switched off.
    def unsaved_actions_payload(company:, state: nil, cursor: nil)
      raise ModuleSwitch::Off, "This module is off" unless self.class.manageable_while_paused?(company)

      clean_state = state.presence || "open"
      unless %w[open handled].include?(clean_state)
        raise ValidationError.new("invalid_state", "Supply open or handled for state.")
      end

      after = decode_unsaved_cursor!(cursor)
      scope = KioskDelivery.unsaved_scope(company_id: company.id, state: clean_state, now: Time.current)
      if after
        scope = scope.where("(timekeeping_kiosk_action_intents.outcome_at, timekeeping_kiosk_action_intents.id) < (?, ?)", *after)
      end
      rows = scope
        .select("timekeeping_kiosk_action_intents.*", KioskDelivery::WORKER_TOLD_AT_SQL)
        .includes(:employee, :kiosk_device, :leaving_report, kiosk_session: :site, review: :actor_user)
        .order(outcome_at: :desc, id: :desc)
        .limit(UNSAVED_PAGE_SIZE + 1)
        .to_a
      page = rows.first(UNSAVED_PAGE_SIZE)
      {
        unsaved_actions: page.map { |intent| KioskDelivery.serialize_unsaved(intent, audience: @audience, worker_told_at: intent.worker_told_at) },
        next_cursor: rows.size > UNSAVED_PAGE_SIZE ? encode_unsaved_cursor(page.last) : nil
      }
    end

    # Mark handled (spec 8.8): one append-only review per intent, under the
    # company lock and the intent's row lock; a second gets already_handled.
    def handle_unsaved_action!(company:, intent_id:, note:, authorize:)
      parsed_id = parse_positive_id!(intent_id, code: "invalid_unsaved_action", message: "Invalid Didn't save entry ID.")
      clean_note = note.nil? ? nil : (note.is_a?(String) ? note.strip.presence : false)
      if clean_note == false || (clean_note && clean_note.length > TimekeepingKioskActionIntentReview::NOTE_MAX_LENGTH)
        raise ValidationError.new("invalid_note", "A note must be text of 500 characters or fewer.")
      end

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        intent = TimekeepingKioskActionIntent.where(company_id: locked_company.id).problems
          .lock("FOR UPDATE")
          .find_by(id: parsed_id)
        raise NotFoundError.new("unsaved_action_not_found", "Didn't save entry not found.") unless intent
        raise already_handled_error if TimekeepingKioskActionIntentReview.exists?(company_id: locked_company.id, intent_id: intent.id)

        review = TimekeepingKioskActionIntentReview.create!(company: locked_company, intent: intent, actor_user: actor, note: clean_note)
        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#unsaved_action_handled",
          record_type: "TimekeepingKioskActionIntent",
          record_id: intent.id,
          event_category: "configuration",
          metadata: {
            intent_id: intent.id,
            review_id: review.id,
            employee_id: intent.employee_id,
            action_kind: intent.action_kind,
            outcome: intent.outcome,
            note_present: clean_note.present?
          }
        )

        told_at = TimekeepingKioskSession.where(company_id: locked_company.id, clock_subject_id: intent.clock_subject_id)
          .where("started_at > ?", intent.outcome_at)
          .minimum(:started_at)
        intent.association(:review).target = review
        { unsaved_action: KioskDelivery.serialize_unsaved(intent, audience: @audience, worker_told_at: told_at) }
      end
    rescue ActiveRecord::RecordNotUnique => error
      raise already_handled_error if error.message.include?("idx_tk_kiosk_intent_reviews_intent")

      raise
    end

    private

    # After the sign-in commits, so the cutoff notice (#879) is never part of
    # the sign-in decision: a failure here leaves the session as it is.
    def attach_cutoff_notice!(payload, company, employee)
      notice = Timekeeping::Cutoff.worker_notice(company: company, employee: employee)
      payload["cutoff_notice"] = notice if notice
      waiting = Timekeeping::Cutoff.worker_waiting_for_approval(company: company, employee: employee)
      payload["waiting_for_approval"] = waiting if waiting
    rescue StandardError => error
      Rails.logger.error("[Kiosk] cutoff notice unavailable company=#{company.id} error=#{error.class}")
    end

    # Canonical parent lock order for admin mutations:
    #   Organization (FOR SHARE) -> Company (FOR SHARE) -> CompanyModuleSwitch (FOR SHARE)
    #   -> authorize.call(locked_company)
    #   (require_open: false skips the switch so staff can revoke while paused)
    def with_admin_locked_company(company, authorize:, require_open: true)
      Current.prevent_view_as_side_effects!

      TimekeepingKioskDevice.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_org.id && locked_org.active? &&
                locked_company.active? && locked_company.operating? && !locked_company.practice_copy?
              raise ModuleSwitch::Off, "This module is off"
            end

            locked_company.association(:organization).target = locked_org
            if require_open
              ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
                actor = authorize.call(locked_company)
                yield locked_company, activation, actor
              end
            else
              raise ModuleSwitch::Off, "This module is off" unless self.class.manageable_while_paused?(locked_company)

              actor = authorize.call(locked_company)
              yield locked_company, nil, actor
            end
          end
        end
      end
    end

    # Canonical parent lock order for kiosk tablet requests:
    #   Organization (FOR SHARE) -> Company (FOR SHARE) -> CompanyModuleSwitch (FOR SHARE)
    def with_kiosk_company_lock(company_id)
      TimekeepingKioskDevice.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            company_row = Company.find_by(id: company_id)
            raise ModuleSwitch::Off, "This module is off" unless company_row

            locked_org = OrganizationLock.acquire!(company_row.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company_row.id)
            unless locked_company.organization_id == locked_org.id && locked_org.active? &&
                locked_company.active? && locked_company.operating? && !locked_company.practice_copy?
              raise ModuleSwitch::Off, "This module is off"
            end

            locked_company.association(:organization).target = locked_org
            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              yield locked_company, activation
            end
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique => error
      handle_unique_or_exclusion_error!(error)
    rescue ActiveRecord::StatementInvalid => error
      raise unless error.cause.is_a?(PG::ExclusionViolation) || error.cause.is_a?(PG::UniqueViolation)

      handle_unique_or_exclusion_error!(error)
    end

    # Canonical lock order for kiosk punches (both new punches and idempotent replays):
    #   Organization (FOR SHARE)
    #     -> Company (FOR SHARE)
    #     -> CompanyModuleSwitch (FOR SHARE)
    #     -> TimekeepingKioskDevice (FOR SHARE)
    #     -> TimekeepingSite (FOR SHARE)
    #     -> Employee (FOR SHARE)
    #     -> TimekeepingClockSubject (FOR UPDATE)
    #     -> TimekeepingKioskWorkerCredential (FOR SHARE)
    #     -> TimekeepingKioskSession (FOR UPDATE)
    #     -> TimekeepingWorkerAssignment (FOR SHARE) & site membership
    #     -> time recheck -> replay check -> TimekeepingKioskActionIntent (FOR UPDATE)
    #     -> TimekeepingShift (FOR UPDATE) -> time recheck
    # Employee -> ClockSubject -> credential -> session is the same worker order
    # sign-in and staff credential changes use, so they serialize on the
    # clock subject instead of deadlocking. The yielded recheck re-reads the
    # clock after any later lock wait, and verified_at is the time the last
    # check passed.
    #
    # With on_revalidation_failure: :close_session (session extension, spec
    # 8.5), a worker, credential, site, assignment or session failure closes
    # the session in this transaction, lets it commit, and raises the error
    # afterwards, so the close survives the error response [R2-NB3]. Device
    # failures keep their usual path.
    def with_fenced_kiosk_punch_locks(company_id:, device_id:, device_token:, session_token:, on_revalidation_failure: :raise)
      device_digest = KioskPinVerifier.digest_token(device_token)
      session_digest = KioskPinVerifier.digest_token(session_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless device_digest
      raise UnauthorizedError.new("kiosk_session_unauthorized", "Sign in with your worker code and PIN first.") unless session_digest

      failure_to_raise = nil
      context = nil
      result = with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: device_digest,
          lock_mode: "FOR SHARE"
        )

        # Unlocked probe for the worker identity; the session row is locked
        # and re-verified after the worker locks below.
        probe = TimekeepingKioskSession
          .where(company_id: locked_company.id, kiosk_device_id: device.id, session_token_digest: session_digest)
          .pick(:id, :employee_id, :clock_subject_id)
        unless probe
          raise UnauthorizedError.new("kiosk_session_unauthorized", "Your kiosk session is no longer active. Sign in again.")
        end
        probed_session_id, probed_employee_id, probed_subject_id = probe

        begin
          site = TimekeepingSite.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: device.site_id)

          employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: probed_employee_id)
          subject = TimekeepingClockSubject
            .where(company_id: locked_company.id, employee_id: probed_employee_id)
            .lock("FOR UPDATE")
            .find_by(id: probed_subject_id)
          credential = TimekeepingKioskWorkerCredential
            .where(company_id: locked_company.id, employee_id: probed_employee_id, clock_subject_id: probed_subject_id)
            .lock("FOR SHARE")
            .first

          session = TimekeepingKioskSession
            .where(company_id: locked_company.id, kiosk_device_id: device.id, session_token_digest: session_digest)
            .lock("FOR UPDATE")
            .find_by(id: probed_session_id)
          unless session&.active? && session.module_switch_id == activation.id && session.site_id == device.site_id
            raise UnauthorizedError.new("kiosk_session_unauthorized", "Your kiosk session is no longer active. Sign in again.")
          end
          context = { kiosk_session_id: session.id, clock_subject_id: probed_subject_id, employee_id: probed_employee_id }
          # After the session checks, so a dead session answers 401 before an
          # archived site and a site_archived refusal carries its context.
          raise ForbiddenError.new("site_archived", "This kiosk site is no longer active.") unless site&.active?

          unless employee && employee_eligible_for_kiosk?(employee, current_time)
            raise ForbiddenError.new("worker_ineligible", "You are not authorized to use this site kiosk.")
          end
          unless credential&.active? && !credential.locked?(current_time)
            raise ForbiddenError.new("worker_ineligible", "Your kiosk access has been disabled.")
          end
          raise ForbiddenError.new("worker_ineligible", "Worker clock profile is unavailable.") unless subject

          assignment = lock_and_verify_site_assignment!(
            company: locked_company,
            clock_subject: subject,
            site_id: site.id
          )

          recheck = lambda do |at|
            assert_worker_session_current!(device, session, at)
            unless employee_eligible_for_kiosk?(employee, at)
              raise ForbiddenError.new("worker_ineligible", "You are not authorized to use this site kiosk.")
            end
            raise ForbiddenError.new("worker_ineligible", "Your kiosk access has been disabled.") if credential.locked?(at)

            at
          end
          verified_at = recheck.call(current_time.floor(6))
        rescue ForbiddenError, UnauthorizedError => error
          raise unless on_revalidation_failure == :close_session && DEVICE_FAILURE_CODES.exclude?(error.code)

          close_session_after_failed_revalidation!(
            locked_company: locked_company,
            device: device,
            session_digest: session_digest,
            session_id: probed_session_id,
            employee_id: probed_employee_id,
            clock_subject_id: probed_subject_id,
            error: error
          )
          failure_to_raise = error
          next
        end

        yield locked_company, activation, device, session, site, employee, subject, assignment, recheck, verified_at
      end
      raise failure_to_raise if failure_to_raise

      result
    rescue Error => error
      error.kiosk_context ||= context if context
      raise
    end

    # Picks the lock helper for a punch (spec 8.10): the live session while
    # its token still names one, otherwise the commit grant. After the action
    # its intent gets its outcome in the same transaction: committed, or
    # refused for a stored rejection. A raised refusal rolls back and is
    # recorded by the controller instead (record_intent_refusal!).
    def with_fenced_kiosk_delivery_locks(company_id:, device_id:, device_token:, session_token:, commit_grant:, attended:,
                                         queued_ms:, &block)
      delivery = Delivery.new(
        grant: grant_delivery?(company_id, device_id, session_token, commit_grant),
        attended: attended != false,
        queued_ms: queued_ms
      )
      action = lambda do |locked_company, activation, device, session, site, employee, subject, assignment, recheck, _verified_at|
        delivery.bind!(session)
        result = block.call(locked_company, activation, device, session, site, employee, subject, assignment, recheck, delivery)
        finalize_delivery!(locked_company, device, subject, delivery, result)
        result
      end

      if delivery.grant?
        with_fenced_kiosk_grant_locks(company_id: company_id, device_id: device_id, device_token: device_token,
          commit_grant: commit_grant, &action)
      else
        with_fenced_kiosk_punch_locks(company_id: company_id, device_id: device_id, device_token: device_token,
          session_token: session_token, &action)
      end
    end

    # The grant is used only when no live session answers to the session
    # token: a tablet that still holds its session keeps using it.
    def grant_delivery?(company_id, device_id, session_token, commit_grant)
      return false unless KioskPinVerifier.digest_token(commit_grant)

      session_digest = KioskPinVerifier.digest_token(session_token)
      return true unless session_digest

      !TimekeepingKioskSession.active
        .where(company_id: company_id, kiosk_device_id: device_id, session_token_digest: session_digest)
        .where("expires_at > ?", current_time)
        .exists?
    end

    # A punch delivered on the commit grant (spec 8.10) takes the same locks
    # in the same order as with_fenced_kiosk_punch_locks, then checks, in
    # this order: (1) the session is found by grant digest on this device and
    # locked; (2) the grant is unexpired and not revoked; (3) the session is
    # active or expired, or ended for a reason that leaves the grant usable,
    # never revoked; (4) the switch, the site, the pairing and the credential
    # all predate the sign-in, so a PIN reset or re-pair kills the grant even
    # without the revoke columns; (5) everything a live punch revalidates.
    # Checks 1 to 4 answer 401 kiosk_session_expired and the tablet stops
    # retrying. The action itself runs the replay check, then the
    # single-action rule and the intent match (begin_delivery!).
    def with_fenced_kiosk_grant_locks(company_id:, device_id:, device_token:, commit_grant:)
      device_digest = KioskPinVerifier.digest_token(device_token)
      grant_digest = KioskPinVerifier.digest_token(commit_grant)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless device_digest
      raise commit_grant_expired_error unless grant_digest

      context = nil
      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: device_digest,
          lock_mode: "FOR SHARE"
        )

        probe = TimekeepingKioskSession
          .where(company_id: locked_company.id, kiosk_device_id: device.id, commit_grant_digest: grant_digest)
          .pick(:id, :employee_id, :clock_subject_id)
        raise commit_grant_expired_error unless probe

        probed_session_id, probed_employee_id, probed_subject_id = probe
        site = TimekeepingSite.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: device.site_id)
        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: probed_employee_id)
        subject = TimekeepingClockSubject
          .where(company_id: locked_company.id, employee_id: probed_employee_id)
          .lock("FOR UPDATE")
          .find_by(id: probed_subject_id)
        credential = TimekeepingKioskWorkerCredential
          .where(company_id: locked_company.id, employee_id: probed_employee_id, clock_subject_id: probed_subject_id)
          .lock("FOR SHARE")
          .first
        session = TimekeepingKioskSession
          .where(company_id: locked_company.id, kiosk_device_id: device.id, commit_grant_digest: grant_digest)
          .lock("FOR UPDATE")
          .find_by(id: probed_session_id)

        raise commit_grant_expired_error unless session && grant_deliverable?(session, current_time)

        context = { kiosk_session_id: session.id, clock_subject_id: probed_subject_id, employee_id: probed_employee_id }
        unless session.module_switch_id == activation.id && session.site_id == device.site_id &&
            device.paired_at.present? && device.paired_at <= session.started_at &&
            credential.present? && credential.configured_at <= session.started_at
          raise commit_grant_expired_error
        end

        # Check 5 starts here: an archived site refuses with the context, not 401.
        raise ForbiddenError.new("site_archived", "This kiosk site is no longer active.") unless site&.active?
        unless employee && employee_eligible_for_kiosk?(employee, current_time)
          raise ForbiddenError.new("worker_ineligible", "You are not authorized to use this site kiosk.")
        end
        unless credential.active? && !credential.locked?(current_time)
          raise ForbiddenError.new("worker_ineligible", "Your kiosk access has been disabled.")
        end
        raise ForbiddenError.new("worker_ineligible", "Worker clock profile is unavailable.") unless subject

        assignment = lock_and_verify_site_assignment!(company: locked_company, clock_subject: subject, site_id: site.id)

        recheck = lambda do |at|
          assert_device_current!(device, at)
          raise commit_grant_expired_error unless at < session.commit_grant_expires_at
          unless employee_eligible_for_kiosk?(employee, at)
            raise ForbiddenError.new("worker_ineligible", "You are not authorized to use this site kiosk.")
          end
          raise ForbiddenError.new("worker_ineligible", "Your kiosk access has been disabled.") if credential.locked?(at)

          at
        end
        verified_at = recheck.call(current_time.floor(6))

        yield locked_company, activation, device, session, site, employee, subject, assignment, recheck, verified_at
      end
    rescue Error => error
      error.kiosk_context ||= context if context
      raise
    end

    def grant_deliverable?(session, now)
      return false unless session.commit_grant_live?(now)

      %w[active expired].include?(session.status) ||
        (session.status == "ended" && TimekeepingKioskSession::GRANT_DELIVERABLE_ENDED_REASONS.include?(session.ended_reason))
    end

    def commit_grant_expired_error
      UnauthorizedError.new("kiosk_session_expired", "Your kiosk session expired. Sign in again.")
    end

    # After the replay check: a grant delivers one action, so another
    # succeeded action on its session with another key is commit_grant_used;
    # then the key's intent, if any, must name this kind, session and worker.
    # The intent row is locked after the session, the order /failed uses.
    def begin_delivery!(delivery, locked_company:, device:, subject:, action_key:, kind:)
      session = delivery.session
      if delivery.grant? &&
          TimekeepingClockAction.where(company_id: locked_company.id, kiosk_session_id: session.id, outcome_kind: "succeeded")
            .where.not(action_key: action_key)
            .exists?
        raise ConflictError.new("commit_grant_used", "This sign-in already saved its action. Sign in again to do more.")
      end

      intent = lock_intent(locked_company, device, action_key)
      if intent
        assert_intent_matches!(intent, kind: kind, session: session, clock_subject_id: subject.id)
        # A settled intent (canceled, dropped, refused) was told to the worker
        # as not saved; a commit must not write a punch onto it.
        if intent.outcome
          raise ConflictError.new("clock_action_key_reused", "This action key was already used for a different clock action.")
        end
      end
      delivery.begin!(kind: kind, action_key: action_key, intent: intent)
    end

    # Every commit upserts its intent (created_by: commit when the notice
    # never arrived) and writes its outcome; an outcome already written stays.
    def finalize_delivery!(locked_company, device, subject, delivery, result)
      return unless delivery.begun? && result.is_a?(Result) && !result.replayed

      action = TimekeepingClockAction.find_by(company_id: locked_company.id, clock_subject_id: subject.id,
        action_key: delivery.action_key)
      return unless action

      outcome = if action.outcome_kind == "succeeded"
        { outcome: "committed", outcome_reason: nil, clock_action_id: action.id }
      else
        { outcome: "refused", outcome_reason: refusal_reason(action.outcome_payload["code"]) }
      end
      outcome.merge!(outcome_attended: delivery.attended, outcome_at: current_time)

      intent = delivery.intent
      unless intent
        session = delivery.session
        arrival = delivery.arrival || current_time
        intent = insert_intent!(
          {
            company_id: locked_company.id,
            kiosk_device_id: device.id,
            kiosk_session_id: session.id,
            clock_subject_id: subject.id,
            employee_id: session.employee_id,
            action_key: delivery.action_key,
            action_kind: delivery.kind,
            created_by: "commit",
            received_at: arrival,
            commit_due_at: delivery.recorded_at || arrival,
            timing_trusted: false,
            grant_expires_at: grant_expires_at_for(session)
          }.merge(outcome),
          match: { kind: delivery.kind, session: session }
        )
      end
      intent.update!(outcome) if intent.outcome.nil?
    end

    def refusal_reason(code)
      code.to_s.match?(/\A[a-z][a-z_]{1,63}\z/) ? code.to_s : "refused"
    end

    def lock_intent(locked_company, device, action_key)
      TimekeepingKioskActionIntent
        .where(company_id: locked_company.id, kiosk_device_id: device.id, action_key: action_key)
        .lock("FOR UPDATE")
        .first
    end

    def assert_intent_matches!(intent, kind:, session:, clock_subject_id:)
      return if intent.action_kind == kind && intent.kiosk_session_id == session.id && intent.clock_subject_id == clock_subject_id

      raise ConflictError.new("clock_action_key_reused", "This action key was already used for a different clock action.")
    end

    # Inserts in a savepoint; a concurrent insert of the same device key
    # returns that row instead, which must match the same kind and session.
    def insert_intent!(attributes, match:)
      TimekeepingKioskActionIntent.transaction(requires_new: true) { TimekeepingKioskActionIntent.create!(attributes) }
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.message.include?("idx_tk_kiosk_intents_device_key")

      existing = TimekeepingKioskActionIntent
        .where(company_id: attributes[:company_id], kiosk_device_id: attributes[:kiosk_device_id], action_key: attributes[:action_key])
        .lock("FOR UPDATE")
        .first!
      if match
        assert_intent_matches!(existing, kind: match[:kind], session: match[:session],
          clock_subject_id: match[:session].clock_subject_id)
      end
      existing
    end

    # Sessions from before the grant existed fall back to their own expiry.
    def grant_expires_at_for(session)
      session.commit_grant_expires_at || session.expires_at
    end

    # Intent notices (spec 8.10, "How a notice authenticates"): the session
    # token while the session is active; after that the grant, for up to 24
    # hours after it expires, revoked or not, since a notice can only close
    # an intent and changes no timecard. Locks the clock subject, then the
    # session row, before any intent, the order a punch uses.
    def with_kiosk_notice_session(company_id:, device_id:, device_token:, session_token:, commit_grant:)
      device_digest = KioskPinVerifier.digest_token(device_token)
      session_digest = KioskPinVerifier.digest_token(session_token)
      grant_digest = KioskPinVerifier.digest_token(commit_grant)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless device_digest
      raise notice_unauthorized_error unless session_digest || grant_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(
          company: locked_company,
          activation: activation,
          device_id: device_id,
          token_digest: device_digest,
          lock_mode: "FOR SHARE"
        )
        now = Time.current
        # A session past its own expiry no longer answers to its token; the
        # grant takes over, with its 24-hour cap, if one came along.
        token_session_expired = false
        session = if session_digest
          found = lock_session_for_intent(locked_company, TimekeepingKioskSession.active
            .where(company_id: locked_company.id, kiosk_device_id: device.id, session_token_digest: session_digest))
          token_session_expired = found.present? && !found.usable?(now)
          found if found&.usable?(now)
        end
        if session.nil? && grant_digest
          session = lock_session_for_intent(locked_company, TimekeepingKioskSession
            .where(company_id: locked_company.id, kiosk_device_id: device.id, commit_grant_digest: grant_digest))
          session = nil unless session && now < session.commit_grant_expires_at + KioskDelivery::NOTICE_GRANT_GRACE
        end
        unless session
          raise(token_session_expired ? commit_grant_expired_error : notice_unauthorized_error)
        end

        yield locked_company, device, session, now
      end
    end

    # An intent row's foreign keys take FOR KEY SHARE on its clock subject and
    # session. A punch holds the subject FOR UPDATE while it waits for the
    # session, so a writer that locked the session first and then inserted an
    # intent deadlocked with the punch of the same tap (production, Dec 10).
    # Every intent writer locks the subject first, then the session.
    def lock_session_for_intent(locked_company, scope)
      session_id, clock_subject_id = scope.pick(:id, :clock_subject_id)
      return unless session_id

      TimekeepingClockSubject.where(company_id: locked_company.id).lock("FOR KEY SHARE").find_by(id: clock_subject_id)
      scope.where(clock_subject_id: clock_subject_id).lock("FOR UPDATE").find_by(id: session_id)
    end

    def notice_unauthorized_error
      UnauthorizedError.new("kiosk_session_unauthorized", "Sign in again.")
    end

    def intent_not_found_error
      NotFoundError.new("intent_not_found", "No countdown with this key belongs to this sign-in.")
    end

    def already_handled_error
      ConflictError.new("already_handled", "This entry was already marked handled.")
    end

    def replay_leaving_report(company_id:, device_id:, device_token:, action_key:)
      token_digest = KioskPinVerifier.digest_token(device_token)
      raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired.") unless token_digest

      with_kiosk_company_lock(company_id) do |locked_company, activation|
        device = lock_and_verify_device!(company: locked_company, activation: activation, device_id: device_id,
          token_digest: token_digest, lock_mode: "FOR SHARE")
        report = TimekeepingKioskLeavingReport.find_by(company_id: locked_company.id, kiosk_device_id: device.id,
          action_key: action_key)
        report && leaving_report_result(report, replayed: true)
      end
    end

    def leaving_report_result(report, replayed:)
      Result.new(
        status_code: 201,
        payload: { "reported_at" => format_instant(report.reported_at, PayrollBusinessClock::TIME_ZONE) },
        replayed: replayed
      )
    end

    def commit_grant_attributes(raw_grant, device, now)
      {
        commit_grant_digest: KioskPinVerifier.digest_token(raw_grant),
        commit_grant_expires_at: [ now + TimekeepingKioskSession::COMMIT_GRANT_TTL, device.expires_at ].min
      }
    end

    # React memory only, like the session token (spec 8.3).
    def serialize_commit_grant(raw_grant, session, timezone)
      { "token" => raw_grant, "expires_at" => session.commit_grant_expires_at.in_time_zone(timezone).iso8601(3) }
    end

    # Revoking grants [R4-B1a]: every session of the subject (or device) whose
    # grant is still live, ended or not, in id order under FOR UPDATE.
    def revoke_commit_grants_for_subject!(company_id:, clock_subject_id:, reason:, now:)
      revoke_commit_grants!(TimekeepingKioskSession.where(company_id: company_id, clock_subject_id: clock_subject_id),
        reason: reason, now: now)
    end

    def revoke_commit_grants!(scope, reason:, now:)
      sessions = scope.where.not(commit_grant_digest: nil)
        .where(commit_grant_revoked_at: nil)
        .where("commit_grant_expires_at > ?", now)
        .order(:id)
        .lock("FOR UPDATE")
        .to_a
      sessions.each { |session| session.update!(commit_grant_revoked_at: now, commit_grant_revoked_reason: reason) }
      sessions.size
    end

    # After "No, I forgot to clock out" on a live session (spec 8.10): the
    # session ends and a new one, with its own grant, takes its place for
    # Clock in for a new shift. The old row ends first, so one active session
    # per device holds. The tokens are returned once and never stored: the
    # replay payload leaves next_session out.
    def replace_session_for_new_shift!(locked_company, device, session, site)
      now = Time.current
      # The device's own expiry has passed: no session can start, and the
      # punch still commits, without next_session.
      return nil if now >= device.expires_at

      session.update!(status: "ended", session_token_digest: nil, ended_at: now, ended_reason: "replaced_for_new_shift")
      raw_session_token = KioskPinVerifier.generate_session_token
      raw_commit_grant = KioskPinVerifier.generate_commit_grant
      next_session = TimekeepingKioskSession.create!(
        company: locked_company,
        kiosk_device: device,
        site: site,
        clock_subject_id: session.clock_subject_id,
        employee_id: session.employee_id,
        module_switch_id: session.module_switch_id,
        session_token_digest: KioskPinVerifier.digest_token(raw_session_token),
        status: "active",
        started_at: now,
        expires_at: [ now + SESSION_TTL, device.expires_at ].min,
        **commit_grant_attributes(raw_commit_grant, device, now)
      )
      audit_kiosk_event!(
        company: locked_company,
        device: device,
        action: "timekeeping_kiosk#session_started",
        record_type: "TimekeepingKioskSession",
        record_id: next_session.id,
        metadata: {
          kiosk_device_id: device.id,
          kiosk_session_id: next_session.id,
          replaced_session_id: session.id,
          site_id: site.id,
          employee_id: session.employee_id,
          clock_subject_id: session.clock_subject_id,
          expires_at: next_session.expires_at.iso8601
        }
      )

      timezone = PayrollBusinessClock::TIME_ZONE
      {
        "token" => raw_session_token,
        "expires_at" => next_session.expires_at.in_time_zone(timezone).iso8601(3),
        "session_max_expires_at" => session_max_expires_at(next_session, device).in_time_zone(timezone).iso8601(3),
        "commit_grant" => serialize_commit_grant(raw_commit_grant, next_session, timezone)
      }
    end

    def with_next_session(result, next_session)
      return result unless next_session

      Result.new(status_code: result.status_code, payload: result.payload.merge("next_session" => next_session), replayed: false)
    end

    LATE_ACTION_LABELS = {
      "clock_in" => "clock-in",
      "clock_out" => "clock-out",
      "break_start" => "break start",
      "break_end" => "break end",
      "break_end_clock_out" => "break end and clock-out"
    }.freeze

    # Any punch recorded more than the company's late_delivery_review_seconds
    # (2 minutes by default) before it arrived (spec 8.10), in the action's
    # transaction, under the derived child key. The review keeps the
    # threshold it used.
    # policy is the one the action already read; clock-in reads it here.
    def record_late_delivery_review!(delivery, shift:, employee:, brk:, device:, session:,
                                     policy: PolicySettings.for(shift.company_id))
      threshold_seconds = policy.late_delivery_review_seconds
      return nil unless delivery.late?(threshold_seconds)

      timezone = shift.timezone
      late_seconds = (delivery.arrival.to_r - delivery.recorded_at.to_r).floor
      metadata = {
        "action_kind" => delivery.kind,
        "threshold_seconds" => threshold_seconds,
        "received_at" => delivery.arrival.in_time_zone(timezone).iso8601(6),
        "recorded_at" => delivery.recorded_at.in_time_zone(timezone).iso8601(6),
        "queued_ms" => delivery.queued_ms,
        "timing_trusted" => delivery.intent&.timing_trusted == true,
        "intent_received_at" => delivery.intent&.received_at&.in_time_zone(timezone)&.iso8601(6)
      }
      metadata["break_id"] = brk.id.to_s if brk
      timing = delivery.intent&.timing_trusted ? "the countdown notice" : "the tablet's own delay count"
      ReviewExceptions.record!(
        company_id: shift.company_id,
        clock_subject_id: shift.clock_subject_id,
        employee_id: employee.id,
        shift_id: shift.id,
        module_switch_id: shift.module_switch_id,
        exception_type: "late_delivery_review",
        authority_kind: "worker_report",
        recorded_at: delivery.recorded_at,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: timezone,
        reason: "A kiosk #{LATE_ACTION_LABELS.fetch(delivery.kind)} reached the server more than #{threshold_label(threshold_seconds)} " \
          "after the time it was saved at, so a manager should check the time.",
        evidence_summary: "Saved at #{delivery.recorded_at.in_time_zone(timezone).strftime('%-l:%M:%S %p')}, received at " \
          "#{delivery.arrival.in_time_zone(timezone).strftime('%-l:%M:%S %p')} (#{late_seconds / 60} min #{late_seconds % 60} s later). " \
          "Time placed by #{timing}.",
        client_action_key: derived_child_action_key(delivery.action_key, "late_delivery_review"),
        metadata: metadata,
        **kiosk_review_channel(device, session)
      )
    end

    # "2 minutes", "90 seconds", "1 minute 30 seconds".
    def threshold_label(seconds)
      minutes, rest = seconds.divmod(60)
      parts = []
      parts << "#{minutes} #{minutes == 1 ? 'minute' : 'minutes'}" if minutes.positive?
      parts << "#{rest} #{rest == 1 ? 'second' : 'seconds'}" if rest.positive? || minutes.zero?
      parts.join(" ")
    end

    def delivery_audit_metadata(delivery, reviews = nil)
      metadata = {
        delivered_with: delivery.grant? ? "commit_grant" : "session",
        attended: delivery.attended,
        queued_ms: delivery.queued_ms
      }
      if delivery.arrival
        metadata[:received_at] = delivery.arrival.iso8601(6)
        metadata[:recorded_at] = delivery.recorded_at.iso8601(6)
      end
      metadata[:review_exception_ids] = reviews.map(&:id) if reviews
      metadata
    end

    def normalize_action_kind!(raw)
      return raw if raw.is_a?(String) && TimekeepingKioskActionIntent::ACTION_KINDS.include?(raw)

      raise ValidationError.new("invalid_action_kind", "Supply a valid kind: clock_in, clock_out, break_start, break_end or break_end_clock_out.")
    end

    # 0 when omitted (the first try), otherwise 0 to 1 200 000 (spec 8.10).
    def normalize_queued_ms!(raw)
      return 0 if raw.nil?

      normalize_ms!(raw, max: KioskDelivery::MAX_QUEUED_MS, code: "invalid_queued_ms",
        message: "Supply queued_ms as a whole number of milliseconds from 0 to 1200000.")
    end

    def normalize_ms!(raw, max:, code:, message:)
      return raw if raw.is_a?(Integer) && raw.between?(0, max)

      raise ValidationError.new(code, message)
    end

    def encode_unsaved_cursor(intent)
      Base64.urlsafe_encode64("#{intent.outcome_at.utc.iso8601(6)}|#{intent.id}", padding: false)
    end

    def decode_unsaved_cursor!(raw)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      at_text, id_text = Base64.urlsafe_decode64(raw.to_s.strip).split("|", 2)
      at = Time.iso8601(at_text.to_s)
      raise ArgumentError unless id_text.to_s.match?(POSITIVE_ID_PATTERN) && id_text.to_i <= 2**63 - 1

      [ at, id_text.to_i ]
    rescue ArgumentError
      raise ValidationError.new("invalid_cursor", "Invalid cursor.")
    end

    # Takes the worker locks still missing in canonical order (Employee ->
    # ClockSubject -> session), then closes the session if it is still
    # active. A session that fails because it expired closes as expired.
    def close_session_after_failed_revalidation!(locked_company:, device:, session_digest:, session_id:, employee_id:,
                                                 clock_subject_id:, error:)
      Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
      TimekeepingClockSubject.where(company_id: locked_company.id, employee_id: employee_id)
        .lock("FOR UPDATE")
        .find_by(id: clock_subject_id)
      session = TimekeepingKioskSession
        .where(company_id: locked_company.id, kiosk_device_id: device.id, session_token_digest: session_digest)
        .lock("FOR UPDATE")
        .find_by(id: session_id)
      return unless session&.active?

      session.update!(
        status: error.code == "kiosk_session_expired" ? "expired" : "revoked",
        session_token_digest: nil,
        ended_at: current_time,
        ended_reason: "extend_revalidation_failed"
      )
    end

    # A device paired under an earlier activation stays unusable after the
    # switch is paused and reopened; it must be paired again.
    def lock_and_verify_device!(company:, activation:, device_id:, token_digest:, lock_mode:)
      device = TimekeepingKioskDevice.where(company_id: company.id).lock(lock_mode).find_by(id: device_id)
      unless device&.paired? && device.module_switch_id == activation.id && device.device_token_digest.present? &&
          ActiveSupport::SecurityUtils.secure_compare(device.device_token_digest, token_digest)
        raise UnauthorizedError.new("kiosk_device_unauthorized", "This kiosk is not paired or has been revoked.")
      end

      assert_device_current!(device, current_time)
      device
    end

    def assert_device_current!(device, now)
      return unless device.expired?(now)

      raise UnauthorizedError.new("kiosk_device_expired", "This kiosk pairing has expired. Ask a site manager to pair it again.")
    end

    def assert_worker_session_current!(device, session, now)
      assert_device_current!(device, now)
      return unless session.expired?(now)

      raise UnauthorizedError.new("kiosk_session_expired", "Your kiosk session expired. Sign in again.")
    end

    def assert_worker_eligible_for_sign_in!(employee, now)
      return if employee_eligible_for_kiosk?(employee, now)

      raise invalid_credentials_error
    end

    # Resolves the credential by code without a lock, then takes the worker
    # locks in canonical order and re-reads the credential so a concurrent
    # code change cannot slip through.
    def lock_worker_by_code(locked_company, clean_code)
      candidate = TimekeepingKioskWorkerCredential
        .where(company_id: locked_company.id)
        .where("lower(btrim(worker_code)) = ?", clean_code.downcase)
        .pick(:id, :employee_id, :clock_subject_id)
      return [ nil, nil, nil ] unless candidate

      credential_id, employee_id, subject_id = candidate
      employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
      subject = TimekeepingClockSubject.where(company_id: locked_company.id, employee_id: employee_id)
        .lock("FOR UPDATE")
        .find_by(id: subject_id)
      credential = TimekeepingKioskWorkerCredential
        .where(company_id: locked_company.id, id: credential_id)
        .where("lower(btrim(worker_code)) = ?", clean_code.downcase)
        .lock("FOR UPDATE")
        .first
      [ credential, employee, subject ]
    end

    # Finds the credential by lookup digest without a lock, takes the worker
    # locks in canonical order, then rechecks the locked row: a PIN reset
    # between the lookup and the lock fails here (spec 6.2, sign-in step 5).
    def lock_worker_by_pin(locked_company, pin)
      digests = KioskPinLookup.digests(pin, company_id: locked_company.id,
        versions: KioskPinLookup.live_versions(locked_company.id))
      candidate = KioskPinLookup.with_digests(digests, company_id: locked_company.id)
        .pick(:id, :employee_id, :clock_subject_id)
      return [ nil, nil, nil ] unless candidate

      credential_id, employee_id, subject_id = candidate
      employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
      subject = TimekeepingClockSubject.where(company_id: locked_company.id, employee_id: employee_id)
        .lock("FOR UPDATE")
        .find_by(id: subject_id)
      credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: credential_id)
      expected = credential && digests[credential.pin_lookup_key_version]
      unless credential&.active? && credential.pin_lookup_digest.present? && expected &&
          ActiveSupport::SecurityUtils.secure_compare(credential.pin_lookup_digest, expected)
        return [ nil, nil, nil ]
      end

      [ credential, employee, subject ]
    end

    # Takes the worker locks for an AIRE PIN in the order sign-in uses
    # (employee, clock subject, credential), then the AIRE row, and rechecks
    # the row under its lock. The worker must already have a clock subject
    # (site assignment makes one); sign-in never creates it. Only a worker
    # with no credential, or an active one still without a PIN, can use an
    # AIRE PIN: a disabled credential stays disabled.
    def lock_worker_by_legacy_pin(locked_company, device, legacy_match, pin, now)
      none = [ nil, nil, nil, nil ]
      employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: legacy_match.employee_id)
      return none unless employee

      subject = TimekeepingClockSubject.where(company_id: locked_company.id, subject_kind: "employee", employee_id: employee.id)
        .lock("FOR UPDATE")
        .first
      return none unless subject

      credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id)
        .lock("FOR UPDATE")
        .first
      return none if credential && !(credential.active? && credential.pin_lookup_digest.nil?)

      legacy_pin = TimekeepingKioskLegacyPin.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: legacy_match.id)
      expected = KioskLegacyPins.lookup_hash(pin)
      unless legacy_pin && legacy_pin.employee_id == employee.id && legacy_pin.expires_at > now && expected &&
          ActiveSupport::SecurityUtils.secure_compare(legacy_pin.lookup_hash, expected)
        return none
      end
      # Staff corrected the AIRE mapping after the import: the row no longer
      # belongs to this worker. It fails like a wrong PIN, and goes.
      unless KioskLegacyPins.mapping_current?(legacy_pin)
        TimekeepingKioskLegacyPin.where(company_id: locked_company.id, id: legacy_pin.id).delete_all
        audit_kiosk_event!(
          company: locked_company,
          device: device,
          action: KioskLegacyPins::MAPPING_CHANGED_ACTION,
          record_type: "Company",
          record_id: locked_company.id,
          metadata: { legacy_pin_id: legacy_pin.id, legacy_employee_id: legacy_pin.employee_id, trigger: "sign_in" }
        )
        return none
      end

      [ legacy_pin, credential, employee, subject ]
    end

    # The first good sign-in with an AIRE PIN: the same PIN becomes a normal
    # Payroll credential (scrypt plus the Payroll lookup) and the AIRE copy is
    # deleted, in the sign-in's own transaction. The importing admin stands as
    # the credential's configurer. The PIN-only seat limit isn't checked here:
    # the worker already counted against it from the import.
    def move_legacy_pin!(locked_company, device, legacy_pin, credential, employee, subject, pin, now)
      # Marked as carried over: the worker didn't choose it here, so it skips
      # the weak-PIN check and counts as one to rotate (KioskPinLength).
      attributes = system_pin_attributes(locked_company, pin, actor: legacy_pin.imported_by_user, now: now)
        .merge(legacy_pin_carried_over: true)
      if credential
        credential.update!(attributes)
      else
        credential = TimekeepingKioskWorkerCredential.create!(
          attributes.merge(company: locked_company, clock_subject: subject, employee: employee,
            worker_code: next_worker_code(locked_company))
        )
      end
      TimekeepingKioskLegacyPin.where(company_id: locked_company.id, id: legacy_pin.id).delete_all

      audit_kiosk_event!(
        company: locked_company,
        device: device,
        action: "timekeeping_kiosk#legacy_pin_moved",
        record_type: "TimekeepingKioskWorkerCredential",
        record_id: credential.id,
        metadata: { credential_id: credential.id, employee_id: employee.id, clock_subject_id: subject.id, source: legacy_pin.source }
      )
      credential
    end

    # An AIRE row whose PIN a Payroll worker also uses, locked after the
    # Payroll worker's rows (sign-in's order). Returns the row while the AIRE
    # worker could still sign in with it: the attempt is refused and the row
    # kept. When the row was unusable anyway (not eligible, terminated, a
    # disabled credential or already a Payroll PIN), it is deleted and
    # audited as retired, and the Payroll worker goes on (nil).
    # [the locked AIRE row, whether its worker could still sign in with it].
    # Changes nothing: the caller acts only on a verified PIN at a site.
    def shared_legacy_pin(locked_company, legacy_match, now)
      legacy_pin = TimekeepingKioskLegacyPin.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: legacy_match.id)
      return [ nil, false ] unless legacy_pin

      legacy_employee = Employee.where(company_id: locked_company.id).find_by(id: legacy_pin.employee_id)
      legacy_credential = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: legacy_pin.employee_id).first
      usable = employee_eligible_for_kiosk?(legacy_employee, now) &&
        (legacy_credential.nil? || (legacy_credential.active? && legacy_credential.pin_lookup_digest.nil?))
      [ legacy_pin, usable ]
    end

    # The AIRE worker can't sign in anyway, so their row goes; but they still
    # know the Payroll worker's PIN, so the conflict is recorded against the
    # Payroll credential, which is then refused until it is replaced. Returns
    # the staff email to send.
    def retire_shared_legacy_pin!(locked_company, device, legacy_pin, credential, site, now)
      TimekeepingKioskLegacyPin.where(company_id: locked_company.id, id: legacy_pin.id).delete_all
      audit_kiosk_event!(
        company: locked_company,
        device: device,
        action: "timekeeping_kiosk#legacy_pin_retired",
        record_type: "TimekeepingKioskWorkerCredential",
        record_id: credential.id,
        metadata: { credential_id: credential.id, legacy_employee_id: legacy_pin.employee_id, source: legacy_pin.source }
      )
      record_shared_legacy_pin!(locked_company, device, legacy_pin, credential, site, now)
    end

    # Whether the AIRE worker of a shared PIN is assigned to this site. Read
    # without a lock: it only decides between two refusals.
    def legacy_worker_on_site?(locked_company, legacy_pin, site)
      subject = TimekeepingClockSubject.find_by(company_id: locked_company.id, subject_kind: "employee", employee_id: legacy_pin.employee_id)
      return false unless subject

      TimekeepingWorkerAssignment.active.where(company_id: locked_company.id, clock_subject_id: subject.id)
        .joins(:assignment_sites).where(timekeeping_worker_assignment_sites: { site_id: site.id }).exists?
    end

    # The first refusal of a shared PIN is audited (the Workers card's red
    # list reads it) and returns the staff email to send after the commit.
    # Later refusals of the same row only count as strikes.
    def record_shared_legacy_pin!(locked_company, device, legacy_pin, credential, site, now)
      return nil if KioskLegacyPins.conflict_recorded?(locked_company.id, legacy_pin.id, now: now)

      audit_kiosk_event!(
        company: locked_company,
        device: device,
        action: KioskLegacyPins::CONFLICT_ACTION,
        record_type: "TimekeepingKioskWorkerCredential",
        record_id: credential.id,
        metadata: { credential_id: credential.id, legacy_employee_id: legacy_pin.employee_id, legacy_pin_id: legacy_pin.id,
                    source: legacy_pin.source }
      )
      { company: locked_company, legacy_pin_id: legacy_pin.id, site_name: site&.name }
    end

    def lock_and_verify_active_site!(company:, site_id:)
      site = TimekeepingSite.where(company_id: company.id).lock("FOR SHARE").find_by(id: site_id)
      unless site&.active?
        raise ForbiddenError.new("site_archived", "This kiosk site is no longer active.")
      end

      site
    end

    def lock_and_verify_site_assignment!(company:, clock_subject:, site_id:)
      lock_site_assignment(company: company, clock_subject: clock_subject, site_id: site_id) ||
        raise(ForbiddenError.new("site_access_denied", "You are not assigned to this site kiosk."))
    end

    def lock_site_assignment(company:, clock_subject:, site_id:)
      assignment = TimekeepingWorkerAssignment.active
        .where(company_id: company.id, clock_subject_id: clock_subject.id)
        .lock("FOR SHARE")
        .first
      assignment if assignment&.assignment_sites&.exists?(company_id: company.id, site_id: site_id)
    end

    def employee_eligible_for_kiosk?(employee, instant)
      return false unless employee&.active?
      return false if employee.termination_date.present? && employee.termination_date <= PayrollBusinessClock.date_for(instant)

      true
    end

    def current_time
      @now || Time.current
    end

    def capture_punch_at!(employee, kind: :open, shift: nil)
      occurred_at = current_time.floor(6)
      unless employee_eligible_for_kiosk?(employee, occurred_at)
        raise ForbiddenError.new("worker_ineligible", "You are not authorized to clock in or out.")
      end

      refuse_fenced_punch!(employee, occurred_at, kind: kind, shift: shift)
      occurred_at
    end

    # The dated period ownership fence (p3.16, #889): native writes for a
    # date open only once the handoff is verified. Checked on arrival, and
    # again on the recorded time once a delayed punch is backdated
    # (KioskDelivery.recorded_at), since a punch that arrives just after
    # midnight can be recorded on the day before. The shift's own Guam work
    # dates count too.
    def refuse_fenced_punch!(employee, at, kind:, shift: nil)
      work_dates = [ PayrollBusinessClock.date_for(at), shift&.clock_in_work_date, shift&.clock_out_work_date ]
      block = Timekeeping::PeriodOwnershipFence.native_block(company: employee.company_id, work_dates: work_dates.compact.uniq, kind: kind)
      raise ConflictError.new(block.code, block.message, details: block.details) if block
    end

    def invalid_credentials_error
      UnauthorizedError.new("invalid_credentials", "Invalid worker code or PIN.")
    end

    def close_active_sessions_for_device!(company_id:, device_id:, status:, reason:, now:)
      sessions = TimekeepingKioskSession
        .where(company_id: company_id, kiosk_device_id: device_id)
        .active
        .order(:id)
        .lock("FOR UPDATE")
        .to_a
      sessions.each do |session|
        session.update!(
          status: status,
          session_token_digest: nil,
          ended_at: now,
          ended_reason: reason
        )
      end
      sessions.size
    end

    def close_open_intents_for_device!(company_id:, device_id:, reason:, now:)
      intents = TimekeepingKioskActionIntent
        .where(company_id: company_id, kiosk_device_id: device_id)
        .open_outcome
        .order(:id)
        .lock("FOR UPDATE")
        .to_a
      intents.each do |intent|
        intent.update!(
          outcome: "refused",
          outcome_reason: reason,
          outcome_attended: false,
          outcome_at: now
        )
      end
      intents.size
    end

    def close_active_sessions_for_subject!(company_id:, clock_subject_id:, status:, reason:, now:)
      sessions = TimekeepingKioskSession
        .where(company_id: company_id, clock_subject_id: clock_subject_id)
        .active
        .order(:id)
        .lock("FOR UPDATE")
        .to_a
      sessions.each do |session|
        session.update!(
          status: status,
          session_token_digest: nil,
          ended_at: now,
          ended_reason: reason
        )
      end
      sessions.size
    end

    def lock_clock_subject!(locked_company, employee, create_if_missing:)
      subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by(
        company_id: locked_company.id,
        subject_kind: "employee",
        employee_id: employee.id
      )
      return subject if subject || !create_if_missing

      Timekeeping::GoLiveGuard.refuse_new_subject!(locked_company, error_class: ConflictError)
      now = Time.current
      TimekeepingClockSubject.connection.exec_insert(
        <<~SQL.squish,
          INSERT INTO timekeeping_clock_subjects (company_id, subject_kind, employee_id, created_at, updated_at)
          VALUES ($1, $2, $3, $4, $5)
          ON CONFLICT (company_id, employee_id) WHERE employee_id IS NOT NULL DO NOTHING
        SQL
        "EnsureTimekeepingClockSubject",
        [
          ActiveRecord::Relation::QueryAttribute.new("company_id", locked_company.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("subject_kind", "employee", ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new("employee_id", employee.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("created_at", now, ActiveRecord::Type::DateTime.new),
          ActiveRecord::Relation::QueryAttribute.new("updated_at", now, ActiveRecord::Type::DateTime.new)
        ]
      )

      TimekeepingClockSubject.lock("FOR UPDATE").find_by!(
        company_id: locked_company.id,
        subject_kind: "employee",
        employee_id: employee.id
      )
    end

    def validate_kiosk_work_choice!(company:, subject:, site_id:, work_category_id:, assignment_version:)
      Timekeeping::Assignments.validate_selection!(
        company: company,
        clock_subject: subject,
        site_id: site_id,
        work_category_id: work_category_id,
        expected_assignment_version: assignment_version
      )
    rescue Timekeeping::Assignments::ConflictError => error
      raise ConflictError.new(error.code, error.message, details: error.details)
    rescue Timekeeping::Assignments::ValidationError => error
      raise ValidationError.new(error.code, error.message, details: error.details)
    end

    def record_kiosk_clock_evidence!(
      action_type:, response_status:, company:, activation:, subject:, employee:, shift:,
      device:, session:, site:, occurred_at:, calendar:, action_key:, fingerprint:,
      existing_punches:, validated_choice: nil, extra_payload: {}, extra_audit_metadata: {},
      auto_approve: true, extra_punch_metadata: {}
    )
      punch = TimekeepingPunch.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        module_switch: activation,
        actor_user: nil,
        employee_account_link: nil,
        kiosk_device: device,
        kiosk_session: session,
        punch_type: action_type,
        capture_channel: "kiosk",
        occurred_at: occurred_at,
        work_date: calendar[:work_date],
        workweek_started_on: calendar[:workweek_started_on],
        timezone: calendar[:timezone],
        client_action_key: action_key,
        metadata: {
          "site_id" => site.id,
          "site_name" => site.name,
          "kiosk_device_name" => device.name
        }.merge(extra_punch_metadata)
      )

      work_choice_record = if validated_choice
        TimekeepingWorkChoiceRecord.create!(
          company: company,
          clock_subject: subject,
          employee: employee,
          shift: shift,
          punch: punch,
          punch_type: punch.punch_type,
          capture_channel: "kiosk",
          client_action_key: punch.client_action_key,
          worker_assignment: validated_choice.assignment,
          assignment_version: validated_choice.assignment.version,
          module_switch: activation,
          site: validated_choice.site,
          work_category: validated_choice.work_category,
          schedule: validated_choice.schedule,
          review_group: validated_choice.review_group,
          actor_user: nil,
          employee_account_link: nil,
          kiosk_device: device,
          kiosk_session: session,
          site_name_snapshot: validated_choice.site.name,
          work_category_name_snapshot: validated_choice.work_category.name,
          schedule_name_snapshot: validated_choice.schedule&.name,
          review_group_name_snapshot: validated_choice.review_group&.name,
          recorded_at: occurred_at,
          work_date: calendar[:work_date],
          timezone: calendar[:timezone],
          created_at: occurred_at
        )
      else
        shift.work_choice_record
      end

      auto_approval = nil
      if action_type == "clock_out" && auto_approve
        shift.association(:punches).reset
        auto_approval = Timekeeping::AutoApproval.evaluate_and_approve!(
          company: company,
          activation: activation,
          subject: subject,
          shift: shift,
          occurred_at: occurred_at,
          capture_channel: "kiosk"
        )
      end

      punches = existing_punches ? existing_punches + [ punch ] : shift.punches.not_undone.order(:occurred_at, :id).to_a
      payload = {
        "action" => action_type,
        "action_key" => action_key,
        "saved" => true,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "site" => { "id" => site.id.to_s, "name" => site.name },
        "punch" => serialize_punch(punch),
        "shift" => serialize_shift(shift, punches: punches, work_choice: work_choice_record)
      }.merge(extra_payload)
      # An automatic approval is a recorded review decision, which ends the worker's Undo window.
      payload["undo_available"] = false if auto_approval

      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        punch: punch,
        actor_user: nil,
        employee_account_link: nil,
        kiosk_device: device,
        kiosk_session: session,
        capture_channel: "kiosk",
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "succeeded",
        response_status: response_status,
        outcome_payload: payload
      )

      audit_metadata = {
        shift_id: shift.id,
        punch_id: punch.id,
        punch_type: punch.punch_type,
        clock_subject_id: shift.clock_subject_id,
        employee_id: employee.id,
        kiosk_device_id: device.id,
        kiosk_session_id: session.id,
        site_id: site.id,
        work_date: punch.work_date.iso8601,
        timezone: punch.timezone
      }
      if work_choice_record
        audit_metadata[:work_choice_record_id] = work_choice_record.id
        audit_metadata[:work_category_id] = work_choice_record.work_category_id
      end
      audit_metadata.merge!(extra_audit_metadata)

      audit_kiosk_event!(
        company: company,
        device: device,
        action: "timekeeping_kiosk##{action_type}",
        record_type: "TimekeepingShift",
        record_id: shift.id,
        metadata: audit_metadata
      )

      Result.new(status_code: response_status, payload: payload, replayed: false)
    end

    def record_rejected_outcome!(
      action_type:, code:, message:, company:, subject:, employee:, device:, session:,
      action_key:, fingerprint:, details: {}
    )
      payload = { "code" => code, "error" => message }.merge(details)

      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: nil,
        punch: nil,
        actor_user: nil,
        employee_account_link: nil,
        kiosk_device: device,
        kiosk_session: session,
        capture_channel: "kiosk",
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "rejected",
        response_status: 409,
        outcome_payload: payload
      )

      Result.new(status_code: 409, payload: payload, replayed: false)
    end

    def replay_or_conflict!(locked_company, subject, action_key, expected_action_type, expected_fingerprint)
      existing = TimekeepingClockAction.find_by(
        company_id: locked_company.id,
        clock_subject_id: subject.id,
        action_key: action_key
      )
      return nil unless existing

      unless existing.action_type == expected_action_type &&
          ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, expected_fingerprint)
        raise ConflictError.new(
          "clock_action_key_reused",
          "This action key was already used for a different clock action."
        )
      end

      Result.new(
        status_code: existing.response_status,
        payload: existing.outcome_payload,
        replayed: true
      )
    end

    def build_fingerprint(action_type:, company_id:, clock_subject_id:, kiosk_device_id:, site_id:, shift_id:,
                          work_category_id: nil, assignment_version: nil, extra: {})
      payload = {
        version: 1,
        channel: "kiosk",
        action_type: action_type,
        company_id: company_id,
        clock_subject_id: clock_subject_id,
        kiosk_device_id: kiosk_device_id,
        site_id: site_id,
        shift_id: shift_id
      }
      if work_category_id
        payload[:work_category_id] = work_category_id
        payload[:assignment_version] = assignment_version
      end
      payload.merge!(extra)
      Digest::SHA256.hexdigest(JSON.generate(payload))
    end

    # Every stored break and clock rejection says where the worker stands,
    # so the tablet can show the shift and break correctly (spec 8.4).
    def worker_state_details(locked_company, shift, at)
      details = {
        "worker_status" => shift ? shift.status : "clocked_out",
        # Same ended-meal total as the session payload, so a refusal that hands the
        # tablet a fresh active_shift doesn't put an ended lunch back into Today.
        "active_shift" => shift ? serialize_shift(shift).merge(
          "ended_unpaid_break_seconds" => ended_unpaid_break_seconds(locked_company, shift)
        ) : nil
      }
      brk = active_break_for(locked_company, shift)
      details["active_break"] = serialize_active_break(brk, at: at) if brk
      details
    end

    # Breaks already ended on the open shift that clock-out will leave unpaid,
    # by the same rule (PolicyEvaluator.break_totals), so the kiosk's Today and
    # This week match "Paid time this shift". Paid rest breaks and meals that
    # stay paid (short, or not fully relieved) are not counted here.
    def ended_unpaid_break_seconds(locked_company, shift)
      completed = shift.breaks.where(company_id: locked_company.id).completed.to_a
      PolicyEvaluator.break_totals(completed).fetch("unpaid_break_seconds")
    end

    def active_break_for(locked_company, shift)
      return nil unless shift&.on_break?

      shift.breaks.where(company_id: locked_company.id).active.first
    end

    def serialize_active_break(brk, at:, policy: PolicySettings.for(brk.company_id))
      {
        "id" => brk.id.to_s,
        "break_type" => brk.break_type,
        "minimum_unpaid_meal_seconds" => brk.minimum_unpaid_meal_seconds,
        "started_at" => format_instant(brk.started_at, brk.timezone),
        "open_check" => LongBreakRule.open_check(brk, at: at, policy: policy)
      }
    end

    def serialize_kiosk_break(brk)
      {
        "id" => brk.id.to_s,
        "break_type" => brk.break_type,
        "minimum_unpaid_meal_seconds" => brk.minimum_unpaid_meal_seconds,
        "status" => brk.status,
        "started_at" => format_instant(brk.started_at, brk.timezone),
        "ended_at" => brk.ended_at ? format_instant(brk.ended_at, brk.timezone) : nil,
        "duration_seconds" => brk.duration_seconds,
        "fully_relieved" => brk.fully_relieved,
        "paid" => brk.paid?,
        "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal?,
        "company_break_type_id" => brk.company_break_type_id&.to_s,
        "break_type_label" => brk.break_type_label,
        "meal_relief_source" => brk.meal_relief_source
      }
    end

    def record_kiosk_break_action!(
      action_type:, response_status:, company:, subject:, employee:, shift:, device:, session:, site:,
      action_key:, fingerprint:, payload:, audit_metadata:
    )
      TimekeepingClockAction.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        shift: shift,
        punch: nil,
        actor_user: nil,
        employee_account_link: nil,
        kiosk_device: device,
        kiosk_session: session,
        capture_channel: "kiosk",
        action_type: action_type,
        action_key: action_key,
        request_fingerprint: fingerprint,
        outcome_kind: "succeeded",
        response_status: response_status,
        outcome_payload: payload
      )

      audit_kiosk_event!(
        company: company,
        device: device,
        action: "timekeeping_kiosk##{action_type}",
        record_type: "TimekeepingShift",
        record_id: shift.id,
        metadata: {
          shift_id: shift.id,
          clock_subject_id: shift.clock_subject_id,
          employee_id: employee.id,
          kiosk_device_id: device.id,
          kiosk_session_id: session.id,
          site_id: site.id
        }.merge(audit_metadata)
      )

      Result.new(status_code: response_status, payload: payload, replayed: false)
    end

    STALE_REVIEW_ACTION_LABELS = {
      "clock_out" => "Clocked out",
      "break_start" => "Started a break",
      "break_end" => "Ended a break",
      "break_end_clock_out" => "Ended a break and clocked out"
    }.freeze
    STALE_REVIEW_REASONS = {
      "forgot_clock_out" => "The worker said they forgot to clock out, so the clock-out time is when they reported it.",
      "none" => "The shift was still open past its expected end, and the worker didn't say whether they were still working.",
      "long_unscheduled" => "The shift was open %<hours>d hours or more with no matching schedule, so a manager should check the clock-out time."
    }.freeze

    def stale_review_reason(key, check)
      format(STALE_REVIEW_REASONS.fetch(key), hours: check[:thresholds].fetch("unscheduled_long_shift_hours"))
    end

    # The stale-shift writes (spec 4.20, 8.4, 8.6, 8.12), at the recorded
    # time, in the action's transaction:
    # - "No, I forgot to clock out": always, worker_answer forgot_clock_out;
    # - no answer on a stale shift: worker_answer none;
    # - otherwise a clock-out of a shift with no matching schedule occurrence,
    #   open unscheduled_long_shift_hours (12 by default) or more:
    #   check_reason long_unscheduled, with whatever the worker answered.
    # Each review keeps the threshold that fired and the three settings.
    # At most one per action, so an answered 15-hour shift gets one, not two.
    def record_automatic_stale_review!(shift:, employee:, action_kind:, brk:, clock_out:, check:, shift_check:,
                                       recorded_at:, action_key:, channel:)
      answer, check_reason = if shift_check == "forgot_clock_out"
        [ "forgot_clock_out", check[:reason] || "worker_report" ]
      elsif shift_check.nil? && StaleShiftCheck.stale?(check)
        [ "none", check[:reason] ]
      elsif clock_out && StaleShiftCheck.long_unscheduled?(check)
        [ shift_check || "none", "long_unscheduled" ]
      end
      return nil unless answer

      metadata = {
        "action_kind" => action_kind,
        "worker_answer" => answer,
        "check_reason" => check_reason,
        "open_seconds" => check[:open_seconds],
        "occurrence" => StaleShiftCheck.serialize_occurrence(check[:occurrence], shift.timezone),
        "threshold_seconds" => StaleShiftCheck.threshold_seconds(check, check_reason)
      }.merge(check[:thresholds])
      metadata["break_id"] = brk.id.to_s if brk
      open_label = "#{check[:open_seconds] / 3600} h #{(check[:open_seconds] % 3600) / 60} min"
      ReviewExceptions.record!(
        company_id: shift.company_id,
        clock_subject_id: shift.clock_subject_id,
        employee_id: employee.id,
        shift_id: shift.id,
        module_switch_id: shift.module_switch_id,
        exception_type: "stale_shift_review",
        authority_kind: "worker_report",
        recorded_at: recorded_at,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone,
        reason: stale_review_reason(check_reason == "long_unscheduled" ? "long_unscheduled" : answer, check),
        evidence_summary: "#{STALE_REVIEW_ACTION_LABELS.fetch(action_kind)} #{open_label} after clock-in. " \
          "Worker answer: #{answer.tr('_', ' ')}.",
        client_action_key: derived_child_action_key(action_key, "stale_shift_review"),
        metadata: metadata,
        **channel
      )
    end

    STOPPED_EARLIER_REASON = "The worker said they stopped earlier and entered the time they stopped on the time clock, " \
      "so a manager should confirm the clock-out time."

    # The supervisor review every "I stopped earlier" writes (AP-2b): a
    # stale_shift_review with worker answer stopped_earlier, recorded when the
    # worker entered it, naming the stated stop time and the open break.
    def record_stopped_earlier_review!(shift:, employee:, brk:, check:, stated_out_at:, reported_at:, action_key:, channel:)
      action_kind = brk ? "break_end_clock_out" : "clock_out"
      metadata = {
        "action_kind" => action_kind,
        "worker_answer" => "stopped_earlier",
        "check_reason" => check[:reason] || "worker_report",
        "open_seconds" => check[:open_seconds],
        "occurrence" => StaleShiftCheck.serialize_occurrence(check[:occurrence], shift.timezone),
        "threshold_seconds" => StaleShiftCheck.threshold_seconds(check, check[:reason]),
        "stated_clock_out_at" => format_instant(stated_out_at, shift.timezone),
        "reported_at" => format_instant(reported_at, shift.timezone)
      }.merge(check[:thresholds])
      if brk
        metadata["break_id"] = brk.id.to_s
        metadata["stated_break_ended_at"] = format_instant(brk.ended_at, shift.timezone)
        metadata["fully_relieved"] = brk.fully_relieved unless brk.fully_relieved.nil?
      end
      worked = shift.worked_seconds.to_i
      stated_label = stated_out_at.in_time_zone(shift.timezone).strftime("%-l:%M %p")
      reported_label = reported_at.in_time_zone(shift.timezone).strftime("%-l:%M %p")
      # On a break, the card says when it ended and the off-duty answer, so it stands on its own.
      break_note = ""
      if brk
        break_note = " Break ended at a stated #{brk.ended_at.in_time_zone(shift.timezone).strftime('%-l:%M %p')}"
        break_note += "; fully off duty: #{brk.fully_relieved ? 'yes' : 'no'}" unless brk.fully_relieved.nil?
        break_note += "."
      end
      ReviewExceptions.record!(
        company_id: shift.company_id,
        clock_subject_id: shift.clock_subject_id,
        employee_id: employee.id,
        shift_id: shift.id,
        module_switch_id: shift.module_switch_id,
        exception_type: "stale_shift_review",
        authority_kind: "worker_report",
        recorded_at: reported_at,
        work_date: shift.clock_in_work_date,
        workweek_started_on: shift.workweek_started_on,
        timezone: shift.timezone,
        reason: STOPPED_EARLIER_REASON,
        evidence_summary: "#{STALE_REVIEW_ACTION_LABELS.fetch(action_kind)} at a stated #{stated_label}, entered at " \
          "#{reported_label} (#{worked / 3600} h #{(worked % 3600) / 60} min worked).#{break_note} Worker answer: stopped earlier.",
        client_action_key: derived_child_action_key(action_key, "stale_shift_review"),
        metadata: metadata,
        **channel
      )
    end

    # The earliest times "I stopped earlier" takes (AP-2b), so the tablet's
    # picker starts there: the stop can't be before clock-in, the last work
    # switch, a recorded break's end or the open break's start. Exact to the
    # microsecond; the server still checks every rule.
    def stop_earlier_bounds(company, shift, brk)
      return nil unless shift && !shift.completed?

      floor = [ shift.clocked_in_at, ShiftClosure.latest_switch_at(shift),
                shift.breaks.where(company_id: company.id).completed.maximum(:ended_at), brk&.started_at ].compact.max
      bounds = { "earliest_stop_at" => floor.in_time_zone(shift.timezone).iso8601(6) }
      if brk
        break_floor = [ brk.started_at, shift.clocked_in_at ].max
        bounds["earliest_break_end_at"] = break_floor.in_time_zone(shift.timezone).iso8601(6)
      end
      bounds
    end

    # Whether the tablet offers Switch work (AP-2): only with clock rules
    # available, an open shift and two or more assigned categories. The
    # segment start lets the tablet wait out the 1-minute guard
    # (CategorySwitches::MIN_SEGMENT_SECONDS) instead of tapping into a refusal.
    def kiosk_work_switch_state(company, shift, allowed_categories, timezone)
      # Only while working: a break must end before a switch (CategorySwitches), so on a break
      # the tablet offers none and no switch rows are read.
      return nil unless shift&.status == "working" && allowed_categories.size >= 2 && Timekeeping::ClockRules.available?(company)

      switches = shift.work_category_switches.sort_by { |row| [ row.sequence_number, row.id ] }
      current_id, current_name = Timekeeping::CategorySwitches.current_category(shift, switches)
      {
        "current_work_category" => current_id ? { "id" => current_id.to_s, "name" => current_name } : nil,
        "segment_started_at" => format_instant(switches.last&.switched_at || shift.clocked_in_at, timezone),
        "min_segment_seconds" => Timekeeping::CategorySwitches::MIN_SEGMENT_SECONDS
      }
    end

    def kiosk_switch_payload(company, row, assignment)
      shift = TimekeepingShift.where(company_id: company.id, id: row.shift_id).includes(:work_category_switches).first
      timezone = shift.timezone
      {
        "action" => "switch_work_category",
        "action_key" => row.client_action_key,
        "saved" => true,
        "switch" => Timekeeping::CategorySwitches.serialize_switch(row, timezone),
        "work_switch" => kiosk_work_switch_state(company, shift, allowed_work_categories(assignment), timezone)
      }
    end

    def kiosk_review_channel(device, session)
      {
        capture_channel: "kiosk",
        actor_user: nil,
        employee_account_link: nil,
        kiosk_device: device,
        kiosk_session: session
      }
    end

    def session_max_expires_at(session, device)
      [ session.started_at + TimekeepingKioskSession::MAX_LIFETIME, device.expires_at ].min
    end

    def allowed_work_categories(assignment)
      assignment.assignment_categories
        .includes(:work_category)
        .select { |ac| ac.work_category&.active? }
        .sort_by { |ac| [ ac.work_category.name.downcase, ac.work_category.id ] }
        .map { |ac| { "id" => ac.work_category.id.to_s, "name" => ac.work_category.name, "code" => ac.work_category.code } }
    end

    # Fixed length (89 to 100 characters) whatever the client key's length,
    # and the slash keeps it apart from any client key (ACTION_KEY_PATTERN).
    def derived_child_action_key(action_key, suffix)
      "internal/kiosk/#{suffix}/#{Digest::SHA256.hexdigest("#{action_key}/#{suffix}")}"
    end

    def normalize_kiosk_break_type!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      return value if TimekeepingBreak::BREAK_TYPES.include?(value)

      raise ValidationError.new("invalid_break_type", "Choose a valid break type.")
    end

    def normalize_optional_boolean!(raw, code:, message:)
      return nil if raw.nil?
      return raw if raw == true || raw == false

      raise ValidationError.new(code, message)
    end

    # true or omitted (spec 8.6).
    def normalize_clock_out!(raw)
      return nil if raw.nil?
      return true if raw == true

      raise ValidationError.new("invalid_clock_out", "Send clock_out: true to end the break and clock out, or leave it out.")
    end

    KIOSK_INSTANT_FORMAT = /\A(\d{4})-(\d{2})-(\d{2})T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:\d{2})\z/

    def parse_kiosk_instant!(raw, code:, message:)
      value = raw.is_a?(String) ? raw.strip : ""
      raise ValidationError.new(code, message) if value.empty?
      # Time.iso8601 rolls an impossible date (Nov 31 becomes Dec 1) and takes a missing offset
      # as server-local time, so both are refused before it parses.
      date = value.match(KIOSK_INSTANT_FORMAT)
      raise ValidationError.new(code, message) unless date && Date.valid_date?(date[1].to_i, date[2].to_i, date[3].to_i)

      Time.iso8601(value).utc.floor(6)
    rescue ArgumentError
      raise ValidationError.new(code, message)
    end

    def normalize_optional_choice!(raw, choices, code:, message:)
      return nil if raw.nil?
      return raw if raw.is_a?(String) && choices.include?(raw)

      raise ValidationError.new(code, message)
    end

    def resolve_calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      workweek = CompanyWorkweek.for_date(company_id, work_date)
      start_weekday = workweek&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: workweek_started_on
      }
    end

    def audit_kiosk_event!(company:, device:, action:, record_type:, record_id:, metadata:)
      actor = AuditActor.kiosk(id: device.id, name: device.name)
      Current.set(actor: actor) do
        AuditLog.record!(
          user: nil,
          organization_id: company.organization_id,
          company_id: company.id,
          action: action,
          record_type: record_type,
          record_id: record_id,
          event_category: "employee_portal",
          metadata: metadata
        )
      end
    end

    def serialize_admin_device(device, active_session:, current_activation_id:, lockout: nil)
      re_pair_required = !device.revoked? && device.module_switch_id != current_activation_id
      expired = device.expired?
      renew_limit_at = device.paired_at && (device.paired_at + MAX_PAIRING_AGE)
      renewable = device.paired? && !expired && !re_pair_required && device.site&.active? &&
        renew_limit_at.present? && device.expires_at.present? && device.expires_at < renew_limit_at
      {
        id: device.id.to_s,
        name: device.name,
        site_id: device.site_id.to_s,
        site_name: device.site&.name,
        status: device.status,
        expired: expired,
        pairing_expired: device.pairing_expired?,
        pairing_expires_at: device.pairing_expires_at&.iso8601,
        paired_at: device.paired_at&.iso8601,
        expires_at: device.expires_at&.iso8601,
        # Annual device-token rotation ceiling: renew can't move expires_at past this (spec 8.8, p1.17).
        renew_limit_at: renew_limit_at&.iso8601,
        renewable: renewable,
        last_seen_at: device.last_seen_at&.iso8601,
        revoked_at: device.revoked_at&.iso8601,
        revocation_reason: device.revocation_reason,
        pin_locked_until: device.pin_locked? ? device.pin_locked_until.iso8601 : nil,
        lock: lockout&.public_state,
        pause_count_24h: lockout&.device_pause_count_24h,
        re_pair_required: re_pair_required,
        # A session issued under an earlier activation can no longer punch.
        active_session_present: active_session && device.paired? && !expired && !re_pair_required && device.site.active?
      }
    end

    RENEW_REFUSALS = {
      "revoked" => "This time clock was removed. Set up a new one.",
      "pending" => "This time clock hasn't been set up yet.",
      "re_pair_required" => "This time clock must be set up again with a new code.",
      "expired" => "This time clock's setup has ended. Set it up again with a new code.",
      "site_archived" => "This time clock's site is archived.",
      "pairing_age_limit" => "This time clock has reached its 1-year limit. Set it up again with a new code."
    }.freeze

    def renew_not_allowed_error(reason)
      ValidationError.new("renew_not_allowed", RENEW_REFUSALS.fetch(reason), details: { "reason" => reason })
    end

    def identification_mode_for(company)
      KioskSettings.for(company).identification_mode
    end

    def identification_mode_changed_error(settings, company)
      ValidationError.new(
        "identification_mode_changed",
        "The sign-in steps changed. Please start again.",
        details: { "identification" => identification_payload_for(company, settings) }
      )
    end

    def identification_payload_for(company, settings)
      return settings.identification_payload unless settings.pin_only?

      settings.identification_payload(keypad_range: KioskPinLength.state(company.id, minimum: settings.pin_length).keypad_range)
    end

    # Fields status and pair share (spec 8.2).
    def kiosk_configuration_fields(company, device, timezone, settings: KioskSettings.for(company))
      {
        "identification" => identification_payload_for(company, settings),
        **PolicySettings.for(company).break_configuration(settings.break_types, company: company),
        "renew_by" => device.expires_at && format_instant(device.expires_at, timezone),
        "phone_clock_allowed" => phone_clock_allowed?(company)
      }
    end

    # Workers can use the phone clock-in instead (spec 4.16): its switch is
    # open and the company's employee app is on.
    def phone_clock_allowed?(company)
      ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY) && CompanyFeatures.for(company).employee_portal_enabled?
    end

    def serialize_settings(settings)
      {
        identification_mode: settings.identification_mode,
        # The shortest PIN-only PIN the company allows; PINs may be longer.
        pin_length: settings.pin_length,
        pin_length_options: TimekeepingKioskSetting::PIN_LENGTH_OPTIONS,
        pin_max: KioskPinLength::MAX,
        break_types: settings.break_types,
        pairing_duration_days: settings.pairing_duration_days,
        configured: settings.persisted
      }
    end

    def assert_pin_only_allowed!(locked_company)
      active = TimekeepingKioskWorkerCredential.active.where(company_id: locked_company.id)
      # A waiting AIRE PIN becomes a credential at its first sign-in, so it
      # holds a seat already.
      active_count = active.count + legacy_reserved_seats(locked_company)
      if active_count > KioskSettings::PIN_ONLY_LIMIT
        raise ConflictError.new("pin_only_too_many_workers",
          "PIN only allows at most #{KioskSettings::PIN_ONLY_LIMIT} workers. Keep worker number + PIN.",
          details: { "active_count" => active_count, "limit" => KioskSettings::PIN_ONLY_LIMIT })
      end

      # A worker who is no longer eligible can't sign in and isn't given a PIN by "Give PINs", so a
      # credential left on one never blocks the switch. Duplicates still count across every active
      # credential, since the unique PIN lookup spans them all.
      today = PayrollBusinessClock.date_for(Time.current)
      eligible_employee_ids = Employee.where(company_id: locked_company.id, status: "active")
        .where("employees.termination_date IS NULL OR employees.termination_date > ?", today)
        .select(:id)
      missing = active.where(pin_lookup_digest: nil, pin_self_set_pending: false, employee_id: eligible_employee_ids).count
      duplicate = active.where.not(pin_lookup_digest: nil)
        .group(:pin_lookup_key_version, :pin_lookup_digest)
        .having("count(*) > 1")
        .count
        .values
        .sum
      return if missing.zero? && duplicate.zero?

      raise ConflictError.new("pin_only_blocked", "Some workers need a new PIN before the switch. Give PINs to workers who need one.",
        details: { "missing_digest_count" => missing, "duplicate_digest_count" => duplicate })
    end

    def assert_pin_only_capacity!(locked_company, employee_id: nil)
      # A waiting AIRE PIN holds its worker's seat until it moves or expires;
      # the worker being given a PIN doesn't count twice.
      active_count = KioskSettings.active_credential_count(locked_company.id) +
        legacy_reserved_seats(locked_company, except_employee_id: employee_id)
      return if active_count < KioskSettings::PIN_ONLY_LIMIT

      raise ValidationError.new("pin_only_size_limit",
        "PIN only allows at most #{KioskSettings::PIN_ONLY_LIMIT} workers. Switch to worker number + PIN to add more.",
        details: { "active_count" => active_count, "limit" => KioskSettings::PIN_ONLY_LIMIT })
    end

    def legacy_reserved_seats(locked_company, except_employee_id: nil)
      waiting = KioskLegacyPins.waiting_employee_ids(locked_company.id) - [ except_employee_id ]
      return 0 if waiting.empty?

      (waiting - TimekeepingKioskWorkerCredential.active.where(company_id: locked_company.id).pluck(:employee_id)).size
    end

    # Why staff can't give a worker a PIN they typed, or nil. Staff may learn
    # that a PIN is taken; the worker's own path stays generic (spec 6.2). The
    # worker's own current PIN counts as taken too, so checking one PIN against
    # each worker can't tell staff whose it is.
    def staff_custom_pin_problem(locked_company, pin, worker_code:, minimum: KioskPinLength.minimum_for(locked_company.id))
      if (problem = KioskPinPolicy.pin_only_problem(pin, minimum: minimum))
        problem
      elsif worker_code.present? && ActiveSupport::SecurityUtils.secure_compare(pin, worker_code.to_s)
        ValidationError.new("pin_matches_worker_number", PIN_MATCHES_WORKER_NUMBER_MESSAGE)
      elsif KioskPinLookup.taken?(pin, company_id: locked_company.id)
        ValidationError.new("pin_in_use", PIN_IN_USE_MESSAGE)
      end
    end

    # configured_at moves with every new PIN (spec 8.8), so a commit grant
    # issued before it can be refused.
    def system_pin_attributes(locked_company, pin, actor:, now:)
      {
        pin_verifier: KioskPinVerifier.hash_pin(pin),
        pin_lookup_digest: KioskPinLookup.compute(pin, company_id: locked_company.id),
        pin_lookup_key_version: KioskLookupKey::CURRENT_VERSION,
        pin_digits: pin.length,
        pin_self_set_pending: false,
        status: "active",
        failed_attempts: 0,
        failed_window_started_at: nil,
        locked_until: nil,
        configured_by_user: actor,
        configured_at: now,
        disabled_at: nil,
        disabled_by_user: nil
      }
    end

    def assert_worker_self_set_eligible!(company, employee)
      return if worker_self_set_eligible?(company, employee)

      raise ValidationError.new(
        "employee_portal_required",
        "This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead."
      )
    end

    def worker_self_set_eligible?(company, employee)
      return false unless EmployeeAccountLink.portal_enabled_for?(company, retire_windows: false)

      link = EmployeeAccountLink.includes(:user).find_by(company_id: company.id, employee_id: employee.id, status: "active")
      self_set_link_ready?(link)
    end

    def self_set_link_ready?(link)
      return false unless link&.user&.active? && !link.activation_locked?

      link.user.payroll_access_allowed?(deactivate_closed_practice: false)
    end

    def self_set_pending_attributes(actor:, now:)
      {
        pin_verifier: KioskPinVerifier.unusable_pending_verifier,
        pin_lookup_digest: nil,
        pin_lookup_key_version: nil,
        pin_self_set_pending: true,
        status: "active",
        failed_attempts: 0,
        failed_window_started_at: nil,
        locked_until: nil,
        configured_by_user: actor,
        configured_at: now,
        disabled_at: nil,
        disabled_by_user: nil
      }
    end

    # Completed (non-undone) hours for today and this workweek, using the latest
    # manager correction's effective workweek, work date, and worked seconds
    # when present. Active shift time is added live on the kiosk client using
    # server_now offset.
    def worker_hours_summary(locked_company, subject, calendar:)
      today_date = calendar[:work_date]
      week_start = calendar[:workweek_started_on]
      completed_shifts = TimekeepingShift.where(
        company_id: locked_company.id,
        clock_subject_id: subject.id,
        status: "completed"
      ).joins(
        "LEFT JOIN LATERAL (" \
        "  SELECT c.corrected_workweek_started_on, c.corrected_clock_in_work_date, c.corrected_worked_seconds " \
        "  FROM timekeeping_shift_corrections c " \
        "  WHERE c.company_id = timekeeping_shifts.company_id " \
        "    AND c.shift_id = timekeeping_shifts.id " \
        "  ORDER BY c.revision_number DESC, c.id DESC " \
        "  LIMIT 1" \
        ") latest_corr ON TRUE"
      ).where(
        "COALESCE(latest_corr.corrected_workweek_started_on, timekeeping_shifts.workweek_started_on) = ?",
        week_start
      ).pluck(
        Arel.sql("COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"),
        Arel.sql("COALESCE(latest_corr.corrected_worked_seconds, timekeeping_shifts.worked_seconds)")
      )

      week_completed_seconds = 0
      today_completed_seconds = 0
      completed_shifts.each do |effective_date, worked_seconds|
        secs = worked_seconds.to_i
        week_completed_seconds += secs
        today_completed_seconds += secs if effective_date == today_date
      end

      {
        "today_date" => today_date.iso8601,
        "week_start_date" => week_start.iso8601,
        "today_completed_seconds" => today_completed_seconds,
        "week_completed_seconds" => week_completed_seconds
      }
    end

    def build_undo_response_payload(locked_company:, subject:, assignment:, calendar:, policy:, settings:, now:, original_kind:, original_key:)
      active_shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id)
        .active
        .includes(:punches, :work_category_switches, work_choice_record: %i[site work_category schedule review_group])
        .first
      active_break = active_break_for(locked_company, active_shift)
      allowed_categories = allowed_work_categories(assignment)

      {
        "undone" => true,
        "undone_action" => original_kind,
        "original_action_key" => original_key,
        "server_now" => now.in_time_zone(calendar[:timezone]).iso8601(3),
        "worker" => {
          "status" => active_shift ? active_shift.status : "clocked_out",
          "active_shift" => active_shift ? serialize_shift(active_shift).merge(
            "open_check" => StaleShiftCheck.open_check(active_shift, at: now, policy: policy),
            "ended_unpaid_break_seconds" => ended_unpaid_break_seconds(locked_company, active_shift)
          ) : nil,
          "active_break" => active_break ? serialize_active_break(active_break, at: now, policy: policy) : nil,
          "assignment_version" => assignment.version,
          "allowed_work_categories" => allowed_categories,
          **policy.break_configuration(settings.break_types, company: locked_company),
          "hours_summary" => worker_hours_summary(locked_company, subject, calendar: calendar),
          # Self-contained like the session payload: an undone break end hands Switch work back.
          "work_switch" => kiosk_work_switch_state(locked_company, active_shift, allowed_categories, calendar[:timezone]),
          "stop_earlier" => stop_earlier_bounds(locked_company, active_shift, active_break)
        }
      }
    end

    # A worker added in PIN only still gets a number (digits only, so the
    # kiosk keypad can type it), for a later switch to number + PIN.
    def next_worker_code(locked_company)
      scope = TimekeepingKioskWorkerCredential.where(company_id: locked_company.id)
      highest = scope.where("worker_code ~ '^[0-9]{1,18}$'").maximum(Arel.sql("worker_code::bigint")).to_i
      candidate = [ highest, 1000 ].max + 1
      candidate += 1 while scope.where("lower(btrim(worker_code)) = ?", candidate.to_s).exists?
      candidate.to_s
    end

    def public_lock_state(company, device, now, settings: nil)
      mode = settings ? settings.identification_mode : identification_mode_for(company)
      KioskLockout.new(company: company, device: device, identification_mode: mode, now: now).public_state
    end

    # Staff only: a manager lock also says who locked, when and why.
    def company_lock_payload(company)
      lockout = KioskLockout.new(company: company, device: nil)
      payload = lockout.company_state.merge("pause_count_24h" => lockout.company_pause_count_24h)
      manager_lock = KioskLockout.manager_lock_in_force(company.id)
      if manager_lock
        payload["manager_lock"] = {
          "locked_at" => manager_lock.occurred_at.iso8601,
          "locked_by" => manager_lock.actor_user&.then { |user| user.name.presence || user.email },
          "reason" => manager_lock.reason
        }
      end
      payload
    end

    def code_lockout_for(company, settings: KioskSettings.for(company))
      KioskLockout.new(company: company, device: nil, identification_mode: settings.identification_mode)
    end

    # What "Give PINs" does right now, for the action and for the Workers list's
    # counts, so the two never disagree. Only eligible workers (active, not
    # terminated) count: a credential left on a worker who is no longer eligible
    # is never given a new PIN and never printed on a slip. A worker setting
    # their own PIN is left alone.
    public

    # The credentials Give PINs would give a new PIN to right now, without
    # rotating: what its run draws for workers who already have one.
    def bulk_pin_repair_count(company:)
      bulk_pin_plan(company, KioskSettings.for(company), Time.current)[:needing].size
    end

    private

    def bulk_pin_plan(company, settings, now)
      today = PayrollBusinessClock.date_for(now)
      eligible_ids = Employee.where(company_id: company.id, status: "active").pluck(:id, :termination_date)
        .filter_map { |id, terminated_on| id unless terminated_on.present? && terminated_on <= today }
        .to_set
      active_credentials = TimekeepingKioskWorkerCredential.active.where(company_id: company.id).order(:id).to_a
      credentialed_ids = TimekeepingKioskWorkerCredential.where(company_id: company.id).pluck(:employee_id).to_set
      eligible_credentials = active_credentials.select { |credential| eligible_ids.include?(credential.employee_id) && !credential.pin_self_set_pending? }
      # A PIN shared with any active credential is a duplicate, even one on a worker who is no longer
      # eligible, the same test the switch to PIN only applies. Only eligible workers are given new PINs.
      duplicate_keys = active_credentials.select(&:pin_assigned?)
        .group_by { |credential| [ credential.pin_lookup_key_version, credential.pin_lookup_digest ] }
        .select { |_key, group| group.size > 1 }
        .keys
        .to_set
      # Workers whose AIRE PIN is still waiting keep it (KioskLegacyPins): Give
      # PINs leaves them out, and their seat stays reserved in PIN only. Not
      # one whose AIRE PIN is also a Payroll worker's: the time clock refuses
      # that PIN, so Give PINs gives them a Payroll PIN, which deletes the row
      # and settles the collision.
      # In either mode: in worker number + PIN, Give PINs would otherwise
      # give them a credential and delete the AIRE row they'll need back in
      # PIN only. With the key unset, any unexpired row still counts.
      legacy_waiting = KioskLegacyPins.held_employee_ids(company.id, now: now) - KioskLegacyPins.conflict_employee_ids(company.id, now: now)
      # A Payroll PIN an AIRE worker also had is refused until it is
      # replaced, so Give PINs re-issues it too.
      to_replace = settings.pin_only? ? KioskLegacyPins.replacement_credential_ids(company.id) : Set.new
      needing = eligible_credentials.select do |credential|
        next false if legacy_waiting.include?(credential.employee_id) && !credential.pin_assigned?

        !credential.pin_assigned? || to_replace.include?(credential.id) ||
          duplicate_keys.include?([ credential.pin_lookup_key_version, credential.pin_lookup_digest ])
      end
      # Seats are held only by rows that can sign in (the key is set).
      reserved = settings.pin_only? ? (legacy_waiting & KioskLegacyPins.waiting_employee_ids(company.id, now: now)) : Set.new
      reserved = (reserved - active_credentials.map(&:employee_id)).size
      {
        eligible_credentials: eligible_credentials,
        needing: needing,
        valid_count: eligible_credentials.count(&:pin_assigned?) - needing.count(&:pin_assigned?),
        new_worker_ids: (eligible_ids - credentialed_ids - legacy_waiting).to_a.sort,
        # Seats left in PIN only; nil when the mode has no limit.
        room: settings.pin_only? ? [ KioskSettings::PIN_ONLY_LIMIT - active_credentials.size - reserved, 0 ].max : nil
      }
    end

    def bulk_pin_summary(plan)
      new_count = plan[:new_worker_ids].size
      create_count = plan[:room] ? [ new_count, plan[:room] ].min : new_count
      {
        repair_count: plan[:needing].size,
        create_count: create_count,
        skipped_for_limit_count: new_count - create_count,
        rotate_count: plan[:valid_count],
        rotate_slip_count: plan[:eligible_credentials].size + create_count
      }
    end

    # Credentials for the plan's eligible workers who have none, each with a
    # generated PIN. Runs inside assign_all_worker_pins!'s company and settings
    # locks. In PIN only the active count may not pass the limit, so workers
    # past it are counted and left for the manager to handle. A worker with no
    # clock subject yet is skipped and counted while refuse_new_subject!
    # would refuse them (Timekeeping::GoLiveGuard.new_subject_blocker: AIRE
    # history, or earlier payroll on hold), so the rest of the batch still
    # commits.
    def issue_pins_for_workers_without_credentials!(locked_company, plan, actor:, now:)
      room = plan[:room]
      skipped = 0
      skipped_unsealed = 0
      blocked = nil

      slips = plan[:new_worker_ids].filter_map do |employee_id|
        if room && room <= 0
          skipped += 1
          next
        end

        # Worker lock order, as sign-in and punches take it.
        employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
        next unless employee_eligible_for_kiosk?(employee, Time.current)

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: false)
        unless subject
          blocked = Timekeeping::GoLiveGuard.new_subject_blocker(locked_company).present? if blocked.nil?
          if blocked
            skipped_unsealed += 1
            next
          end

          subject = lock_clock_subject!(locked_company, employee, create_if_missing: true)
        end
        next if TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id).lock("FOR UPDATE").exists?

        worker_code = next_worker_code(locked_company)
        pin = KioskPinLookup.generate!(company_id: locked_company.id, worker_code: worker_code)
        credential = TimekeepingKioskWorkerCredential.create!(
          system_pin_attributes(locked_company, pin, actor: actor, now: now).merge(
            company: locked_company,
            clock_subject: subject,
            employee: employee,
            worker_code: worker_code
          )
        )
        room -= 1 if room
        {
          employee_id: employee.id.to_s,
          full_name: employee.full_name,
          worker_code: credential.worker_code,
          credential_id: credential.id.to_s,
          pin: pin
        }
      end

      [ slips, skipped, skipped_unsealed ]
    end

    # Compact read-only facts for the Workers roster: how the worker is paid,
    # their review group, and whether the employee app is ready for a
    # self-set PIN. Every input is already scoped to this company.
    def worker_roster_summary(employee, assignment, app_link, portal_on:)
      pay_type = case employee.employment_type
      when "hourly" then "hourly"
      when "salary" then employee.salary_type.presence || "annual"
      else employee.contractor_pay_type.presence || "flat_fee"
      end
      {
        employment_type: employee.employment_type,
        pay_type: pay_type,
        pay_rate: employee.pay_rate&.to_s("F"),
        pay_frequency: employee.pay_frequency,
        employee_app_status: employee_app_status_for(app_link, portal_on: portal_on),
        review_group_name: assignment&.review_group&.name
      }
    end

    # "active" only when the worker could really set their own PIN today, the
    # same test the Let them set it in the app choice applies. An app login that
    # is switched off, locked or no longer allowed reads as "inactive".
    def employee_app_status_for(link, portal_on:)
      return "not_invited" unless link
      return "inactive" unless portal_on

      case link.status
      when "active" then self_set_link_ready?(link) ? "active" : "inactive"
      when "invited" then "invited"
      else "inactive"
      end
    end

    # One link per employee, the most useful first (active, then invited).
    def employee_app_links_by_employee(company)
      rank = { "active" => 0, "invited" => 1, "former" => 2, "revoked" => 3 }
      EmployeeAccountLink.where(company_id: company.id)
        .includes(user: [ :organization, :company ])
        .group_by(&:employee_id)
        .transform_values { |links| links.min_by { |link| [ rank.fetch(link.status, 4), -link.id ] } }
    end

    # locked_until is the typed-number lock on this worker's number, or a
    # retired per-credential lock that has not ended yet.
    def serialize_admin_credential(credential, lockout: nil)
      locked_until = lockout&.code_locked_until(credential.worker_code)
      locked_until ||= credential.locked_until if credential.locked?
      {
        id: credential.id.to_s,
        employee_id: credential.employee_id.to_s,
        worker_code: credential.worker_code,
        status: credential.status,
        configured_at: credential.configured_at.iso8601,
        disabled_at: credential.disabled_at&.iso8601,
        locked_until: locked_until&.iso8601,
        pin_assigned: credential.pin_assigned?,
        pin_self_set_pending: credential.pin_self_set_pending?,
        code_typable: credential.code_typable?
      }
    end

    def serialize_public_device(company, device, site)
      {
        "id" => device.id.to_s,
        "name" => device.name,
        "company_name" => company.name,
        "site_id" => site.id.to_s,
        "site_name" => site.name,
        "timezone" => site.timezone,
        "paired_at" => device.paired_at&.iso8601,
        "expires_at" => device.expires_at&.iso8601
      }
    end

    def serialize_shift(shift, punches: nil, work_choice: :load)
      punch_rows = (punches || shift.punches.sort_by { |row| [ row.occurred_at, row.id ] }).reject(&:undone?)
      choice_row = work_choice == :load ? shift.work_choice_record : work_choice
      {
        "id" => shift.id.to_s,
        "status" => shift.status,
        "timezone" => shift.timezone,
        "clocked_in_at" => format_instant(shift.clocked_in_at, shift.timezone),
        "clocked_out_at" => shift.clocked_out_at ? format_instant(shift.clocked_out_at, shift.timezone) : nil,
        "clock_in_work_date" => shift.clock_in_work_date.iso8601,
        "clock_out_work_date" => shift.clock_out_work_date&.iso8601,
        "workweek_started_on" => shift.workweek_started_on.iso8601,
        "crosses_midnight" => shift.crosses_midnight?,
        "worked_seconds" => shift.worked_seconds,
        "work_choice" => choice_row ? Timekeeping::Assignments.serialize_shift_work_choice(choice_row) : nil,
        "punches" => punch_rows.map { |punch| serialize_punch(punch) }
      }
    end

    def serialize_punch(punch)
      {
        "id" => punch.id.to_s,
        "punch_type" => punch.punch_type,
        "capture_channel" => punch.capture_channel,
        "occurred_at" => format_instant(punch.occurred_at, punch.timezone),
        "work_date" => punch.work_date.iso8601,
        "workweek_started_on" => punch.workweek_started_on.iso8601,
        "timezone" => punch.timezone
      }
    end

    def worker_display_name(employee)
      first = employee.first_name.to_s.strip
      last = employee.last_name.to_s.strip
      # A numbered last name ("Employee 02") reads as a number, not a surname:
      # keep it whole instead of cutting it to "0.".
      last_label = last.match?(/\d/) ? last : (last[0] && "#{last[0]}.")
      return [ first, last_label ].compact.join(" ") if first.present?

      "Worker"
    end

    def format_instant(instant, timezone)
      instant.in_time_zone(timezone).iso8601
    end

    def normalize_action_key!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      unless value.present? && value.length <= MAX_ACTION_KEY_LENGTH && value.match?(ACTION_KEY_PATTERN)
        raise ValidationError.new(
          "invalid_action_key",
          "Supply a valid action key (1 to 128 letters, numbers, dots, underscores, colons, or hyphens)."
        )
      end

      value
    end

    def normalize_optional_positive_id!(raw, code:, message:)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      parse_positive_id!(raw, code: code, message: message)
    end

    def parse_positive_id!(raw, code:, message:)
      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      unless text.match?(POSITIVE_ID_PATTERN) && text.to_i <= 2**63 - 1
        raise ValidationError.new(code, message)
      end

      text.to_i
    end


    def handle_unique_or_exclusion_error!(error)
      message = error.message.to_s
      if message.include?("idx_timekeeping_shifts_one_active_per_subject")
        raise ConflictError.new("already_clocked_in", "You are already clocked in.")
      elsif message.include?("timekeeping_shifts_no_overlapping_intervals")
        raise ConflictError.new("overlapping_shift", "This punch overlaps an existing shift.")
      elsif message.include?("idx_timekeeping_breaks_one_active_per_shift") ||
          message.include?("timekeeping_breaks_no_overlapping_intervals")
        raise ConflictError.new("overlapping_break", "This break overlaps an existing break on this shift.")
      elsif message.include?("idx_tk_kiosk_leaving_key") || message.include?("idx_tk_kiosk_leaving_intent")
        raise ConflictError.new("leaving_report_not_allowed", "This lost clock-in already has a leaving report.")
      elsif message.include?("idx_timekeeping_clock_actions_scoped_key") ||
          message.include?("idx_timekeeping_punches_scoped_action_key") ||
          message.include?("idx_timekeeping_breaks_scoped_start_key") ||
          message.include?("idx_timekeeping_breaks_scoped_end_key") ||
          message.include?("idx_timekeeping_shift_exceptions_scoped_key") ||
          message.include?("idx_timekeeping_shift_exceptions_long_break_unique") ||
          message.include?("idx_timekeeping_shift_exceptions_stale_review_unique")
        # A review written twice is replayed where it's inserted
        # (ReviewExceptions.record!); reaching here means another action owns the key.
        raise ConflictError.new("clock_action_key_reused", "This action key was already used for another clock action.")
      end

      raise error
    end
  end
end
