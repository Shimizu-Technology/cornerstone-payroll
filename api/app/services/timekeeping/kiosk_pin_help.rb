# frozen_string_literal: true

module Timekeeping
  # Worker PIN changes and kiosk help (#877). A worker changes their own PIN in
  # the employee app; staff, or a time supervisor for their own review groups,
  # see locked worker numbers and kiosk pauses, unlock one, or give a new PIN
  # shown once: random in worker number + PIN mode, a collision-free system PIN
  # in PIN-only mode (where a worker can't pick their own). It subclasses Kiosk to share its gates, lock order and serializers
  # while the p1.08 kiosk.rb work stays separate. Like the kiosk it is
  # behind the phone clock switch. No response, audit row or log
  # line carries a PIN or its verifier, and nobody can act on their own PIN
  # here except through the worker path.
  class KioskPinHelp < Kiosk
    STAFF_SCOPE = :staff
    SUPERVISOR_SCOPE = :supervisor
    CLIENT_SCOPE = :client
    SCOPES = [ STAFF_SCOPE, SUPERVISOR_SCOPE, CLIENT_SCOPE ].freeze

    # A worker's own changes per rolling 24 hours, counted from the audit trail.
    # Rejected attempts in PIN-only mode count toward this same cap so a worker
    # cannot probe coworker PINs.
    SELF_CHANGES_PER_DAY = 5
    SELF_CHANGE_ACTION = "timekeeping_kiosk#worker_pin_changed_by_worker"
    SELF_CHANGE_REJECTED_ACTION = "timekeeping_kiosk#worker_pin_change_rejected"
    RESET_ACTION = "timekeeping_kiosk#worker_pin_reset"

    class << self
      def self_service_available?(company)
        company.present? && company.active? && company.operating? && !company.practice_copy? &&
          ModuleSwitch.on?(company, self::SWITCH_KEY)
      end
    end

    # --- The worker's own PIN (employee app) ---

    # nil when staff haven't given this worker a time clock number yet.
    def worker_payload(link:)
      company = link.company
      raise NotFoundError unless self.class.self_service_available?(company)

      credential = TimekeepingKioskWorkerCredential.active.find_by(company_id: company.id, employee_id: link.employee_id)
      credential && serialize_worker_pin(company, credential, user_id: link.user_id)
    end

    # The worker is already signed in, so the current PIN is not asked for: a
    # forgotten PIN is the main reason to be here. The controller requires a
    # recent sign-in check first.
    #
    # In PIN-only mode (Option B): from the company minimum to 8 digits, and
    # not a weak PIN (KioskPinPolicy.weak?); both answers depend only on the
    # PIN typed. Worker-number matches and duplicates both return the same
    # neutral error ("That PIN can't be used. Pick a different one.") and record
    # a security audit row that counts against the 5-per-24h cap so coworker
    # PINs cannot be probed.
    def change_own_pin!(link:, user:, pin:, pin_confirmation:, impersonated: false, verified_session: nil,
                        verified_assisted_fence_generation: nil)
      rejection_to_raise = nil
      payload = with_locked_worker(link: link, user: user, impersonated: impersonated, verified_session: verified_session,
        verified_assisted_fence_generation: verified_assisted_fence_generation) do |locked_company, employee, fresh_user|
        settings = KioskSettings.lock!(locked_company)

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: false)
        credential = if subject
          TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id, clock_subject_id: subject.id)
            .lock("FOR UPDATE")
            .first
        end
        raise NotFoundError unless credential&.active?

        now = Time.current
        if settings.pin_only?
          KioskPinPolicy.assert_pin_only_pin!(pin, minimum: settings.pin_length)
          unless pin_confirmation.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(pin, pin_confirmation)
            raise ValidationError.new("pin_confirmation_mismatch", "The two PINs don't match.")
          end

          assert_self_change_allowance!(locked_company, credential, now)

          reject_reason = if credential.worker_code.present? && ActiveSupport::SecurityUtils.secure_compare(pin, credential.worker_code.to_s)
            "matches_worker_number"
          # A PIN another worker also knows (KioskLegacyPins.replacement_needed?)
          # can't be chosen again: it counts as taken, like anyone else's.
          elsif KioskPinLookup.taken?(pin, company_id: locked_company.id,
              except_credential: (credential unless KioskLegacyPins.replacement_needed?(credential)))
            "duplicate"
          end

          if reject_reason
            AuditLog.record!(
              user: fresh_user,
              organization_id: locked_company.organization_id,
              company_id: locked_company.id,
              action: SELF_CHANGE_REJECTED_ACTION,
              record_type: "TimekeepingKioskWorkerCredential",
              record_id: credential.id,
              event_category: "security",
              metadata: {
                credential_id: credential.id,
                employee_id: employee.id,
                clock_subject_id: subject.id,
                identification_mode: settings.identification_mode,
                reason: reject_reason
              }
            )
            rejection_to_raise = ValidationError.new("pin_unavailable", Kiosk::PIN_UNAVAILABLE_MESSAGE)
            next nil
          end

          lock_events = clear_code_lock!(locked_company, credential, actor: fresh_user, now: now)
          credential.update!(system_pin_attributes(locked_company, pin, actor: fresh_user, now: now))
        else
          KioskPinPolicy.validate_chosen_pin!(pin, confirmation: pin_confirmation)
          KioskPinPolicy.assert_not_worker_number!(pin, credential.worker_code)
          assert_self_change_allowance!(locked_company, credential, now)

          lock_events = clear_code_lock!(locked_company, credential, actor: fresh_user, now: now)
          verifier = KioskPinVerifier.hash_pin(pin)
          credential.update!(new_pin_attributes(verifier, actor: fresh_user, now: now))
        end

        closed_count = close_active_sessions_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, status: "revoked", reason: "pin_changed", now: now
        )
        revoke_commit_grants_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, reason: "credential_updated", now: now
        )

        AuditLog.record!(
          user: fresh_user,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: SELF_CHANGE_ACTION,
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "security",
          metadata: {
            credential_id: credential.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            identification_mode: settings.identification_mode,
            generation_mode: "chosen",
            lock_event_ids: lock_events.map(&:id),
            closed_sessions_count: closed_count
          }
        )

        serialize_worker_pin(locked_company, credential, user_id: fresh_user.id, settings: settings)
      end

      raise rejection_to_raise if rejection_to_raise

      payload
    rescue ActiveRecord::RecordNotUnique => error
      if error.message.to_s.include?("idx_tk_kiosk_creds_pin_lookup")
        raise ValidationError.new("pin_unavailable", Kiosk::PIN_UNAVAILABLE_MESSAGE)
      end

      raise
    end

    # Option A ("Get a new PIN"): generates a strong, collision-free PIN of the
    # company's minimum length in PIN only (6 digits in worker number + PIN)
    # for the worker, shown once in the employee app. Counts against the same
    # 5-per-24h self-change cap and is audited without ever storing the raw PIN.
    def generate_own_pin!(link:, user:, impersonated: false, verified_session: nil,
                          verified_assisted_fence_generation: nil)
      with_locked_worker(link: link, user: user, impersonated: impersonated, verified_session: verified_session,
        verified_assisted_fence_generation: verified_assisted_fence_generation) do |locked_company, employee, fresh_user|
        settings = KioskSettings.lock!(locked_company)

        subject = lock_clock_subject!(locked_company, employee, create_if_missing: false)
        credential = if subject
          TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id, clock_subject_id: subject.id)
            .lock("FOR UPDATE")
            .first
        end
        raise NotFoundError unless credential&.active?

        now = Time.current
        assert_self_change_allowance!(locked_company, credential, now)

        lock_events = clear_code_lock!(locked_company, credential, actor: fresh_user, now: now)
        if settings.pin_only?
          pin = KioskPinLookup.generate!(company_id: locked_company.id, worker_code: credential.worker_code)
          credential.update!(system_pin_attributes(locked_company, pin, actor: fresh_user, now: now))
        else
          pin = KioskPinPolicy.generate_reset_pin(worker_code: credential.worker_code)
          credential.update!(new_pin_attributes(KioskPinVerifier.hash_pin(pin), actor: fresh_user, now: now))
        end
        closed_count = close_active_sessions_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, status: "revoked", reason: "pin_changed", now: now
        )
        revoke_commit_grants_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, reason: "credential_updated", now: now
        )

        AuditLog.record!(
          user: fresh_user,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: SELF_CHANGE_ACTION,
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "security",
          metadata: {
            credential_id: credential.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            identification_mode: settings.identification_mode,
            generation_mode: "generated",
            lock_event_ids: lock_events.map(&:id),
            closed_sessions_count: closed_count
          }
        )

        {
          pin: pin,
          kiosk_pin: serialize_worker_pin(locked_company, credential, user_id: fresh_user.id, settings: settings)
        }
      end
    end

    # --- Staff and supervisor help ---

    # Active kiosk workers the actor may help, locked numbers first. A
    # supervisor sees only workers whose current assignment is in one of their
    # review groups. Nobody sees their own row here.
    def help_payload(company:, actor:, scope:)
      assert_scope!(scope)
      unless kiosk_company_usable?(company.organization, company) && self.class.manageable_while_paused?(company)
        raise ModuleSwitch::Off, "This module is off"
      end

      module_open = ModuleSwitch.on?(company, SWITCH_KEY)
      group_ids = scope == SUPERVISOR_SCOPE ? ShiftReview.assigned_review_group_ids_for(company: company, actor: actor) : nil
      own_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
      scoped_ids = if group_ids
        TimekeepingWorkerAssignment.active.where(company_id: company.id, review_group_id: group_ids).pluck(:employee_id).to_set
      end

      now = Time.current
      settings = KioskSettings.for(company)
      lockout = code_lockout_for(company, settings: settings)
      workers = TimekeepingKioskWorkerCredential.active.where(company_id: company.id).includes(:employee).to_a
        .select { |credential| employee_eligible_for_kiosk?(credential.employee, now) && !own_ids.include?(credential.employee_id) }
        .select { |credential| scoped_ids.nil? || scoped_ids.include?(credential.employee_id) }
        .map { |credential| serialize_help_worker(credential, lockout) }
        .sort_by { |row| [ row[:locked_until] ? 0 : 1, row[:full_name].downcase, row[:employee_id].to_i ] }

      {
        scope: scope == SUPERVISOR_SCOPE ? "review_groups" : "company",
        review_groups_assigned: group_ids.nil? || group_ids.any?,
        module_open: module_open,
        # A support session (Sign in as) sets no PIN (SupportSessionRefusal).
        can_reset: module_open && !Current.impersonated_session?,
        identification_mode: settings.identification_mode,
        locked_count: workers.count { |row| row[:locked_until] },
        kiosk_pauses: kiosk_pauses_for(company, settings, now),
        workers: workers
      }
    end

    # Clears the typed-number lock so the worker can sign in now with the PIN
    # they have. Works while the switch is paused, like the other unlocks.
    def unlock_worker!(company:, employee_id:, scope:, authorize:)
      assert_scope!(scope)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")

      with_admin_locked_company(company, authorize: authorize, require_open: false) do |locked_company, _activation, actor|
        # Advisory lock before the worker rows, the order sign-in uses.
        KioskLockout.acquire!(locked_company.id)
        employee, subject, credential = lock_helpable_worker!(locked_company, actor, parsed_employee_id, scope)
        lock_events = clear_code_lock!(locked_company, credential, actor: actor, now: Time.current, force: true)
        clear_retired_credential_lock!(credential)

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_kiosk#worker_code_unlocked",
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "security",
          metadata: {
            employee_id: employee.id, clock_subject_id: subject.id, lock_event_ids: lock_events.map(&:id), actor_scope: scope.to_s
          }
        )

        { worker: serialize_help_worker(credential, code_lockout_for(locked_company)) }
      end
    end

    # A new PIN, shown once when generated (spec 6.2), or a custom admin/supervisor
    # PIN, or "Let them set it" (worker_self_set). Clears the worker's locks and
    # ends their open kiosk sessions and commit grants.
    def reset_worker_pin!(company:, employee_id:, scope:, authorize:, mode: nil, pin: nil)
      assert_scope!(scope)
      parsed_employee_id = parse_positive_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      normalized_mode = mode.nil? || mode.to_s.strip.empty? ? "generate" : mode.to_s.strip
      unless Kiosk::PIN_ASSIGN_MODES.include?(normalized_mode)
        raise ValidationError.new("invalid_pin_mode", "Choose generate, custom, or worker_self_set.")
      end

      with_admin_locked_company(company, authorize: authorize) do |locked_company, _activation, actor|
        # The order Site kiosks takes: advisory lock, settings row, then workers.
        KioskLockout.acquire!(locked_company.id)
        settings = KioskSettings.lock!(locked_company)

        employee, subject, credential = lock_helpable_worker!(locked_company, actor, parsed_employee_id, scope)
        now = Time.current
        lock_events = clear_code_lock!(locked_company, credential, actor: actor, now: now, force: true)
        returned_pin = nil

        case normalized_mode
        when "generate"
          if settings.pin_only?
            returned_pin = KioskPinLookup.generate!(company_id: locked_company.id, worker_code: credential.worker_code)
            credential.update!(system_pin_attributes(locked_company, returned_pin, actor: actor, now: now))
          else
            returned_pin = KioskPinPolicy.generate_reset_pin(worker_code: credential.worker_code)
            credential.update!(new_pin_attributes(KioskPinVerifier.hash_pin(returned_pin), actor: actor, now: now))
          end
        when "custom"
          if settings.pin_only?
            KioskPinPolicy.assert_pin_only_pin!(pin, minimum: settings.pin_length)
            # Neutral for staff and supervisors alike here; Site kiosks gives
            # staff the specific reason (Kiosk#staff_custom_pin_problem). The
            # worker's own current PIN reads as unavailable too, so a known
            # PIN can't be tried against each worker to learn whose it is.
            if (credential.worker_code.present? && ActiveSupport::SecurityUtils.secure_compare(pin, credential.worker_code.to_s)) ||
                KioskPinLookup.taken?(pin, company_id: locked_company.id)
              raise ValidationError.new("pin_unavailable", Kiosk::PIN_UNAVAILABLE_MESSAGE)
            end
            credential.update!(system_pin_attributes(locked_company, pin, actor: actor, now: now))
          else
            raise ValidationError.new("invalid_pin", "PIN must be 4 to 8 digits.") unless KioskPinVerifier.valid_pin_format?(pin)
            KioskPinPolicy.assert_not_worker_number!(pin, credential.worker_code)
            credential.update!(new_pin_attributes(KioskPinVerifier.hash_pin(pin), actor: actor, now: now))
          end
        when "worker_self_set"
          assert_worker_self_set_eligible!(locked_company, employee)
          credential.update!(self_set_pending_attributes(actor: actor, now: now))
        end

        closed_count = close_active_sessions_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, status: "revoked", reason: "pin_reset", now: now
        )
        revoke_commit_grants_for_subject!(
          company_id: locked_company.id, clock_subject_id: subject.id, reason: "pin_reset", now: now
        )

        AuditLog.record!(
          user: actor,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: RESET_ACTION,
          record_type: "TimekeepingKioskWorkerCredential",
          record_id: credential.id,
          event_category: "security",
          metadata: {
            credential_id: credential.id,
            employee_id: employee.id,
            clock_subject_id: subject.id,
            actor_scope: scope.to_s,
            identification_mode: settings.identification_mode,
            mode: normalized_mode,
            lock_event_ids: lock_events.map(&:id),
            closed_sessions_count: closed_count
          }
        )

        {
          pin: returned_pin,
          mode: normalized_mode,
          worker: serialize_help_worker(credential, code_lockout_for(locked_company, settings: settings))
        }
      end
    rescue ActiveRecord::RecordNotUnique => error
      if error.message.to_s.include?("idx_tk_kiosk_creds_pin_lookup")
        raise ValidationError.new("pin_unavailable", Kiosk::PIN_UNAVAILABLE_MESSAGE)
      end

      raise
    end

    private

    def assert_scope!(scope)
      raise ArgumentError, "Unknown kiosk PIN help scope: #{scope.inspect}" unless SCOPES.include?(scope)
    end

    # The phone clock's worker lock order, with the company advisory lock after
    # the login rows and before the clock subject:
    #   Organization -> Company -> CompanyModuleSwitch (all FOR SHARE)
    #     -> Employee -> User -> EmployeeAccountLink (FOR SHARE), reverified
    #     -> kiosk advisory lock -> ClockSubject -> credential -> sessions
    # Sign-in takes the advisory lock and then Employee FOR SHARE, which this
    # shares, so neither waits on the other in a cycle.
    def with_locked_worker(link:, user:, impersonated:, verified_session:, verified_assisted_fence_generation:)
      raise NotFoundError if impersonated || Current.view_as_grant.present?

      TimekeepingKioskWorkerCredential.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(link.company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(link.company_id)
            raise ModuleSwitch::Off, "This module is off" unless kiosk_company_usable?(locked_org, locked_company)

            locked_company.association(:organization).target = locked_org
            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
              employee = Employee.lock("FOR SHARE").find_by(id: link.employee_id, company_id: locked_company.id)
              fresh_user = User.lock("FOR SHARE").find_by(id: user.id)
              fresh_link = EmployeeAccountLink.lock("FOR SHARE").find_by(id: link.id, company_id: locked_company.id)
              raise NotFoundError unless employee && fresh_user && fresh_link

              fresh_link.association(:company).target = locked_company
              fresh_link.association(:employee).target = employee
              fresh_link.association(:user).target = fresh_user
              fresh_user.association(:organization).target = locked_org if fresh_user.organization_id == locked_org.id
              fresh_user.association(:company).target = locked_company if fresh_user.company_id == locked_company.id
              allowed = PhoneClock.can_clock?(
                link: fresh_link, user: fresh_user, company: locked_company, employee: employee,
                check_switch: false, retire_windows: false
              ) && EmployeeLinks.demo_boundary_allows?(fresh_user, locked_company)
              raise NotFoundError unless allowed

              if EmployeeLinks::SessionFence.fenced_for_locked_user?(fresh_user, verified_session: verified_session) ||
                  (verified_session&.session_id.present? &&
                    verified_assisted_fence_generation != fresh_user.assisted_session_fence_generation)
                raise PhoneClock::SessionFencedError
              end

              KioskLockout.acquire!(locked_company.id)
              yield locked_company, employee, fresh_user
            end
          end
        end
      end
    end

    def kiosk_company_usable?(locked_org, locked_company)
      locked_company.organization_id == locked_org.id && locked_org.active? && locked_company.active? &&
        locked_company.operating? && !locked_company.practice_copy?
    end

    # Locks the worker in sign-in order and refuses, with one not-found answer,
    # anyone outside the actor's reach: no active credential, the actor's own
    # employee record, or (for a supervisor) a worker outside their review
    # groups. The review-group rows are read FOR SHARE, as ShiftReview does,
    # so a reviewer removal waits for this change or lands before it.
    def lock_helpable_worker!(locked_company, actor, employee_id, scope)
      group_ids = if scope == SUPERVISOR_SCOPE
        ShiftReview.assigned_review_group_ids_for(company: locked_company, actor: actor, lock: "FOR SHARE")
      end
      employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
      subject = employee && lock_clock_subject!(locked_company, employee, create_if_missing: false)
      credential = if subject
        TimekeepingKioskWorkerCredential.where(company_id: locked_company.id, employee_id: employee.id, clock_subject_id: subject.id)
          .lock("FOR UPDATE")
          .first
      end

      helpable = credential&.active? && employee_eligible_for_kiosk?(employee, Time.current) &&
        !EmployeeAccountLink.where(company_id: locked_company.id, employee_id: employee.id, user_id: actor.id).exists? &&
        (group_ids.nil? || in_review_groups?(locked_company, subject, group_ids))
      raise NotFoundError.new("worker_not_found", "Worker not found.") unless helpable

      [ employee, subject, credential ]
    end

    def in_review_groups?(locked_company, subject, group_ids)
      return false if group_ids.empty?

      assignment = TimekeepingWorkerAssignment.active
        .where(company_id: locked_company.id, clock_subject_id: subject.id)
        .lock("FOR SHARE")
        .first
      assignment.present? && group_ids.include?(assignment.review_group_id)
    end

    # Writes the worker-number unlock rows when the number has a lock in force
    # (or always, with force: a staff unlock or reset is a deliberate fresh
    # start). Caller holds the company advisory lock.
    def clear_code_lock!(locked_company, credential, actor:, now:, force: false)
      locked = credential.locked?(now) || code_lockout_for(locked_company).code_locked_until(credential.worker_code).present?
      return [] unless force || locked

      KioskLockout.unlock_worker_code!(company: locked_company, code: credential.worker_code, actor: actor, now: now)
    end

    def new_pin_attributes(verifier, actor:, now:)
      {
        pin_verifier: verifier,
        # A PIN set in worker number + PIN mode has no PIN-only lookup digest,
        # so a later switch to PIN only counts this worker as needing a PIN.
        pin_lookup_digest: nil,
        pin_lookup_key_version: nil,
        pin_self_set_pending: false,
        configured_by_user: actor,
        configured_at: now,
        failed_attempts: 0,
        failed_window_started_at: nil,
        locked_until: nil
      }
    end

    # Retired per-credential counters; cleared, as Site kiosks' unlock does, so
    # an old lock can't keep a worker out after an unlock.
    def clear_retired_credential_lock!(credential)
      return unless credential.failed_attempts.positive? || credential.locked_until.present?

      credential.update!(failed_attempts: 0, failed_window_started_at: nil, locked_until: nil)
    end

    # What a time clock pause means for the people helping: counts only, so a
    # supervisor learns a clock needs a manager without seeing other sites.
    # Number locks (worker rows) cover worker number + PIN mode; pauses cover
    # both modes, so PIN-only companies still see lockout alerts.
    def kiosk_pauses_for(company, settings, now)
      company_state = KioskLockout.new(company: company, device: nil, identification_mode: settings.identification_mode, now: now).company_state
      # A manager's Lock all is not a wrong-PIN pause: it is reported on its own, so the PIN
      # help and Today's locked-PIN count never call it "too many wrong PINs".
      manager_locked = company_state["state"] == "paused" && company_state["trigger"] == TimekeepingKioskLockEvent::MANAGER_LOCK
      devices = TimekeepingKioskDevice.where(company_id: company.id).paired.to_a
      paused = devices.map do |device|
        KioskLockout.new(company: company, device: device, identification_mode: settings.identification_mode, now: now).public_state
      end.select { |state| state["state"] == "paused" && state["trigger"] != TimekeepingKioskLockEvent::MANAGER_LOCK }

      {
        company_paused: company_state["state"] == "paused" && !manager_locked,
        paused_device_count: paused.size,
        requires_manager: (company_state["requires_manager"] == true && !manager_locked) || paused.any? { |state| state["requires_manager"] == true },
        manager_locked: manager_locked
      }
    end

    def assert_self_change_allowance!(locked_company, credential, now)
      recent = AuditLog.where(
        company_id: locked_company.id,
        action: [ SELF_CHANGE_ACTION, SELF_CHANGE_REJECTED_ACTION ],
        record_type: "TimekeepingKioskWorkerCredential",
        record_id: credential.id
      ).where("created_at > ?", now - 24.hours).order(created_at: :desc).limit(SELF_CHANGES_PER_DAY).pluck(:created_at)
      return if recent.size < SELF_CHANGES_PER_DAY

      raise RateLimitError.new(
        "pin_change_limited",
        "You've tried changing your PIN #{SELF_CHANGES_PER_DAY} times today. Try again tomorrow, or ask your manager.",
        retry_after: [ (recent.last + 24.hours - now).ceil, 1 ].max
      )
    end

    def help_locked_until(credential, lockout)
      locked_until = lockout.code_locked_until(credential.worker_code)
      locked_until || (credential.locked_until if credential.locked?)
    end

    def serialize_help_worker(credential, lockout)
      {
        employee_id: credential.employee_id.to_s,
        full_name: credential.employee.full_name,
        worker_code: credential.worker_code,
        pin_self_set_pending: credential.pin_self_set_pending?,
        locked_until: help_locked_until(credential, lockout)&.iso8601
      }
    end

    def serialize_worker_pin(company, credential, user_id:, settings: KioskSettings.for(company))
      {
        worker_code: credential.worker_code,
        set_by: credential.configured_by_user_id == user_id ? "you" : "staff",
        configured_at: credential.configured_at.iso8601,
        locked_until: help_locked_until(credential, code_lockout_for(company, settings: settings))&.iso8601,
        can_change: true,
        can_generate: true,
        identification_mode: settings.identification_mode,
        # PIN only: the shortest PIN allowed and the longest; the worker's own
        # PIN length isn't shown.
        pin_length: settings.pin_only? ? settings.pin_length : nil,
        pin_max: settings.pin_only? ? KioskPinLength::MAX : nil,
        pin_self_set_pending: credential.pin_self_set_pending?
      }
    end
  end
end
