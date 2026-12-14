# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "Timekeeping::StaffTimeHistory bulk accept unassigned_time" do
  let(:organization) { create(:organization) }
  let(:company) { demo_company_for(organization, "sth-bulk") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company) }
  let(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") } }

  before do
    refresh_practice_choices!(company)
    link_tax_staff!(company, 501, employee: employee, actor: admin)
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def import_mixed_history!
    export_row = {
      "public_id" => "exp-bulk-1", "export_type" => "payroll_hours_pdf", "checksum" => "a" * 64, "state" => "active",
      "readiness_status" => "complete", "protects_entries" => true, "start_date" => "2026-03-01", "end_date" => "2026-03-15",
      "generated_at" => "2026-03-16T09:00:00+10:00", "entry_ids" => [ 1, 999 ], "summary" => { "total_hours" => 2.5 }
    }
    chunks = [
      history_chunk(
        "tax-bulk-1", 0,
        entries: [
          history_entry(1, "client_id" => 2),
          history_entry(2, "client_id" => nil, "category_id" => nil, "task_id" => nil),
          history_entry(3, "client_id" => nil, "category_id" => nil, "task_id" => nil),
          history_entry(4, "client_id" => nil, "category_id" => nil, "task_id" => nil),
          history_entry(5, "hours" => 3.0, "allocations" => [ { "id" => 13, "hours" => 2.0, "client_id" => 2 } ]),
          history_entry(6, "client_id" => 77)
        ],
        exports: [ export_row ],
        practice_references: [ { "kind" => "tax_return", "id" => 701, "entry_id" => 404 } ]
      )
    ]
    import_history!(company, admin, *history_export(chunks, export_id: "tax-bulk-1"))
  end

  def items(kind = nil)
    in_company do
      scope = TimekeepingHistoryReconciliationItem.where(company_id: company.id)
      scope = scope.where(kind: kind) if kind
      scope.order(:id).to_a
    end
  end

  describe Timekeeping::StaffTimeHistory::Disposition do
    let(:service) { described_class.new(company: company, actor: admin) }

    it "bulk accepts only open unassigned_time items, writes one bounded audit row, and never touches other kinds or statuses" do
      latest = import_mixed_history!
      unassigned = items("unassigned_time")
      expect(unassigned.length).to eq(3)

      # Pre-resolve one unassigned_time item and clear another via a custom item row to prove neither is touched.
      in_company { service.record!(item_id: unassigned.first.id, disposition: "exclude", reason: "Prior individual decision") }
      cleared_item = in_company do
        TimekeepingHistoryReconciliationItem.create!(
          company: company, source_instance: Timekeeping::StaffTimeHistory::SOURCE,
          kind: "unassigned_time", subject_key: "entry:888", source_entry_id: 888, status: "cleared",
          detail: { "minutes" => 60, "work_date" => "2026-03-01" }, first_import: latest, last_import: latest
        )
      end

      open_unassigned = unassigned[1..]
      pay_rows_before = in_company { [ DailyTimeRecord.count, TimekeepingShift.count, TimekeepingTimeOnlyEntry.count ] }

      result = in_company do
        service.bulk_accept_unassigned!(reason: "  Legacy internal admin entries without a client  ", expected_count: 2)
      end

      expected_sha = Digest::SHA256.hexdigest(open_unassigned.map(&:id).sort.join(","))
      expect(result).to eq(
        resolved_count: 2,
        item_ids_sha256: expected_sha,
        disposition: "accept_as_is",
        kind: "unassigned_time",
        reason: "Legacy internal admin entries without a client"
      )

      open_unassigned.each do |item|
        expect(in_company { item.reload }).to have_attributes(
          status: "resolved",
          disposition: "accept_as_is",
          disposition_reason: "Legacy internal admin entries without a client",
          disposed_by_user_id: admin.id
        )
      end

      # Prior resolved item and cleared item stay untouched.
      expect(in_company { unassigned.first.reload }).to have_attributes(
        status: "resolved", disposition: "exclude", disposition_reason: "Prior individual decision"
      )
      expect(in_company { cleared_item.reload }).to have_attributes(status: "cleared", disposition: nil)

      # All non-unassigned_time items stay open.
      %w[split_mismatch orphan_reference export_entry_missing unmapped_client].each do |kind|
        expect(items(kind).map(&:status)).to all(eq("open")), "expected #{kind} to remain open"
      end

      # Single structured audit row (bounded hash/length only; no free-text reason copied into audit_logs.metadata).
      expected_reason = "Legacy internal admin entries without a client"
      audit = AuditLog.where(action: "timekeeping_staff_time_history#bulk_accept_unassigned").sole
      expect(audit).to have_attributes(record_type: "TimekeepingHistoryImport", record_id: latest.id, company_id: company.id)
      expect(audit.metadata).to include(
        "source" => "cornerstone_tax",
        "kind" => "unassigned_time",
        "disposition" => "accept_as_is",
        "resolved_count" => 2,
        "expected_count" => 2,
        "item_ids_sha256" => expected_sha,
        "first_item_id" => open_unassigned.map(&:id).min,
        "last_item_id" => open_unassigned.map(&:id).max,
        "reason_sha256" => Digest::SHA256.hexdigest(expected_reason),
        "reason_length" => expected_reason.length
      )
      expect(audit.metadata).not_to have_key("reason")

      # Nothing becomes approved or payable time.
      expect(in_company { [ DailyTimeRecord.count, TimekeepingShift.count, TimekeepingTimeOnlyEntry.count ] }).to eq(pay_rows_before)
    end

    it "fails closed with unassigned_count_changed when expected_count differs from the live open count" do
      import_mixed_history!

      expect { in_company { service.bulk_accept_unassigned!(reason: "Legacy admin time", expected_count: 2) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) do |error|
          expect(error.code).to eq("unassigned_count_changed")
          expect(error.details).to eq(expected_count: 2, actual_count: 3)
        end

      expect(items("unassigned_time").map(&:status)).to all(eq("open"))
      expect(AuditLog.where(action: "timekeeping_staff_time_history#bulk_accept_unassigned")).to be_empty
    end

    it "supports targeting an explicit subset of item_ids and fails closed on any kind, status, company, or count mismatch" do
      import_mixed_history!
      unassigned = items("unassigned_time")
      split_item = items("split_mismatch").sole
      orphan_item = items("orphan_reference").sole
      export_missing_item = items("export_entry_missing").sole

      # Rejects non-unassigned_time kinds without touching anything.
      [ split_item, orphan_item, export_missing_item ].each do |other|
        expect do
          in_company { service.bulk_accept_unassigned!(reason: "Bad target", expected_count: 2, item_ids: [ unassigned.first.id, other.id ]) }
        end.to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("invalid_item_kind") }
      end
      expect(items("unassigned_time").map(&:status)).to all(eq("open"))

      # Rejects unknown/foreign company item IDs.
      expect do
        in_company { service.bulk_accept_unassigned!(reason: "Missing", expected_count: 2, item_ids: [ unassigned.first.id, unassigned.last.id + 9999 ]) }
      end.to raise_error(Timekeeping::StaffTimeHistory::NotFoundError) { |error| expect(error.code).to eq("item_not_found") }

      # Rejects empty, malformed, duplicate item_ids.
      [ [], "123", [ "1abc" ], [ unassigned.first.id, unassigned.first.id ] ].each do |bad|
        expect do
          in_company { service.bulk_accept_unassigned!(reason: "Bad ids", expected_count: 1, item_ids: bad) }
        end.to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("invalid_item_ids") }
      end

      # Rejects count mismatch on subset.
      expect do
        in_company { service.bulk_accept_unassigned!(reason: "Wrong count", expected_count: 3, item_ids: [ unassigned[0].id, unassigned[1].id ]) }
      end.to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.code).to eq("unassigned_count_changed") }

      # Succeeds on valid subset of 2 out of 3 open unassigned_time items.
      result = in_company do
        service.bulk_accept_unassigned!(reason: "First batch", expected_count: 2, item_ids: [ unassigned[1].id, unassigned[0].id ])
      end
      expect(result[:resolved_count]).to eq(2)
      expect(in_company { unassigned[0].reload.status }).to eq("resolved")
      expect(in_company { unassigned[1].reload.status }).to eq("resolved")
      expect(in_company { unassigned[2].reload.status }).to eq("open")

      # Rejects already-resolved item ID in a second subset call.
      expect do
        in_company { service.bulk_accept_unassigned!(reason: "Repeat", expected_count: 2, item_ids: [ unassigned[0].id, unassigned[2].id ]) }
      end.to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.code).to eq("item_not_open") }
      expect(in_company { unassigned[2].reload.status }).to eq("open")
    end

    it "validates reason and expected_count and refuses View As, non-practice companies, and switched-off modules" do
      import_mixed_history!

      [ nil, "", "   ", "\u00A0", "\u3000", "\u00A0 \u3000", { note: "x" }, [ "x" ], "a" * 501 ].each do |bad_reason|
        expect { in_company { service.bulk_accept_unassigned!(reason: bad_reason, expected_count: 3) } }
          .to raise_error(Timekeeping::StaffTimeHistory::ValidationError)
      end

      [ nil, 0, -1, "0", "1abc", 1.5, true, [] ].each do |bad_count|
        expect { in_company { service.bulk_accept_unassigned!(reason: "Valid", expected_count: bad_count) } }
          .to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("invalid_expected_count") }
      end

      # View As refusal
      allow(Current).to receive(:view_as_grant).and_return(Object.new)
      expect { in_company { service.bulk_accept_unassigned!(reason: "Valid", expected_count: 3) } }
        .to raise_error(ActiveRecord::ReadOnlyError)
      allow(Current).to receive(:view_as_grant).and_call_original

      # Non-practice company refusal
      other = demo_company_for(organization, "sth-bulk-other")
      enable_phone_clock!(other)
      expect do
        TenantScope.with_company(other.id) do
          described_class.new(company: other, actor: admin).bulk_accept_unassigned!(reason: "Valid", expected_count: 1)
        end
      end.to raise_error(Timekeeping::PracticeChoices::NotPracticeCompany)

      # Switched-off module refusal
      in_company do
        open_switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: open_switch.id, reason: "Test")
      end
      expect { in_company { service.bulk_accept_unassigned!(reason: "Valid", expected_count: 3) } }
        .to raise_error(ModuleSwitch::Off)

      expect(items("unassigned_time").map(&:status)).to all(eq("open"))
    end
  end

  describe "StaffTimeHistoryTask.bulk_accept_unassigned" do
    before(:all) do
      Rails.application.load_tasks unless Rake::Task.task_defined?("staff_time_history:bulk_accept_unassigned")
    end

    let(:base_env) do
      {
        "COMPANY_ID" => company.id.to_s,
        "EXPECTED_COMPANY_NAME" => company.name,
        "EXPECTED_COUNT" => "3",
        "REASON" => "Legacy internal admin entries before client tracking"
      }
    end

    it "prints and flushes DB target before the first DB query, runs dry-run by default without modifying any items, and reports count mismatches" do
      import_mixed_history!

      output = StringIO.new
      printed_before_query = nil
      allow(Company).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
        printed_before_query = output.string.dup
        original.call(*args, **kwargs)
      end

      dry = StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env, target_io: output)
      expect(printed_before_query).to include("Database target: #{StaffTimeHistoryTask.database_target}")
      expect(dry).to include(
        apply: false,
        company_id: company.id,
        kind: "unassigned_time",
        disposition: "accept_as_is",
        expected_count: 3,
        actual_count: 3,
        count_matches: true
      )
      expect(dry[:database_target]).to be_present
      expect(dry[:item_ids_sha256]).to match(/\A[0-9a-f]{64}\z/)
      expect(items("unassigned_time").map(&:status)).to all(eq("open"))
      expect(AuditLog.where(action: "timekeeping_staff_time_history#bulk_accept_unassigned")).to be_empty

      mismatch = StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env.merge("EXPECTED_COUNT" => "2"), target_io: StringIO.new)
      expect(mismatch).to include(apply: false, expected_count: 2, actual_count: 3, count_matches: false)
    end

    it "refuses mismatched company name or unauthorized actors and applies when authorized with APPLY=true" do
      import_mixed_history!
      CompanyAssignment.create!(user: accountant, company: company)

      expect { StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env.merge("EXPECTED_COMPANY_NAME" => "Wrong Name"), target_io: StringIO.new) }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.code).to eq("company_name_mismatch") }

      expect { StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env.merge("APPLY" => "true", "ACTOR_USER_ID" => accountant.id.to_s), target_io: StringIO.new) }
        .to raise_error(Timekeeping::StaffTimeHistory::Error) { |error| expect(error.code).to eq("actor_unauthorized") }

      inactive_admin = create(:user, role: :org_admin, organization: organization, company: company, active: false)
      expect { StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env.merge("APPLY" => "true", "ACTOR_USER_ID" => inactive_admin.id.to_s), target_io: StringIO.new) }
        .to raise_error(Timekeeping::StaffTimeHistory::Error) { |error| expect(error.code).to eq("actor_unauthorized") }

      expect(items("unassigned_time").map(&:status)).to all(eq("open"))

      applied = StaffTimeHistoryTask.bulk_accept_unassigned(env: base_env.merge("APPLY" => "true", "ACTOR_USER_ID" => admin.id.to_s), target_io: StringIO.new)
      expect(applied).to include(
        apply: true,
        company_id: company.id,
        actor_user_id: admin.id,
        kind: "unassigned_time",
        disposition: "accept_as_is",
        expected_count: 3,
        resolved_count: 3
      )
      expect(applied.keys).not_to include(:email, :actor_email, :reason)
      expect(items("unassigned_time").map(&:status)).to all(eq("resolved"))
      expect(items("split_mismatch").sole.status).to eq("open")
      expect(AuditLog.where(action: "timekeeping_staff_time_history#bulk_accept_unassigned").count).to eq(1)
    end
  end
end
