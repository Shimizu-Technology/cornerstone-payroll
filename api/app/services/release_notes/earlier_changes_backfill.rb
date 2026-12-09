# frozen_string_literal: true

module ReleaseNotes
  # Idempotent backfill of the "Earlier changes" month-by-month summary entries
  # (Sep 2026 through Dec 2026) for firm staff.
  class EarlierChangesBackfill
    ENTRIES = [
      {
        external_key: "earlier-changes-2026-09",
        title: "September 2026",
        released_on: Date.new(2026, 9, 30),
        audience: "firm_staff",
        category: "summary",
        major: false,
        what_changed: [
          "• Cornerstone Payroll goes live for the first clients",
          "• Earlier client history imported from QuickBooks"
        ].join("\n"),
        why: "Brought the first live payroll clients onto Cornerstone Payroll with their earlier history ready for ongoing runs and year-end reporting."
      },
      {
        external_key: "earlier-changes-2026-10",
        title: "October 2026",
        released_on: Date.new(2026, 10, 31),
        audience: "firm_staff",
        category: "summary",
        major: false,
        what_changed: [
          "• A flight-school client's payroll moved into Cornerstone Payroll",
          "• Check printing alignment per printer",
          "• Pay period close-out checklist"
        ].join("\n"),
        why: "Expanded live payroll coverage, made check alignment consistent across printers, and gave staff a repeatable close-out checklist for every pay period."
      },
      {
        external_key: "earlier-changes-2026-11",
        title: "November 2026",
        released_on: Date.new(2026, 11, 30),
        audience: "firm_staff",
        category: "summary",
        major: false,
        what_changed: [
          "• W-2 and 1099 year-end filing tools",
          "• Client portal file uploads and messages",
          "• Employee app (pay stubs, W-4, contact updates)",
          "• Two-step sign-in prepared"
        ].join("\n"),
        why: "Equipped the firm for year-end filings, direct client collaboration in the portal, employee self-service, and stronger account sign-in protection."
      },
      {
        external_key: "earlier-changes-2026-12",
        title: "December 2026",
        released_on: Date.new(2026, 12, 8),
        audience: "firm_staff",
        category: "summary",
        major: false,
        what_changed: [
          "• Two-step sign-in required for everyone",
          "• Firm run board, client dashboard and team access",
          "• Kiosk time clock",
          "• Menu search finds every page",
          "• What's new"
        ].join("\n"),
        why: "Enforced stronger sign-in security across all accounts and unified everyday firm operations, client access, timekeeping, navigation, and release updates."
      }
    ].freeze

    def self.run!(organization:, actor: nil)
      importer = DraftImporter.new(
        organization: organization,
        actor: actor || AuditActor.system_job("release_notes:backfill_earlier_changes"),
        publish_staff: true
      )
      importer.import!(ENTRIES)
    end
  end
end
