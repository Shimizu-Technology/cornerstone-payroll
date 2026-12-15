# frozen_string_literal: true

require "rails_helper"

# p4.01 (#892): the dated, zero-PII, read-only handoff inventory.
RSpec.describe Timekeeping::Cutover::HandoffInventory do
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:employee) { TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) } }
  let(:snapshot) { { "fence_state" => "legacy_only", "native_effective_on" => "2027-01-01", "calendars" => [] } }

  # The seam's "not yet deployed" path stays the contract for a Payroll
  # without p3.16, so these examples keep reading it with the model hidden.
  # The deployed context below stubs it, and :real_fence examples use the
  # real p3.16 model and table.
  before do |example|
    hide_const("TimekeepingPeriodOwnershipFence") unless example.metadata[:real_fence]
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def build_period(start_on, end_on, **attrs)
    in_company do
      create(:pay_period, company: company, start_date: start_on, end_date: end_on, pay_date: end_on + 5.days, **attrs)
    end
  end

  def build_item(period, **attrs)
    worker = TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) }
    in_company do
      create(:payroll_item, pay_period: period, employee: worker, company: company, gross_pay: 100, net_pay: 80, **attrs)
    end
  end

  def inventory(external: snapshot, on: effective_on)
    in_company do
      described_class.new(company: company, native_effective_on: on, external_ownership_snapshot: external).call
    end
  end

  # Every blocker code except the undeployed-fence one, which every example
  # here would otherwise repeat. Examples about it read packet["blockers"].
  def blocker_codes(packet)
    packet.fetch("blockers").pluck("code") - [ "fence_not_deployed" ]
  end

  describe "validation" do
    it "rejects an unparsable native effective date" do
      expect { described_class.new(company: company, native_effective_on: "soon") }.to raise_error(ArgumentError, /YYYY-MM-DD/)
    end

    it "accepts an ISO date string" do
      expect(inventory(on: "2027-01-01")["native_effective_on"]).to eq("2027-01-01")
    end
  end

  describe "period classification" do
    it "classifies legacy, native and boundary-spanning periods and fails closed on the boundary" do
      legacy = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)
      native = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      boundary = build_period(Date.new(2026, 12, 24), Date.new(2027, 1, 7))

      packet = inventory

      expect(packet.dig("periods", "counts")).to eq(
        "legacy_period" => 1, "native_period" => 1, "boundary_spanning" => 1
      )
      detail = packet.dig("periods", "detail").index_by { |row| row["pay_period_id"] }
      expect(detail[legacy.id]).to include("classification" => "legacy_period", "last_legacy_period" => true)
      expect(detail[native.id]["classification"]).to eq("native_period")
      expect(detail[boundary.id]["classification"]).to eq("boundary_spanning")
      expect(packet["blockers"]).to include(a_hash_including("code" => "boundary_spanning_period", "subject_id" => boundary.id.to_s))
      expect(packet["ready_for_cutover"]).to be(false)
    end

    it "treats a period ending the day before the effective date as legacy and one starting on it as native" do
      build_period(Date.new(2026, 12, 17), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)
      build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))

      expect(inventory.dig("periods", "counts")).to include("legacy_period" => 1, "native_period" => 1, "boundary_spanning" => 0)
    end
  end

  describe "precreated drafts" do
    it "lists a plain precreated draft without blocking" do
      draft = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))

      packet = inventory

      expect(packet["precreated_drafts"]).to contain_exactly(
        a_hash_including("pay_period_id" => draft.id, "status" => "draft", "external_import_count" => 0,
          "has_published_calendar" => false)
      )
      expect(blocker_codes(packet)).to be_empty
    end

    it "blocks a precreated draft that carries an external import" do
      draft = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      in_company do
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        create(:time_tracking_import, pay_period: draft, time_tracking_source: source, company_id: company.id)
      end

      packet = inventory

      expect(blocker_codes(packet)).to include("precreated_draft_has_external_import")
      expect(packet["precreated_drafts"].first["external_import_count"]).to eq(1)
    end

    it "blocks a precreated draft that carries a published external calendar" do
      draft = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      in_company do
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: draft)
        create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered")
      end

      codes = blocker_codes(inventory)

      expect(codes).to include("precreated_draft_has_published_calendar", "blocked_external_calendar")
    end
  end

  describe "published calendars" do
    def publish(period, status:)
      in_company do
        source = TimeTrackingSource.find_by(company_id: company.id) ||
          create(:time_tracking_source, company: company, source_type: "aire_services")
        calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period)
        publication = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: status)
        [ calendar, publication ]
      end
    end

    it "allows a delivered last-legacy calendar and warns on a pending one" do
      delivered_period = build_period(Date.new(2026, 12, 1), Date.new(2026, 12, 15), status: "committed", committed_at: Time.current)
      pending_period = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31))
      _, delivered = publish(delivered_period, status: "delivered")
      _, pending = publish(pending_period, status: "pending")

      packet = inventory(external: nil)

      rows = packet["published_calendars"].index_by { |row| row["publication_id_ref"] }
      expect(rows[delivered.id]).to include("disposition" => "allowed_last_legacy", "pending" => false)
      expect(rows[pending.id]).to include("disposition" => "allowed_last_legacy", "pending" => true)
      expect(packet["warnings"]).to contain_exactly(a_hash_including("code" => "pending_last_legacy_delivery"))
      expect(blocker_codes(packet)).not_to include("blocked_external_calendar", "pending_delivery_for_native_period")
    end

    it "blocks a pending delivery for a native period" do
      native = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      publish(native, status: "pending")

      expect(blocker_codes(inventory)).to include("pending_delivery_for_native_period")
    end

    context "with publications AIRE never applied" do
      let(:native) { build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15)) }
      let(:calendar) do
        in_company do
          source = create(:time_tracking_source, company: company, source_type: "aire_services")
          create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: native)
        end
      end

      def payload_for(version, cutoff)
        { "schema_version" => "1.0", "start_date" => "2027-01-01", "end_date" => "2027-01-15", "pay_date" => "2027-01-25",
          "cutoff_at" => cutoff, "time_zone" => "Pacific/Guam", "cutoff_days_before" => 7, "schedule_version" => version }
      end

      def failed_publication(version:, cutoff: "2020-01-01T00:00:00+10:00", **attrs)
        in_company do
          create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, schedule_version: version,
            payload: payload_for(version, cutoff), delivery_status: "failed", delivery_attempts: 1, **attrs)
        end
      end

      def state_of(packet, publication)
        packet["published_calendars"].find { |row| row["publication_id_ref"] == publication.id }
      end

      it "does not call rejected, expired or superseded publications pending or blocked" do
        rejected = failed_publication(version: 1, last_response_status: 422, next_delivery_attempt_at: nil)
        expired = failed_publication(version: 2, next_delivery_attempt_at: nil)
        superseded = failed_publication(version: 3, cutoff: "2099-01-01T00:00:00+10:00", next_delivery_attempt_at: nil)
        in_company do
          create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, schedule_version: 4,
            payload: payload_for(4, "2099-01-01T00:00:00+10:00"), delivery_status: "delivered", delivered_at: Time.current,
            next_delivery_attempt_at: nil)
        end

        packet = inventory

        expect(state_of(packet, rejected)).to include("publication_state" => "rejected", "pending" => false, "disposition" => "not_applied")
        expect(state_of(packet, expired)).to include("publication_state" => "expired", "pending" => false, "disposition" => "not_applied")
        expect(state_of(packet, superseded)).to include("publication_state" => "superseded", "pending" => false)
        expect(blocker_codes(packet)).to contain_exactly("blocked_external_calendar", "precreated_draft_has_published_calendar",
          "payroll_calendar_missing_externally")
        expect(packet["blockers"].select { |b| b["code"] == "blocked_external_calendar" }.size).to eq(1)
        expect(packet["warnings"]).to be_empty
      end

      it "does not block a draft whose only calendar publication AIRE never applied" do
        rejected = failed_publication(version: 1, last_response_status: 422, next_delivery_attempt_at: nil)

        packet = inventory

        expect(state_of(packet, rejected)).to include("publication_state" => "rejected", "disposition" => "not_applied")
        expect(packet["precreated_drafts"]).to contain_exactly(a_hash_including("pay_period_id" => native.id, "has_published_calendar" => false))
        expect(blocker_codes(packet)).to be_empty
      end

      it "still blocks a draft whose publication is delivered or pending" do
        failed_publication(version: 1, last_response_status: 422, next_delivery_attempt_at: nil)
        failed_publication(version: 2, cutoff: "2099-01-01T00:00:00+10:00", next_delivery_attempt_at: 1.hour.from_now)

        packet = inventory

        expect(packet["precreated_drafts"].first["has_published_calendar"]).to be(true)
        expect(blocker_codes(packet)).to include("precreated_draft_has_published_calendar")
      end

      it "still treats a failed publication that will be retried as pending" do
        retrying = failed_publication(version: 1, cutoff: "2099-01-01T00:00:00+10:00", next_delivery_attempt_at: 1.hour.from_now)

        packet = inventory

        expect(state_of(packet, retrying)).to include("publication_state" => "pending", "pending" => true)
        expect(blocker_codes(packet)).to include("pending_delivery_for_native_period")
      end
    end
  end

  describe "two-service recorded ownership" do
    it "marks the fence as not yet deployed and is never ready while it is" do
      packet = inventory

      expect(packet.dig("recorded_ownership", "payroll", "fence")).to eq("seam" => "fence_not_yet_deployed", "recorded" => false)
      expect(packet["blockers"].pluck("code")).to eq([ "fence_not_deployed" ])
      expect(packet["ready_for_cutover"]).to be(false)
    end

    it "blocks when no external snapshot is supplied, or an empty one" do
      [ nil, {}, [] ].each do |empty|
        packet = inventory(external: empty)

        expect(blocker_codes(packet)).to include("external_ownership_snapshot_missing")
        expect(packet.dig("recorded_ownership", "external")).to eq("supplied" => false)
        expect(packet["ready_for_cutover"]).to be(false)
      end
    end

    it "never echoes free text from the external snapshot into the packet" do
      sentinel = "Jane Q. Public jane.public@example.test SSN 123-45-6789"
      snapshots = [
        snapshot.merge("calendars" => [ { "external_pay_period_id" => sentinel, "start_date" => "2026-12-01", "schedule_version" => 1 } ]),
        snapshot.merge("calendars" => [ { "external_pay_period_id" => SecureRandom.uuid, "start_date" => sentinel, "schedule_version" => 1 } ]),
        snapshot.merge("calendars" => [ { "external_pay_period_id" => SecureRandom.uuid, "start_date" => "2026-12-01", "schedule_version" => sentinel } ]),
        snapshot.merge("calendars" => sentinel),
        snapshot.merge("source_instance_id" => sentinel),
        snapshot.merge("fence_state" => sentinel),
        snapshot.merge("native_effective_on" => sentinel),
        snapshot.merge("activation_generation" => sentinel)
      ]

      snapshots.each do |external|
        packet = inventory(external: external)

        expect(JSON.generate(packet)).not_to include("Jane", "example.test", "123-45", sentinel)
        expect(packet["ready_for_cutover"]).to be(false)
      end
    end

    it "rejects an array snapshot instead of coercing it" do
      pairs = [ [ "fence_state", "legacy_only" ], [ "calendars", [] ] ]

      [ pairs, [ { "fence_state" => "legacy_only" } ], [ 1, 2 ] ].each do |array|
        packet = inventory(external: array)

        expect(blocker_codes(packet)).to include("external_ownership_snapshot_invalid")
        expect(packet["ready_for_cutover"]).to be(false)
      end
    end

    it "reports a malformed external calendar entry by position only" do
      entry = { "external_pay_period_id" => "not a uuid", "start_date" => "2026-12-01", "schedule_version" => 1 }

      packet = inventory(external: snapshot.merge("calendars" => [ entry ]))

      expect(packet["blockers"]).to include(a_hash_including("code" => "external_calendar_entry_invalid", "subject_id" => "entry_0"))
    end

    it "blocks an invalid snapshot" do
      expect(blocker_codes(inventory(external: { "fence_state" => "wide_open" }))).to include("external_ownership_snapshot_invalid")
      expect(blocker_codes(inventory(external: snapshot.merge("source_instance_id" => "not-a-uuid"))))
        .to include("external_ownership_snapshot_invalid")
      expect(blocker_codes(inventory(external: { "native_effective_on" => "someday" }))).to include("external_ownership_snapshot_invalid")
      expect(blocker_codes(inventory(external: { "activation_generation" => -1 }))).to include("external_ownership_snapshot_invalid")
    end

    it "blocks an external fence that is ahead of a Payroll with no fence" do
      packet = inventory(external: snapshot.merge("fence_state" => "native_active"))

      expect(blocker_codes(packet)).to include("external_fence_ahead_of_payroll")
    end

    it "blocks a different external native effective date" do
      packet = inventory(external: snapshot.merge("native_effective_on" => "2027-01-16"))

      expect(blocker_codes(packet)).to include("external_native_effective_on_mismatch")
    end

    it "reconciles external calendars against Payroll's delivered publications" do
      period = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)
      calendar = in_company do
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period)
      end
      in_company { create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, delivery_status: "delivered") }
      matching = { "external_pay_period_id" => calendar.external_pay_period_id, "start_date" => "2026-12-16", "schedule_version" => 1 }
      unknown = { "external_pay_period_id" => SecureRandom.uuid, "start_date" => "2026-12-01", "schedule_version" => 1 }
      native_calendar = { "external_pay_period_id" => SecureRandom.uuid, "start_date" => "2027-01-01", "schedule_version" => 1 }

      expect(blocker_codes(inventory(external: snapshot.merge("calendars" => [ matching ])))).to be_empty
      expect(blocker_codes(inventory(external: snapshot.merge("calendars" => [ matching.merge("schedule_version" => 2) ]))))
        .to eq([ "calendar_publication_mismatch" ])
      expect(blocker_codes(inventory(external: snapshot.merge("calendars" => [ matching, unknown ]))))
        .to eq([ "external_calendar_unknown_to_payroll" ])
      expect(blocker_codes(inventory(external: snapshot.merge("calendars" => []))))
        .to eq([ "payroll_calendar_missing_externally" ])
      expect(blocker_codes(inventory(external: snapshot.merge("calendars" => [ matching, native_calendar ]))))
        .to include("blocked_external_calendar_reported")
    end

    it "blocks a source instance that differs from the one Payroll pinned" do
      pinned = SecureRandom.uuid
      in_company do
        create(:time_tracking_source, company: company, source_type: "custom", expected_source_instance_id: pinned,
          source_protocol: "payroll_calendar", source_protocol_version: "2.0", identity_verified_at: Time.current)
      end

      expect(blocker_codes(inventory(external: snapshot.merge("source_instance_id" => pinned)))).to be_empty
      expect(blocker_codes(inventory(external: snapshot.merge("source_instance_id" => SecureRandom.uuid))))
        .to include("source_instance_mismatch")
    end

    context "with the real p3.16 fence model", :real_fence do
      include PeriodOwnershipFenceHelpers

      it "reads the fence as deployed, then the recorded row" do
        expect(inventory.dig("recorded_ownership", "payroll", "fence")).to eq("seam" => "deployed", "recorded" => false)
        expect(blocker_codes(inventory)).to include("fence_missing")

        actor = create(:user, role: :org_admin, organization: organization, company: company)
        force_fence!(company, actor, state: "legacy_only", generation: 0, effective_on: effective_on)
        expect(inventory.dig("recorded_ownership", "payroll", "fence"))
          .to include("state" => "legacy_only", "activation_generation" => 0, "native_effective_on" => "2027-01-01")
        expect(blocker_codes(inventory)).not_to include("fence_missing")
      end
    end

    context "when the fence is deployed" do
      let(:fence_class) do
        Class.new do
          class << self
            attr_accessor :row

            def table_exists? = true
            def find_by(*) = row
          end
        end
      end

      def fence_row(state: "legacy_only", generation: 0, on: Date.new(2027, 1, 1))
        Struct.new(:state, :activation_generation, :native_effective_on, :time_tracking_source_id).new(state, generation, on, nil)
      end

      before { stub_const("TimekeepingPeriodOwnershipFence", fence_class) }

      it "blocks when Payroll has no recorded fence" do
        packet = inventory

        expect(blocker_codes(packet)).to include("fence_missing")
        expect(packet.dig("recorded_ownership", "payroll", "fence")).to eq("seam" => "deployed", "recorded" => false)
      end

      let(:pinned) { SecureRandom.uuid }
      let(:source) do
        in_company do
          create(:time_tracking_source, company: company, source_type: "custom", expected_source_instance_id: pinned,
            source_protocol: "payroll_calendar", source_protocol_version: "2.0", identity_verified_at: Time.current)
        end
      end
      let(:full_external) do
        snapshot.merge("fence_state" => "activating_native", "activation_generation" => 1, "source_instance_id" => pinned)
      end

      def recorded_fence(**options)
        fence_class.row = fence_row(state: "activating_native", generation: 1, **options).tap { |row| row.time_tracking_source_id = source.id }
      end

      it "is ready only with complete, matching ownership evidence on both sides" do
        recorded_fence

        packet = inventory(external: full_external)

        expect(packet["blockers"]).to be_empty
        expect(packet["ready_for_cutover"]).to be(true)
        expect(packet.dig("recorded_ownership", "payroll", "fence")).to include("state" => "activating_native", "activation_generation" => 1)
      end

      it "blocks each piece of missing or mismatched evidence" do
        recorded_fence
        { "activation_generation" => "external_generation_missing", "source_instance_id" => "external_source_instance_missing",
          "fence_state" => "external_fence_state_missing", "native_effective_on" => "external_native_effective_on_missing" }
          .each do |key, code|
          packet = inventory(external: full_external.merge("native_effective_on" => "2027-01-01").except(key))

          expect(blocker_codes(packet)).to include(code)
          expect(packet["ready_for_cutover"]).to be(false)
        end
        expect(blocker_codes(inventory(external: full_external.merge("source_instance_id" => SecureRandom.uuid))))
          .to include("source_instance_mismatch")
      end

      it "blocks a fence bound to no source while an active source exists" do
        recorded_fence
        fence_class.row.time_tracking_source_id = nil

        packet = inventory(external: full_external)

        expect(blocker_codes(packet)).to eq([ "fence_source_unbound" ])
        expect(packet["ready_for_cutover"]).to be(false)
      end

      it "blocks a fence with no generation, an unpinned source or another source" do
        fence_class.row = fence_row(state: "activating_native", generation: nil)
        expect(blocker_codes(inventory(external: full_external))).to include("fence_generation_missing", "source_not_pinned")

        recorded_fence
        in_company { create(:time_tracking_source, company: company, source_type: "custom", name: "Other", active: false) }
        fence_class.row.time_tracking_source_id = source.id + 1000
        expect(blocker_codes(inventory(external: full_external))).to include("fence_source_mismatch")
      end

      it "blocks a state, generation or date mismatch between the services" do
        fence_class.row = fence_row(state: "native_active", generation: 1)

        expect(blocker_codes(inventory(external: snapshot.merge("fence_state" => "legacy_only"))))
          .to include("ownership_state_mismatch")
        expect(blocker_codes(inventory(external: snapshot.merge("fence_state" => "native_active", "activation_generation" => 3))))
          .to include("ownership_generation_mismatch")
        expect(blocker_codes(inventory(external: { "native_effective_on" => "2027-01-01" })))
          .to include("external_fence_state_missing")

        fence_class.row = fence_row(on: Date.new(2027, 1, 16))
        expect(blocker_codes(inventory(external: snapshot))).to include("fence_native_effective_on_mismatch")
      end

      it "blocks an unknown recorded fence state" do
        fence_class.row = fence_row(state: "sideways")

        expect(blocker_codes(inventory)).to include("fence_state_unknown")
      end
    end
  end

  describe "open payable items" do
    it "lists every kind of open item with one owner and keeps last-legacy actions" do
      legacy_run = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "approved")
      build_item(legacy_run)
      legacy_committed = build_period(Date.new(2026, 12, 1), Date.new(2026, 12, 15), status: "committed", committed_at: Time.current)
      prepared = build_item(legacy_committed, check_number: "9001", check_prepared_at: Time.current)
      replacement = build_item(legacy_committed, check_number: "9002", replaced_check_number: "9000")
      voided = build_item(legacy_committed, check_number: "9003", voided: true, voided_at: Time.current, void_reason: "Spec void reason")
      native_draft = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      build_item(native_draft)

      packet = inventory
      section = packet.fetch("open_payable_items")
      items = section["items"].index_by { |row| [ row["kind"], row["id"] ] }

      expect(items.fetch([ "prepared_payroll_check", prepared.id ])).to include("owner_system" => "legacy_last_payroll",
        "paying_path_count" => 1, "state" => "prepared")
      expect(items.fetch([ "replacement_payroll_check", replacement.id ])).to include("owner_system" => "legacy_last_payroll")
      expect(items.fetch([ "voided_check_awaiting_replacement", voided.id ])).to include("owner_system" => "legacy_last_payroll",
        "permitted_actions" => [ "replace" ])
      expect(items.fetch([ "uncommitted_payroll_run", legacy_run.id ])).to include(
        "owner_system" => "legacy_last_payroll", "item_count" => 1, "gross_total" => "100.0", "net_total" => "80.0"
      )
      expect(items.fetch([ "uncommitted_payroll_run", native_draft.id ])).to include("owner_system" => "native_payroll")
      expect(section["by_owner"]).to eq("legacy_last_payroll" => 4, "native_payroll" => 1)
      expect(section).to include("all_single_owner" => true, "legacy_actions_intact" => true)
      expect(items.values.select { |row| row["owner_system"] == "legacy_last_payroll" })
        .to all(include("actions_closed_by_handoff" => []))
      expect(blocker_codes(packet)).to be_empty
    end

    describe "check lifecycle" do
      let(:committed) { build_period(Date.new(2026, 12, 1), Date.new(2026, 12, 15), status: "committed", committed_at: Time.current) }

      def check_event(item, type, number: item.check_number, details: {})
        in_company do
          CheckEvent.create!(payroll_item: item, company_id: company.id, event_type: type, check_number: number,
            effective_on: Date.current, reason: "Spec check event", details: details)
        end
      end

      def instrument_rows
        inventory.dig("open_payable_items", "items").index_by { |row| row["id"] }
          .select { |_, row| row["kind"].include?("check") }
      end

      it "lists a printed check that was never delivered, and drops it once delivered" do
        printed = build_item(committed, check_number: "9401", check_printed_at: Time.current)
        delivered = build_item(committed, check_number: "9402", check_printed_at: Time.current)
        check_event(delivered, "delivered")

        rows = instrument_rows

        expect(rows.keys).to eq([ printed.id ])
        expect(rows[printed.id]).to include("kind" => "printed_payroll_check", "state" => "printed", "owner_system" => "legacy_last_payroll")
      end

      it "treats a delivered event for an older check number as no delivery of the current one" do
        item = build_item(committed, check_number: "9411", check_printed_at: Time.current)
        check_event(item, "delivered", number: "9410")

        expect(instrument_rows.keys).to eq([ item.id ])
      end

      it "lists a reprint under a new number as an open replacement instrument" do
        reprinted = build_item(committed, check_number: "9421", reprint_of_check_number: "9420")
        printed_reissue = build_item(committed, check_number: "9423", replaced_check_number: "9422", check_printed_at: Time.current)

        rows = instrument_rows

        expect(rows[reprinted.id]).to include("kind" => "replacement_payroll_check", "reissue" => "reprinted", "state" => "unprinted")
        expect(rows[printed_reissue.id]).to include("kind" => "replacement_payroll_check", "reissue" => "replaced", "state" => "printed")
      end

      it "does not assume every void needs a replacement" do
        retained = build_item(committed, check_number: "9431", voided: true, voided_at: Time.current, void_reason: "Spec retained void")
        check_event(retained, "voided", details: { "payroll_obligation_retained" => true })
        released = build_item(committed, check_number: "9432", voided: true, voided_at: Time.current, void_reason: "Spec released void")
        check_event(released, "voided", details: { "payroll_obligation_retained" => false })
        unrecorded = build_item(committed, check_number: "9433", voided: true, voided_at: Time.current, void_reason: "Spec unrecorded void")
        reversed = build_item(committed, check_number: "9434", voided: true, voided_at: Time.current, void_reason: "Spec reversed void",
          payroll_reversed_at: Time.current, payroll_reversal_reason: "Spec reversal",
          payroll_reversed_by_id: create(:user, organization: organization, company: company).id)

        packet = inventory
        rows = packet.dig("open_payable_items", "items").select { |row| row["kind"] == "voided_check_awaiting_replacement" }.index_by { |row| row["id"] }

        expect(rows.keys).to contain_exactly(retained.id, unrecorded.id)
        expect(rows.keys).not_to include(released.id, reversed.id)
        expect(packet.dig("open_payable_items", "voids_without_open_obligation")).to eq(1)
      end

      it "uses the latest void event for the current check number" do
        item = build_item(committed, check_number: "9441", voided: true, voided_at: Time.current, void_reason: "Spec later void")
        check_event(item, "voided", details: { "payroll_obligation_retained" => true })
        check_event(item, "voided", details: { "payroll_obligation_retained" => false })

        expect(inventory.dig("open_payable_items", "voids_without_open_obligation")).to eq(1)
        expect(instrument_rows).to be_empty
      end
    end

    it "includes open standalone checks owned by their date, printed ones too, and skips voided ones" do
      before_date = in_company { create(:non_employee_check, :with_check_number, company: company, payment_date: Date.new(2026, 12, 20)) }
      after_date = in_company { create(:non_employee_check, :with_check_number, company: company, payment_date: Date.new(2027, 1, 20)) }
      printed = in_company do
        create(:non_employee_check, :with_check_number, company: company, printed_at: Time.current, payment_date: Date.new(2026, 12, 21))
      end
      in_company do
        create(:non_employee_check, :with_check_number, company: company, voided: true, voided_at: Time.current, void_reason: "Spec")
      end

      rows = inventory.dig("open_payable_items", "items").select { |row| row["kind"].end_with?("standalone_check") }.index_by { |row| row["id"] }

      expect(rows.keys).to contain_exactly(before_date.id, after_date.id, printed.id)
      expect(rows[before_date.id]).to include("owner_system" => "legacy_last_payroll", "kind" => "prepared_standalone_check",
        "paying_paths" => [ "standalone_check:#{before_date.id}" ])
      expect(rows[after_date.id]["owner_system"]).to eq("native_payroll")
      expect(rows[printed.id]).to include("kind" => "printed_standalone_check", "state" => "printed")
    end

    it "assigns a late correction to its linked paying payroll, and blocks one with no executable path" do
      period = build_period(Date.new(2026, 12, 1), Date.new(2026, 12, 15), status: "committed", committed_at: Time.current)
      legacy_target = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31))
      native_target = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      voided_target = build_period(Date.new(2027, 1, 16), Date.new(2027, 1, 31), status: "committed", committed_at: 1.day.ago,
        correction_status: "voided", voided_at: Time.current, void_reason: "Spec voided target")
      approver = create(:user, organization: organization, company: company)
      seal = in_company do
        PayrollSourceSeal.create!(company: company, pay_period: period, stage: "staff_approval", sealed_at: Time.current,
          payable_revision_digest: "a" * 64, source_digest: "b" * 64, spanning_started_on: period.start_date,
          spanning_ended_on: period.end_date, material_ended_on: period.end_date)
      end
      disposition = lambda do |target|
        in_company do
          PayrollLateCorrectionDisposition.create!(company: company, pay_period: period, payroll_source_seal: seal,
            base_source_digest: SecureRandom.hex(32), observed_source_digest: SecureRandom.hex(32), paying_path: "next_regular_payroll",
            deliver_by: Date.new(2026, 12, 28), reason: "Spec late correction reason", approved_by: approver,
            approved_at: Time.current, target_pay_period: target)
        end
      end
      to_legacy = disposition.call(legacy_target)
      to_native = disposition.call(native_target)
      unlinked = disposition.call(nil)
      to_voided = disposition.call(voided_target)

      packet = inventory
      rows = packet.dig("open_payable_items", "items").select { |row| row["kind"] == "late_correction_disposition" }.index_by { |row| row["id"] }

      expect(rows[to_legacy.id]).to include("owner_system" => "legacy_last_payroll", "paying_path_count" => 1,
        "paying_paths" => [ "payroll_run:#{legacy_target.id}" ])
      expect(rows[to_native.id]).to include("owner_system" => "native_payroll", "paying_path" => "next_regular_payroll")
      expect(rows[unlinked.id]).to include("owner_system" => nil, "paying_path_count" => 0, "paying_paths" => [])
      expect(rows[to_voided.id]).to include("owner_system" => nil, "paying_path_count" => 0)
      expect(packet["blockers"]).to include(
        a_hash_including("code" => "missing_executable_paying_path", "subject_id" => unlinked.id.to_s),
        a_hash_including("code" => "missing_executable_paying_path", "subject_id" => to_voided.id.to_s)
      )
      expect(packet["ready_for_cutover"]).to be(false)
    end

    describe "external batches" do
      let(:period) { build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current) }
      let(:source) { in_company { create(:time_tracking_source, company: company, source_type: "aire_services") } }

      def applied_import(tag, **attrs)
        in_company do
          create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
            company_id: company.id, status: "applied", applied_at: Time.current,
            start_date: period.start_date, end_date: period.end_date, external_batch_id: "BATCH-#{tag}",
            external_batch_checksum: Digest::SHA256.hexdigest(tag), source_payload_hash: Digest::SHA256.hexdigest(tag), **attrs)
        end
      end

      def batch_rows(kind)
        inventory.dig("open_payable_items", "items").select { |row| row["kind"] == kind }.index_by { |row| row["id"] }
      end

      it "lists unpaid and held obligations but not issued ones" do
        imports = %w[committed payment_failed payment_issued].to_h { |status| [ status, applied_import(status, source_processing_status: status) ] }

        rows = batch_rows("external_batch_obligation")

        expect(rows.keys).to contain_exactly(imports["committed"].id, imports["payment_failed"].id)
        expect(rows[imports["committed"].id]).to include("state" => "unpaid", "owner_system" => "legacy_last_payroll",
          "paying_paths" => [ "external_import:#{imports['committed'].id}" ])
        expect(rows[imports["payment_failed"].id]["state"]).to eq("held")
      end

      it "lists an applied batch still awaiting its first acknowledgement, until one is delivered" do
        waiting = applied_import("waiting")
        acknowledged = applied_import("acked")
        in_company do
          AirePayrollAcknowledgement.record!(time_tracking_import: acknowledged, status: "imported", occurred_at: Time.current)
            .update!(delivered_at: Time.current)
        end

        rows = batch_rows("external_batch_obligation")

        expect(rows.keys).to eq([ waiting.id ])
        expect(rows[waiting.id]).to include("state" => "awaiting_acknowledgement", "owner_system" => "legacy_last_payroll")
      end

      it "keeps a batch whose only acknowledgement was never delivered" do
        stuck = applied_import("stuck")
        in_company { AirePayrollAcknowledgement.record!(time_tracking_import: stuck, status: "imported", occurred_at: Time.current) }

        expect(batch_rows("external_batch_obligation").keys).to eq([ stuck.id ])
      end

      it "lists held exclusions with a count and total hours and no reasons" do
        exclusions = [ { "reason" => "Spec private reason", "held_total_hours" => "4.5" },
                       { "reason" => "Spec other reason", "held_total_hours" => "0.0" },
                       { "reason" => "Spec third reason", "held_total_hours" => "1.25" } ]
        held = applied_import("held", source_processing_status: "payment_issued", processed_payload: { "exclusions" => exclusions })
        applied_import("clean", source_processing_status: "payment_issued")

        rows = batch_rows("external_batch_held_exclusion")

        expect(rows.keys).to eq([ held.id ])
        expect(rows[held.id]).to include("held_exclusion_count" => 2, "held_hours" => "5.75", "state" => "held",
          "owner_system" => "legacy_last_payroll")
        expect(JSON.generate(inventory)).not_to include("Spec private reason")
      end
    end

    it "blocks an item whose period has a second executable paying path, by record id" do
      period = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      build_item(period)
      import = in_company do
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
          company_id: company.id, status: "applied", applied_at: Time.current, source_processing_status: "payment_issued")
      end

      packet = inventory
      item = packet.dig("open_payable_items", "items").find { |row| row["kind"] == "uncommitted_payroll_run" }

      expect(item).to include("paying_path_count" => 2, "owner_system" => nil,
        "paying_paths" => [ "external_import:#{import.id}", "payroll_run:#{period.id}" ])
      expect(blocker_codes(packet)).to include("paying_path_conflict")
      expect(packet.dig("open_payable_items", "all_single_owner")).to be(false)
    end

    context "with a demo company that can authorize native pay" do
      let(:company) do
        create(:company, organization: organization, name: "Demo Cutover Kitchen", payroll_environment: "live", demo: true,
          subdomain_slug: "cutover-demo-#{SecureRandom.hex(3)}",
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cutover-demo" })
      end

      it "blocks a last-legacy item that a native application also claims" do
        period = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "approved")
        build_item(period)
        application = in_company do
          user = create(:user, organization: organization, company: company)
          authorization = NativeTimePayAuthorization.create!(company: company, starts_on: Date.new(2026, 12, 1), reason: "Spec native pay",
            authorized_by: user, authorized_at: Time.current)
          NativeTimePayApplication.create!(company: company, pay_period: period, native_time_pay_authorization: authorization,
            idempotency_key: "spec-key-#{SecureRandom.hex(4)}", request_fingerprint: "a" * 64, manifest_digest: "b" * 64,
            source_digest: "c" * 64, payable_revision_digest: "d" * 64, employee_count: 1, day_count: 1, applied_by: user,
            applied_at: Time.current)
        end

        item = inventory.dig("open_payable_items", "items").find { |row| row["kind"] == "uncommitted_payroll_run" }

        expect(item["paying_paths"]).to eq([ "native_application:#{application.id}", "payroll_run:#{period.id}" ])
        expect(item["owner_system"]).to be_nil
      end
    end

    it "blocks an open item inside a boundary-spanning period as ownerless" do
      boundary = build_period(Date.new(2026, 12, 24), Date.new(2027, 1, 7))
      build_item(boundary)

      expect(blocker_codes(inventory)).to include("open_item_without_owner", "boundary_spanning_period")
    end
  end

  describe "the packet" do
    it "is deterministic with a SHA-256 digest over its contents" do
      build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)

      first = inventory
      second = inventory

      expect(first).to eq(second)
      expect(first["digest"]).to match(/\A[0-9a-f]{64}\z/)
      expect(first["digest"]).to eq(TimeTracking::CanonicalPayload.checksum(first.except("digest")))
      changed = inventory(on: Date.new(2027, 1, 16))
      expect(changed["digest"]).not_to eq(first["digest"])
    end

    it "carries no personal data" do
      period = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "approved")
      worker = build_item(period, check_number: "9101").employee
      in_company { create(:non_employee_check, :with_check_number, company: company, payment_date: Date.new(2026, 12, 20)) }

      json = JSON.generate(inventory)

      [ worker.first_name, worker.last_name, worker.email, "9101", "Guam Department of Revenue" ].compact.each do |value|
        expect(json).not_to include(value.to_s)
      end
    end

    it "is serialisable JSON with only plain values" do
      build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))

      expect(JSON.parse(JSON.generate(inventory))).to eq(inventory.deep_stringify_keys)
    end

    it "reports native activity without blocking" do
      expect(inventory["native_activity"]).to eq(
        "native_punches_on_or_after_effective_date" => 0, "open_native_shifts" => 0,
        "in_flight" => { "open_shifts" => 0, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0, "unhandled" => 0 }
      )
    end
  end

  describe "read-only guarantee" do
    it "persists nothing and refuses a write attempted while it runs" do
      build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      before = Timekeeping::Cutover::RecoveryVerifier::Fingerprint.capture(company)

      packet = inventory

      expect(Timekeeping::Cutover::RecoveryVerifier::Fingerprint.capture(company)).to eq(before)
      expect(blocker_codes(packet)).to be_empty
      expect(ActiveRecord::Base.connection.select_value("SHOW transaction_read_only")).to eq("off")
    end

    it "makes the database refuse writes inside its transaction" do
      in_company do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("SET LOCAL transaction_read_only = on")
          expect { create(:pay_period, company: company) }.to raise_error(ActiveRecord::StatementInvalid, /read-only/)
          raise ActiveRecord::Rollback
        end
      end
    end
  end

  describe "the fence seam" do
    it "reports not deployed when the constant exists but its table does not" do
      stub_const("TimekeepingPeriodOwnershipFence", Class.new { def self.table_exists? = false })

      expect(described_class::FenceSeam.deployed?).to be(false)
      expect(inventory.dig("recorded_ownership", "payroll", "fence", "seam")).to eq("fence_not_yet_deployed")
    end
  end
end
