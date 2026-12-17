# frozen_string_literal: true

require "rails_helper"

# A deploy with a group under way: the release before the tables keeps its
# progress only in audit rows.
RSpec.describe EmployeeAppInviteBatch::AuditImport do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: :admin, name: "Sample Staff") }
  let(:people) { Array.new(3) { |index| create(:employee, company: company, email: "handoff#{index}@example.test") } }
  let(:ids) { people.map(&:id) }
  let(:key) { SecureRandom.uuid }

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  # What the previous release wrote.
  def old_queued!(employee_ids: ids, request_key: key)
    AuditLog.record!(user: staff, organization_id: company.organization_id, company_id: company.id,
      action: EmployeeAppInviteBatch::QUEUED, record_type: "Company", record_id: company.id, subject_name: company.name,
      metadata: { operation: "invite", employee_ids: employee_ids, request_key: request_key, actor_id: staff.id },
      ip_address: "203.0.113.5", user_agent: "Old/1.0", request_id: "old-request")
  end

  def old_result!(batch_id, employee, outcome: "sent", **metadata)
    AuditLog.record!(user: staff, organization_id: company.organization_id, company_id: company.id,
      action: EmployeeAppInviteBatch::RESULT, record_type: "Employee", record_id: employee.id, subject_name: employee.display_name,
      metadata: { batch_id: batch_id.to_s, operation: "invite", outcome: outcome, **metadata })
  end

  def old_finished!(batch_id)
    AuditLog.record!(user: staff, organization_id: company.organization_id, company_id: company.id,
      action: EmployeeAppInviteBatch::FINISHED, record_type: "Company", record_id: company.id, metadata: { batch_id: batch_id.to_s })
  end

  def start!(request_key: SecureRandom.uuid)
    EmployeeAppInviteBatch.start!(company: company, actor: staff, operation: "invite", employee_ids: ids, request_key: request_key)
  end

  it "lets a job queued by the previous release finish under the same ID, sending only to who's left" do
    queued = old_queued!
    old_result!(queued.id, people.first)

    EmployeeAppInviteBatchJob.perform_now(company.id, queued.id)
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).twice
    payload = EmployeeAppInviteBatch.find(company, queued.id).payload
    expect(payload).to include(id: queued.id, state: "finished", done: 3, sent: 3, started_by: "Sample Staff")
    expect(payload[:results].map { |row| row[:id] }).to eq(ids)
    # The history stays whole: one result each and one finish.
    expect(AuditLog.where(company: company, action: EmployeeAppInviteBatch::RESULT).pluck(:record_id)).to match_array(ids)
    expect(AuditLog.where(company: company, action: EmployeeAppInviteBatch::FINISHED).count).to eq(1)
    expect(EmployeeAppInviteGroup.sole).to have_attributes(ip_address: "203.0.113.5", user_agent: "Old/1.0", request_id: "old-request",
      started_at: queued.created_at)
  end

  it "refuses a second group while the previous release's group runs, and returns the same group for its request key" do
    queued = old_queued!
    expect { start! }.to raise_error(EmployeeLinks::Error, EmployeeAppInviteBatch::ALREADY_RUNNING)

    batch, replayed = start!(request_key: key)
    expect([ batch.id, replayed ]).to eq([ queued.id, true ])
  end

  it "picks up progress and the finish an old worker still records after the import" do
    queued = old_queued!
    expect(EmployeeAppInviteBatch.latest(company).payload).to include(state: "running", done: 0)

    old_result!(queued.id, people.first, outcome: "error", message: "Email belongs to a payroll login", staff_only: true)
    batch = EmployeeAppInviteBatch.find(company, queued.id)
    expect(batch.payload).to include(done: 1, problems: 1)
    expect(batch.payload(for_staff: false)).to include(started_by: "Cornerstone")
    expect(batch.payload(for_staff: false)[:results].sole[:message]).to eq(EmployeeAppInviteBatch::CLIENT_HIDDEN_ERROR)

    people.drop(1).each { |person| old_result!(queued.id, person) }
    old_finished!(queued.id)
    expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(state: "finished", done: 3)
    expect(EmployeeAppInviteGroup.sole.finished_at).to be_present
  end

  it "stops a stalled group from the previous release once a newer one takes over" do
    queued = old_queued!
    travel(EmployeeAppInviteBatch::STALLED_AFTER + 1.minute) do
      newer, = start!
      EmployeeAppInviteBatchJob.perform_now(company.id, queued.id)
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
      older = EmployeeAppInviteBatch.find(company, queued.id).payload
      expect(older[:results].map { |row| row[:message] }.uniq).to eq([ EmployeeAppInviteBatch::SUPERSEDED ])

      EmployeeAppInviteBatchJob.perform_now(company.id, newer.id)
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).exactly(3).times
    end
  end

  it "stops an already imported group when a previous release's web process starts a newer one" do
    queued = old_queued!
    batch = EmployeeAppInviteBatch.find(company, queued.id)
    old_queued!(request_key: SecureRandom.uuid)

    expect(EmployeeAppInviteGroup.sole.superseded_at).to be_nil
    batch.process_slice!
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    expect(batch.results.map(&:message).uniq).to eq([ EmployeeAppInviteBatch::SUPERSEDED ])
  end

  it "counts what an old worker did just before it let go of the group" do
    queued = old_queued!
    EmployeeAppInviteBatch.find(company, queued.id)
    job = EmployeeAppInviteBatchJob.new(company.id, queued.id)
    allow(job).to receive(:with_batch_lock).and_wrap_original do |lock, *args, &block|
      people.each { |person| old_result!(queued.id, person) }
      old_finished!(queued.id)
      lock.call(*args, &block)
    end

    job.perform_now
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(state: "finished", done: 3, sent: 3)
    expect(AuditLog.where(company: company, action: EmployeeAppInviteBatch::RESULT).count).to eq(3)
    expect(AuditLog.where(company: company, action: EmployeeAppInviteBatch::FINISHED).count).to eq(1)
  end

  it "copies each result once, so later looks write nothing" do
    queued = old_queued!
    old_result!(queued.id, people.first)
    EmployeeAppInviteBatch.find(company, queued.id)

    expect(EmployeeAppInviteGroupResult).not_to receive(:insert_all)
    expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(done: 1)
  end

  it "imports two old groups in order, with only the newer one open, and is safe to repeat" do
    old_queued!
    newer = old_queued!(request_key: SecureRandom.uuid)
    2.times { expect(EmployeeAppInviteBatch.latest(company).id).to eq(newer.id) }
    expect(EmployeeAppInviteGroup.open.pluck(:queued_audit_log_id)).to eq([ newer.id ])
    expect(EmployeeAppInviteGroup.count).to eq(2)
  end

  it "skips a result row with no person instead of failing the whole group" do
    queued = old_queued!
    AuditLog.record!(user: staff, organization_id: company.organization_id, company_id: company.id,
      action: EmployeeAppInviteBatch::RESULT, record_type: "Employee", record_id: nil,
      metadata: { batch_id: queued.id.to_s, operation: "invite", outcome: "sent" })
    old_result!(queued.id, people.first)

    expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(state: "running", done: 1)
    EmployeeAppInviteBatchJob.perform_now(company.id, queued.id)
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).twice
  end

  {
    "no request key" => { request_key: nil }, "a blank request key" => { request_key: "" },
    "an unknown operation" => { operation: "other" }, "nobody in it" => { employee_ids: [] },
    "no list of people" => { employee_ids: nil }, "a person who isn't an ID" => { employee_ids: [ "x" ] },
    "an actor who isn't an ID" => { actor_id: { id: 1 } }
  }.each do |label, broken|
    it "skips a queued row with #{label} and still runs the company's other group" do
      AuditLog.record!(user: staff, organization_id: company.organization_id, company_id: company.id,
        action: EmployeeAppInviteBatch::QUEUED, record_type: "Company", record_id: company.id,
        metadata: { operation: "invite", employee_ids: ids, request_key: SecureRandom.uuid, actor_id: staff.id }.merge(broken))
      queued = old_queued!

      expect(EmployeeAppInviteBatch.latest(company).id).to eq(queued.id)
      EmployeeAppInviteBatchJob.perform_now(company.id, queued.id)
      expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(state: "finished", sent: 3)
      expect(EmployeeAppInviteGroup.count).to eq(1)
    end
  end

  it "keeps writing the rows the previous release reads, so a rollback loses nothing" do
    batch, = start!(request_key: key)
    queued = AuditLog.find(batch.id)
    expect(queued).to have_attributes(action: EmployeeAppInviteBatch::QUEUED, company_id: company.id)
    expect(queued.metadata).to include("operation" => "invite", "employee_ids" => ids, "request_key" => key, "actor_id" => staff.id)
    batch.process_slice!
    expect(AuditLog.where(action: EmployeeAppInviteBatch::RESULT).map { |row| row.metadata.slice("batch_id", "outcome") }.uniq)
      .to eq([ { "batch_id" => batch.id.to_s, "outcome" => "sent" } ])
  end

  it "writes nothing during a view-only support session" do
    old_queued!
    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant))
    expect(EmployeeAppInviteBatch.latest(company)).to be_nil
    expect(EmployeeAppInviteGroup.count).to eq(0)
  end

  it "shows what's stored for an open group during a view-only support session, without copying more" do
    queued = old_queued!
    old_result!(queued.id, people.first)
    EmployeeAppInviteBatch.find(company, queued.id)
    old_result!(queued.id, people.second)

    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant))
    ActiveRecord::Base.while_preventing_writes do
      expect(EmployeeAppInviteBatch.latest(company).payload).to include(state: "running", done: 1)
      expect(EmployeeAppInviteBatch.find(company, queued.id).payload).to include(done: 1)
    end
  end
end
