# frozen_string_literal: true

require "rails_helper"

# p4.01 (#892): the dated, zero-PII, read-only handoff inventory.
RSpec.describe Timekeeping::Cutover::HandoffInventory do
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:employee) { TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) } }
  let(:snapshot) { { "fence_state" => "legacy_only", "native_effective_on" => "2027-01-01", "calendars" => [] } }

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

  def blocker_codes(packet)
    packet.fetch("blockers").pluck("code")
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
      expect(packet["blockers"]).to be_empty
      expect(packet["ready_for_cutover"]).to be(true)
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
  end

  describe "two-service recorded ownership" do
    it "marks the fence as not yet deployed when the seam is absent" do
      packet = inventory

      expect(packet.dig("recorded_ownership", "payroll", "fence")).to eq("seam" => "fence_not_yet_deployed", "recorded" => false)
      expect(packet["blockers"]).to be_empty
    end

    it "blocks when no external snapshot is supplied" do
      packet = inventory(external: nil)

      expect(blocker_codes(packet)).to include("external_ownership_snapshot_missing")
      expect(packet.dig("recorded_ownership", "external")).to eq("supplied" => false)
    end

    it "blocks an invalid snapshot" do
      expect(blocker_codes(inventory(external: { "fence_state" => "wide_open" }))).to include("external_ownership_snapshot_invalid")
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

      it "accepts matching recorded ownership on both sides" do
        fence_class.row = fence_row(state: "activating_native", generation: 1)
        external = snapshot.merge("fence_state" => "activating_native", "activation_generation" => 1)

        packet = inventory(external: external)

        expect(packet["blockers"]).to be_empty
        expect(packet.dig("recorded_ownership", "payroll", "fence")).to include("state" => "activating_native", "activation_generation" => 1)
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
      expect(packet["ready_for_cutover"]).to be(true)
    end

    it "includes open standalone checks owned by their date and skips paid, voided and printed ones" do
      before_date = in_company { create(:non_employee_check, :with_check_number, company: company, payment_date: Date.new(2026, 12, 20)) }
      after_date = in_company { create(:non_employee_check, :with_check_number, company: company, payment_date: Date.new(2027, 1, 20)) }
      in_company do
        create(:non_employee_check, :with_check_number, company: company, voided: true, voided_at: Time.current, void_reason: "Spec")
        create(:non_employee_check, :with_check_number, company: company, printed_at: Time.current)
      end

      rows = inventory.dig("open_payable_items", "items").select { |row| row["kind"] == "prepared_standalone_check" }.index_by { |row| row["id"] }

      expect(rows.keys).to contain_exactly(before_date.id, after_date.id)
      expect(rows[before_date.id]["owner_system"]).to eq("legacy_last_payroll")
      expect(rows[after_date.id]["owner_system"]).to eq("native_payroll")
    end

    it "assigns open late-correction dispositions and drops delivered ones" do
      period = build_period(Date.new(2026, 12, 1), Date.new(2026, 12, 15), status: "committed", committed_at: Time.current)
      approver = create(:user, organization: organization, company: company)
      seal = in_company do
        PayrollSourceSeal.create!(company: company, pay_period: period, stage: "staff_approval", sealed_at: Time.current,
          payable_revision_digest: "a" * 64, source_digest: "b" * 64, spanning_started_on: period.start_date,
          spanning_ended_on: period.end_date, material_ended_on: period.end_date)
      end
      disposition = lambda do |deliver_by|
        in_company do
          PayrollLateCorrectionDisposition.create!(company: company, pay_period: period, payroll_source_seal: seal,
            base_source_digest: SecureRandom.hex(32), observed_source_digest: SecureRandom.hex(32), paying_path: "next_regular_payroll",
            deliver_by: deliver_by, reason: "Spec late correction reason", approved_by: approver, approved_at: Time.current)
        end
      end
      legacy_due = disposition.call(Date.new(2026, 12, 28))
      native_due = disposition.call(Date.new(2027, 1, 20))

      rows = inventory.dig("open_payable_items", "items").select { |row| row["kind"] == "late_correction_disposition" }.index_by { |row| row["id"] }

      expect(rows[legacy_due.id]).to include("owner_system" => "legacy_last_payroll", "paying_path_count" => 1)
      expect(rows[native_due.id]).to include("owner_system" => "native_payroll", "paying_path" => "next_regular_payroll")
    end

    it "lists unpaid and held external batch obligations but not issued ones" do
      period = build_period(Date.new(2026, 12, 16), Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)
      source = in_company { create(:time_tracking_source, company: company, source_type: "aire_services") }
      imports = %w[committed payment_failed payment_issued].to_h do |status|
        record = in_company do
          create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
            company_id: company.id, status: "applied", applied_at: Time.current, source_processing_status: status,
            start_date: period.start_date, end_date: period.end_date,
            external_batch_id: "BATCH-#{status}", external_batch_checksum: Digest::SHA256.hexdigest(status),
            source_payload_hash: Digest::SHA256.hexdigest(status))
        end
        [ status, record ]
      end

      rows = inventory.dig("open_payable_items", "items").select { |row| row["kind"] == "external_batch_obligation" }.index_by { |row| row["id"] }

      expect(rows.keys).to contain_exactly(imports["committed"].id, imports["payment_failed"].id)
      expect(rows[imports["committed"].id]).to include("state" => "unpaid", "owner_system" => "legacy_last_payroll")
      expect(rows[imports["payment_failed"].id]["state"]).to eq("held")
    end

    it "blocks an item whose period is claimed by both paying paths" do
      period = build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      build_item(period)
      in_company do
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
          company_id: company.id, status: "applied", applied_at: Time.current)
      end

      packet = inventory
      item = packet.dig("open_payable_items", "items").find { |row| row["kind"] == "uncommitted_payroll_run" }

      expect(item).to include("paying_path_count" => 2, "owner_system" => nil, "claims" => %w[legacy_last_payroll native_payroll])
      expect(blocker_codes(packet)).to include("paying_path_conflict")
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
      expect(inventory["native_activity"]).to eq("native_punches_on_or_after_effective_date" => 0, "open_native_shifts" => 0)
    end
  end

  describe "read-only guarantee" do
    it "persists nothing and refuses a write attempted while it runs" do
      build_period(Date.new(2027, 1, 1), Date.new(2027, 1, 15))
      before = Timekeeping::Cutover::RecoveryVerifier::Fingerprint.capture(company)

      packet = inventory

      expect(Timekeeping::Cutover::RecoveryVerifier::Fingerprint.capture(company)).to eq(before)
      expect(packet["ready_for_cutover"]).to be(true)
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
