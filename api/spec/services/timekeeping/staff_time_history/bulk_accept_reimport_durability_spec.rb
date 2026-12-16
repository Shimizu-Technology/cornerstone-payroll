# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::StaffTimeHistory::Disposition do
  let(:organization) { create(:organization) }
  let(:company) { demo_company_for(organization, "history-review") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:service) { described_class.new(company: company, actor: admin) }
  let(:reason) { "Reviewed historical internal time" }
  let(:historical) { [ entry(11, "2026-01-05"), entry(12, "2026-01-06") ] }
  let(:recent) { [ entry(21, "2026-11-23"), entry(22, "2026-11-24") ] }
  let(:bulk_audits) { AuditLog.where(company_id: company.id, action: "timekeeping_staff_time_history#bulk_accept_unassigned") }
  let(:older_import) { stage("tax-older", historical) }
  let(:recent_import) { stage("tax-recent", recent) }
  let(:selected_ids) { items.select { |item| item.kind == "unassigned_time" && item.first_import_id == older_import.id }.map(&:id) }
  let(:staff_item) { items.select { |item| item.kind == "unmapped_staff" }.sole }

  def entry(id, date, version: 0)
    history_entry(id, "client_id" => nil, "category_id" => nil, "task_id" => nil,
      "work_date" => date, "work_version" => version, "hours" => 2 + version,
      "clock_in_at" => "#{date}T08:00:00+10:00", "clock_out_at" => "#{date}T#{10 + version}:00:00+10:00",
      "updated_at" => "#{date}T#{10 + version}:01:00+10:00")
  end

  def stage(export_id, entries)
    chunk = history_chunk(export_id, 0, entries: entries)
    users = [ { "id" => 501, "role" => "employee" } ]
    import_history!(company, admin, *history_export([ chunk ], export_id: export_id, users: users))
  end

  def items
    TenantScope.with_company(company.id) do
      TimekeepingHistoryReconciliationItem.where(company: company).order(:id).to_a
    end
  end

  def accept(ids, expected_count:)
    TenantScope.with_company(company.id) do
      service.bulk_accept_unassigned!(item_ids: ids, expected_count: expected_count, reason: reason)
    end
  end

  before do
    designate_practice_company!(company)
    enable_phone_clock!(company)
    expect(older_import).to be_completed
    expect(recent_import).to be_completed
    expect(items).to all(have_attributes(status: "open", disposition: nil))
    expect(items.select { |item| selected_ids.include?(item.id) }.map(&:source_entry_id)).to match_array([ 11, 12 ])
    expect(items.select { |item| item.first_import_id == recent_import.id }.map(&:source_entry_id)).to match_array([ 21, 22 ])
    expect(items.size).to eq(5)
  end

  def expect_only_historical_resolved
    resolved, held = items.partition { |item| selected_ids.include?(item.id) }
    expect(resolved.map(&:source_entry_id)).to match_array([ 11, 12 ])
    expect(resolved).to all(have_attributes(status: "resolved", disposition: "accept_as_is",
      disposition_reason: reason, disposed_by_user_id: admin.id, disposed_at: be_present))
    expect(held.map { |item| [ item.kind, item.source_entry_id ] }).to contain_exactly(
      [ "unassigned_time", 21 ], [ "unassigned_time", 22 ], [ "unmapped_staff", nil ]
    )
    expect(held).to all(have_attributes(status: "open", disposition: nil, disposed_at: nil,
      disposition_reason: nil, disposed_by_user_id: nil))
  end

  def historical_decisions
    items.select { |item| selected_ids.include?(item.id) }.map { |item| item.slice(:id, :disposed_at, :detail) }
  end

  it "audits only the selected historical items and keeps recent time open through a delta import" do
    result = accept(selected_ids.reverse, expected_count: 2)
    expect(result).to include(resolved_count: 2, disposition: "accept_as_is")
    expect_only_historical_resolved
    decisions = historical_decisions

    audit = bulk_audits.sole
    expect(audit).to have_attributes(user_id: admin.id, record_type: "TimekeepingHistoryImport", record_id: recent_import.id)
    expect(audit.metadata).to include(
      "kind" => "unassigned_time", "disposition" => "accept_as_is", "resolved_count" => 2, "expected_count" => 2,
      "item_ids_sha256" => Digest::SHA256.hexdigest(selected_ids.sort.join(",")),
      "reason_sha256" => Digest::SHA256.hexdigest(reason)
    )
    expect(audit.metadata).not_to have_key("reason")

    # Revise one entry in each batch. The historical decision keeps the detail
    # it was made on, while the recent item reflects the new hours for review.
    delta = stage("tax-delta", [ entry(11, "2026-01-05", version: 1), entry(21, "2026-11-23", version: 1) ])
    expect(delta).to be_completed
    expect(delta.counts).to include("revisions" => 2)
    expect(items).to all(have_attributes(last_import_id: delta.id))
    expect_only_historical_resolved
    expect(historical_decisions).to eq(decisions)
    expect(items.find { |item| item.source_entry_id == 21 }.detail).to include("minutes" => 180)
    expect(bulk_audits.reload.sole.id).to eq(audit.id)
  end

  it "rejects the count of all open unassigned items when only the historical batch was selected" do
    before_items = items.map(&:attributes)
    expect { accept(selected_ids, expected_count: 4) }.to raise_error(Timekeeping::StaffTimeHistory::ConflictError) do |error|
      expect(error.code).to eq("unassigned_count_changed")
      expect(error.details).to eq(expected_count: 4, actual_count: 2)
    end
    expect(items.map(&:attributes)).to eq(before_items)
    expect(bulk_audits).to be_empty
  end

  it "rejects a mixed selection without resolving even the eligible items" do
    before_items = items.map(&:attributes)
    expect { accept(selected_ids + [ staff_item.id ], expected_count: 3) }
      .to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("invalid_item_kind") }
    expect(items.map(&:attributes)).to eq(before_items)
    expect(bulk_audits).to be_empty
  end
end
