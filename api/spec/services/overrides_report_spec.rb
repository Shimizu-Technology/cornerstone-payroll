# frozen_string_literal: true

require "rails_helper"

RSpec.describe OverridesReport do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "super_admin") }

  def report(**filters)
    described_class.new(companies: [ company ], filters: filters, audit_access: true)
  end

  def insert_wage_logs(count, at:)
    attributes = {
      company_id: company.id, organization_id: company.organization_id, user_id: actor.id, actor_type: "staff_user",
      actor_name: actor.name, action: PayrollWageWarnings::REVIEW_ACTION, record_type: "pay_periods", record_id: 1,
      event_category: "activity", metadata: { reason: "Synthetic review" }, created_at: at
    }
    AuditLog.insert_all!(Array.new(count, attributes)).rows.flatten
  end

  it "counts in SQL and only loads enough rows from each source for the requested page" do
    ids = insert_wage_logs(600, at: Time.current)
    insert_wage_logs(100, at: 100.days.ago)
    queries = []
    listen = ->(_name, _start, _finish, _id, event) { queries << event if event[:name]&.start_with?("AuditLog ") }
    result = ActiveSupport::Notifications.subscribed(listen, "sql.active_record") do
      report(type: "wage_warning").page(2)
    end

    expect(result).to include(total: 600, from: (PayrollBusinessClock.today - 89).iso8601, through: PayrollBusinessClock.today.iso8601)
    expect(result.fetch(:rows).pluck(:id)).to eq(ids.reverse.drop(25).take(25).map { |id| "wage_warning:#{id}" })
    expect(queries.map { |query| query[:name] }).to eq([ "AuditLog Count", "AuditLog Load" ])
    load = queries.last
    expect(load.fetch(:sql)).to match(/ORDER BY audit_logs.created_at DESC.*LIMIT/)
    expect(load.fetch(:binds).last.value).to eq(50)
  end

  it "exports in ordered batches across sources and includes tied timestamps exactly once" do
    stub_const("OverridesReport::EXPORT_BATCH_SIZE", 2)
    at = Time.current.change(usec: 0)
    ids = insert_wage_logs(5, at: at)
    write = AuditLog.record!(user: actor, company_id: company.id, action: "pay_periods#unapprove", record_type: "pay_periods",
      record_id: 2, metadata: { reason: "Synthetic return" })
    with_audit_log_owner_escape_hatch { AuditLog.where(id: write.id).update_all(created_at: at) }

    selected = report
    expected = ids.reverse.map { |id| "wage_warning:#{id}" } + [ "payroll_reopened:#{write.id}" ]
    expect(selected.page(1).fetch(:rows).pluck(:id)).to eq(expected)
    csv, count = selected.csv
    expect(count).to eq(6)
    expect(CSV.parse(csv, headers: true).map { |row| row["Reason"] }).to eq([ *Array.new(5, "Synthetic review"), "Synthetic return" ])
  end

  it "marks earlier prior-quarter evidence superseded even when its confirmation is in the date window" do
    record = create(:federal_deposit_schedule_determination, company: company, last_edited_by: actor,
      prior_quarter_overrides: { "2026_q1" => { "line12" => "5000", "source" => "Original evidence" } })
    record.confirm!(reviewer: actor, version: record.lock_version, override_reason: "Synthetic checked amount")
    record.update!(reviewed_at: nil, reviewed_by: nil,
      prior_quarter_overrides: { "2026_q1" => { "line12" => "100", "source" => "Updated evidence" } })
    record.confirm!(reviewer: actor, version: record.lock_version, override_reason: "Synthetic checked revision")

    expect(report(type: "deposit_line12").page(1).fetch(:rows)).to match([
      include(status: :recorded, reason: "Updated evidence"), include(status: :superseded, reason: "Original evidence")
    ])
    expect(report(type: "deposit_line12", status: "recorded").page(1).fetch(:total)).to eq(1)
  end
end
