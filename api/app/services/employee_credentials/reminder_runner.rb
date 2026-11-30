# frozen_string_literal: true

module EmployeeCredentials
  module ReminderRunner
    KEY = "hr.credentials"
    module_function

    def run_for_company!(company_id, switch_id: nil, today: PayrollBusinessClock.today, now: Time.current)
      EmployeeCredential.transaction do
        company = Company.lock("FOR KEY SHARE").find_by(id: company_id)
        next { tasks_seeded: 0, due_count: 0, notified: false } unless company && !company.practice_copy?

        ModuleSwitch.with_open_or_skip(company, KEY) do |switch|
          next { tasks_seeded: 0, due_count: 0, notified: false } if switch_id && switch.id != switch_id

          credentials = EmployeeCredential
            .joins(:employee, :company_credential_type)
            .includes(:employee, :company_credential_type)
            .where(
              company_id: company.id,
              state: "active",
              employees: { status: "active" },
              company_credential_types: { status: "active" }
            )
            .where.not(expires_on: nil)
            .order(:expires_on, :id)
            .to_a

          tasks_seeded = 0
          expiring_due = []
          expired_due = []
          already_expired_notified_ids = notified_expired_credential_ids(company.id)

          credentials.each do |credential|
            days_until = (credential.expires_on - today).to_i
            reminder_days = credential.company_credential_type.reminder_days
            max_window = reminder_days.max || 0

            if days_until <= max_window
              seeded = HrTaskWriter.seed!(
                employee: credential.employee,
                task_key: "credential_renewal",
                source_type: "credential",
                source_id: credential.id,
                module_switch_id: switch.id,
                owner_party: credential.company_credential_type.owner_party,
                due_on: credential.expires_on,
                due_basis: "#{credential.company_credential_type.name} expires #{credential.expires_on.iso8601}"
              )
              tasks_seeded += 1 if seeded
            end

            if reminder_days.include?(days_until)
              expiring_due << credential
            elsif days_until.negative? && !already_expired_notified_ids.include?(credential.id)
              expired_due << credential
            end
          end

          due_total = expiring_due.size + expired_due.size
          notified = false
          if due_total.positive?
            metadata = {
              due_date: today.iso8601,
              expiring_count: expiring_due.size,
              expired_count: expired_due.size,
              expired_credential_ids: expired_due.map(&:id).sort
            }
            PortalNotifications.record!(
              event_type: "credential_expiry_reminder_staff",
              company: company,
              actor: nil,
              subject: company,
              dedupe_key: "credential_expiry_reminder_staff:#{company.id}:#{switch.id}:#{today.iso8601}",
              metadata: metadata,
              occurred_at: now,
              module_switch_id: switch.id
            )
            ModuleSwitch.with_open_or_skip(company, "hr.checklists.client_view") do
              PortalNotifications.record!(
                event_type: "credential_expiry_reminder_client",
                company: company,
                actor: nil,
                subject: company,
                dedupe_key: "credential_expiry_reminder_client:#{company.id}:#{switch.id}:#{today.iso8601}",
                metadata: metadata.except(:expired_credential_ids),
                occurred_at: now,
                module_switch_id: switch.id
              )
            end
            notified = true
          end

          { tasks_seeded: tasks_seeded, due_count: due_total, notified: notified }
        end || { tasks_seeded: 0, due_count: 0, notified: false }
      end
    end

    def notified_expired_credential_ids(company_id)
      PortalNotificationEvent
        .where(company_id: company_id, event_type: "credential_expiry_reminder_staff")
        .pluck(:metadata)
        .flat_map { |meta| Array(meta["expired_credential_ids"]).map(&:to_i) }
        .to_set
    end
  end
end
