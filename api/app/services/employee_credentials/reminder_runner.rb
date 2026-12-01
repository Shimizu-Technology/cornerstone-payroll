# frozen_string_literal: true

module EmployeeCredentials
  module ReminderRunner
    KEY = "hr.credentials"
    CLIENT_VIEW_KEY = "hr.checklists.client_view"
    PARENT_KEY = "hr.checklists"
    module_function

    def run_for_company!(company_id, switch_id: nil, today: PayrollBusinessClock.today, now: Time.current)
      company = Company.find_by(id: company_id)
      return { tasks_seeded: 0, due_count: 0, notified: false } unless company && !company.practice_copy?

      open_switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: KEY)
      return { tasks_seeded: 0, due_count: 0, notified: false } unless open_switch
      return { tasks_seeded: 0, due_count: 0, notified: false } if switch_id && open_switch.id != switch_id

      target_switch_id = switch_id || open_switch.id

      # Reconcile any pre-termination credentials left active while the switch was off,
      # one employee per short transaction so employee locks are never held across employees.
      EmployeeCredentials::Manager.reconcile_terminations_for_company!(
        company_id: company.id,
        module_switch_id: target_switch_id
      )

      # Seed renewal tasks one credential per short transaction so FK KEY SHARE locks on
      # employees are never held across employees while concurrent payroll imports run.
      tasks_seeded = seed_due_tasks!(company: company, module_switch_id: target_switch_id, today: today)

      EmployeeCredential.transaction do
        locked_company = Company.lock("FOR KEY SHARE").find_by(id: company.id)
        next { tasks_seeded: tasks_seeded, due_count: 0, notified: false } unless locked_company && !locked_company.practice_copy?

        ModuleSwitch.with_open_family(
          locked_company,
          parent_key: PARENT_KEY,
          required_keys: [ KEY ],
          optional_keys: [ CLIENT_VIEW_KEY ]
        ) do |switches|
          switch = switches.fetch(KEY)
          next { tasks_seeded: tasks_seeded, due_count: 0, notified: false } unless switch.id == target_switch_id

          client_view_switch = switches[CLIENT_VIEW_KEY]
          credentials = active_expiring_credentials(locked_company.id)

          expiring_due = []
          staff_expired_due = []
          client_expired_due = []
          staff_notified_expired_ids = notified_expired_credential_ids(locked_company.id, event_type: "credential_expiry_reminder_staff")
          client_notified_expired_ids = if client_view_switch
            notified_expired_credential_ids(locked_company.id, event_type: "credential_expiry_reminder_client")
          else
            Set.new
          end

          credentials.each do |credential|
            days_until = (credential.expires_on - today).to_i
            reminder_days = credential.company_credential_type.reminder_days

            if reminder_days.include?(days_until)
              expiring_due << credential
            elsif days_until.negative?
              staff_expired_due << credential unless staff_notified_expired_ids.include?(credential.id)
              if client_view_switch && !client_notified_expired_ids.include?(credential.id)
                client_expired_due << credential
              end
            end
          end

          staff_notified = false
          client_notified = false

          if expiring_due.any? || staff_expired_due.any?
            staff_metadata = {
              due_date: today.iso8601,
              expiring_count: expiring_due.size,
              expired_count: staff_expired_due.size,
              expired_credential_ids: staff_expired_due.map(&:id).sort
            }
            PortalNotifications.record!(
              event_type: "credential_expiry_reminder_staff",
              company: locked_company,
              actor: nil,
              subject: locked_company,
              dedupe_key: "credential_expiry_reminder_staff:#{locked_company.id}:#{switch.id}:#{today.iso8601}",
              metadata: staff_metadata,
              occurred_at: now,
              module_switch_id: switch.id
            )
            staff_notified = true
          end

          if client_view_switch && (expiring_due.any? || client_expired_due.any?)
            client_metadata = {
              due_date: today.iso8601,
              expiring_count: expiring_due.size,
              expired_count: client_expired_due.size,
              expired_credential_ids: client_expired_due.map(&:id).sort,
              client_view_module_switch_id: client_view_switch.id
            }
            PortalNotifications.record!(
              event_type: "credential_expiry_reminder_client",
              company: locked_company,
              actor: nil,
              subject: locked_company,
              dedupe_key: "credential_expiry_reminder_client:#{locked_company.id}:#{switch.id}:#{client_view_switch.id}:#{today.iso8601}",
              metadata: client_metadata,
              occurred_at: now,
              module_switch_id: switch.id
            )
            client_notified = true
          end

          due_total = (expiring_due + staff_expired_due + client_expired_due).uniq(&:id).size
          { tasks_seeded: tasks_seeded, due_count: due_total, notified: staff_notified || client_notified }
        end || { tasks_seeded: tasks_seeded, due_count: 0, notified: false }
      end
    end

    def seed_due_tasks!(company:, module_switch_id:, today:)
      candidates = active_expiring_credentials(company.id).select do |credential|
        max_window = credential.company_credential_type.reminder_days.max || 0
        (credential.expires_on - today).to_i <= max_window
      end
      return 0 if candidates.empty?

      tasks_seeded = 0
      candidates.each do |candidate|
        seeded = seed_task_for_credential!(
          company_id: company.id,
          credential_id: candidate.id,
          module_switch_id: module_switch_id,
          today: today
        )
        break if seeded.nil?

        tasks_seeded += 1 if seeded
      end
      tasks_seeded
    end

    def seed_task_for_credential!(company_id:, credential_id:, module_switch_id:, today:)
      EmployeeHrTask.transaction do
        company = Company.lock("FOR KEY SHARE").find_by(id: company_id)
        next nil unless company && !company.practice_copy?

        ModuleSwitch.with_open_family(company, parent_key: PARENT_KEY, required_keys: [ KEY ]) do |switches|
          switch = switches.fetch(KEY)
          next nil unless switch.id == module_switch_id

          credential = EmployeeCredential
            .joins(:employee, :company_credential_type)
            .includes(:employee, :company_credential_type)
            .find_by(
              id: credential_id,
              company_id: company.id,
              state: "active",
              employees: { status: "active" },
              company_credential_types: { status: "active" }
            )
          next false unless credential&.expires_on

          latest_term_id = EmployeeCredentials::Manager.latest_termination_event_id(company.id, credential.employee_id)
          next false if credential.stale_after_termination?(latest_term_id)

          max_window = credential.company_credential_type.reminder_days.max || 0
          next false unless (credential.expires_on - today).to_i <= max_window

          HrTaskWriter.seed!(
            employee: credential.employee,
            task_key: "credential_renewal",
            source_type: "credential",
            source_id: credential.id,
            module_switch_id: switch.id,
            owner_party: credential.company_credential_type.owner_party,
            due_on: credential.expires_on,
            due_basis: "#{credential.company_credential_type.name} expires #{credential.expires_on.iso8601}"
          ).present?
        end
      end
    end

    def active_expiring_credentials(company_id)
      credentials = EmployeeCredential
        .joins(:employee, :company_credential_type)
        .includes(:employee, :company_credential_type)
        .where(
          company_id: company_id,
          state: "active",
          employees: { status: "active" },
          company_credential_types: { status: "active" }
        )
        .where.not(expires_on: nil)
        .order(:expires_on, :id)
        .to_a
      return [] if credentials.empty?

      latest_term_ids = EmployeeCredentials::Manager.latest_termination_event_ids(
        company_id,
        credentials.map(&:employee_id)
      )
      credentials.reject { |cred| cred.stale_after_termination?(latest_term_ids[cred.employee_id]) }
    end

    # Only queued ("pending") or actually delivered ("sent") digests suppress
    # repeat overdue notices for that audience; skipped/failed digests do not.
    def notified_expired_credential_ids(company_id, event_type:)
      PortalNotificationEvent
        .where(company_id: company_id, event_type: event_type)
        .where(
          id: PortalNotificationDelivery
            .where(company_id: company_id, status: %w[pending sent])
            .select(:portal_notification_event_id)
        )
        .pluck(:metadata)
        .flat_map { |meta| Array(meta["expired_credential_ids"]).map(&:to_i) }
        .to_set
    end
  end
end
