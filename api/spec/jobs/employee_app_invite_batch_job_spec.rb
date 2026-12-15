# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeAppInviteBatchJob, type: :job do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:manager) do
    create(:user, company: company, role: :client, clerk_id: "user_batch_job_manager").tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:people) do
    Array.new(EmployeeAppInviteBatch::SLICE_SIZE + 1) do |index|
      create(:employee, company: company, email: "job.worker#{index}@example.test", phone: "671-555-#{format('%04d', index)}")
    end
  end

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  def start_batch
    EmployeeAppInviteBatch.start!(company: company, actor: manager, operation: "invite",
      employee_ids: people.map(&:id), request_key: SecureRandom.uuid).first
  end

  it "sends one slice per run and queues the next until everyone has a result" do
    batch = start_batch
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    described_class.perform_now(company.id, batch.id)
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).exactly(EmployeeAppInviteBatch::SLICE_SIZE).times
    expect(described_class).to have_been_enqueued.with(company.id, batch.id)

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    described_class.perform_now(company.id, batch.id)
    expect(described_class).not_to have_been_enqueued
    expect(batch.payload).to include(state: "finished", done: people.size, sent: people.size)
  end

  it "leaves the batch to a run that already holds it" do
    batch = start_batch
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    job = described_class.new(company.id, batch.id)
    allow(job).to receive(:with_batch_lock).and_return(false)

    job.perform_now
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    expect(described_class).not_to have_been_enqueued
  end

  it "records each person's failure when the manager loses invite access mid-group" do
    batch = start_batch
    manager.update!(client_access_level: "viewer")

    described_class.perform_now(company.id, batch.id)
    expect(batch.payload[:results].first).to include(outcome: "error", message: "Employee invitation access required")
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
  end

  it "does nothing for a batch that isn't this company's" do
    batch = start_batch
    other = create(:company)

    expect { described_class.perform_now(other.id, batch.id) }.not_to change(AuditLog, :count)
  end
end
