# frozen_string_literal: true

module Books
  # Every books change runs here, one at a time per client, with the switch
  # open and the person's access read fresh.
  #
  # Payroll locks the client (FOR UPDATE), then the person. This takes the
  # client first too, and only FOR KEY SHARE (what any insert about the client
  # takes), so the two can't deadlock. Never lock the person or a pay period
  # here, and read payroll before entering, not inside.
  module Write
    KEY = ModuleSwitch::ACCOUNTING_ENTRIES_KEY

    class Invalid < StandardError; end
    class Conflict < StandardError; end
    class Forbidden < StandardError; end

    module_function

    def call(user:, company:)
      Current.prevent_view_as_side_effects!
      ApplicationRecord.transaction do
        connection = ApplicationRecord.connection
        connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{connection.quote("books:#{company.id}")}, 0))")
        locked = Company.lock("FOR KEY SHARE").find(company.id)
        ModuleSwitch.with_open!(locked, KEY) do |switch|
          PlatformEntitlements.require_switch!(locked, KEY)
          actor, = Access.find(user: user, company_id: locked.id)
          raise Forbidden, PayrollJournal::UNAVAILABLE unless actor

          yield actor, locked, switch
        end
      end
    end

    def audit!(actor, company, switch, action, record, subject:, **metadata)
      AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id, action: action,
        record_type: record.class.name, record_id: record.id, subject_name: subject, event_category: "activity",
        metadata: metadata.merge(module_switch_id: switch.id))
    end
  end
end
