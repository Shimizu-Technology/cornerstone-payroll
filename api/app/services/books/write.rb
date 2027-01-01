# frozen_string_literal: true

module Books
  # Every books change runs here, one at a time per client, with the switch
  # open and the person's access read fresh.
  #
  # Anything that locks them takes the firm, then the client, then the person.
  # This takes the firm and the client in that order too, and only FOR KEY
  # SHARE (what any insert about them takes), so they can't deadlock. The
  # firm's lock can't wait: the activity log entry would take it after the
  # client's. Payroll that locks the client does wait for a save here, and the
  # save for it, so keep it short: never lock the person or a pay period here,
  # and read payroll before entering, not inside.
  module Write
    KEY = ModuleSwitch::ACCOUNTING_ENTRIES_KEY
    MOVED = "This client moved to another firm. Reload and try again."

    class Invalid < StandardError; end
    class Conflict < StandardError; end
    class Stale < Conflict; end
    class Forbidden < StandardError; end

    module_function

    def call(user:, company:)
      Current.prevent_view_as_side_effects!
      ApplicationRecord.transaction do
        connection = ApplicationRecord.connection
        connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{connection.quote("books:#{company.id}")}, 0))")
        OrganizationLock.lock_all!([ company.organization_id ], mode: "FOR KEY SHARE", return_records: false)
        locked = Company.lock("FOR KEY SHARE").find(company.id)
        raise Conflict, MOVED unless locked.organization_id == company.organization_id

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
