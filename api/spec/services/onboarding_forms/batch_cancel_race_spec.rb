# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Cancel doesn't wait for the batch job (its lock is per company, the job's
# per batch). An invite already going out when the sender cancels must not
# overwrite the cancel or leave a live link: two real connections.
RSpec.describe "Cancelling a W-4 batch while an invite is going out", :postgres_concurrency, :detached_check_corrections do
  include EmployeeLinkHelpers

  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let!(:company) { create(:company, name: "Race Synthetic Co") }
  let!(:manager) { create(:user, company: company, role: :admin) }
  let!(:employee) do
    create(:employee, company: company, first_name: "Rowan", last_name: "Synthetic", email: "rowan.synthetic@example.test")
  end

  before do
    enable_employee_app!(company)
  end

  it "revokes the link that went out after the cancel and records it as revoked" do
    batch, = TenantScope.with_company(company.id) do
      OnboardingForms::Batch.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    in_send = Queue.new
    release = Queue.new
    allow(EmployeeLinks::InviteEmail).to receive(:deliver) do
      in_send << true
      release.pop
      :sent
    end

    job = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { OnboardingFormBatchJob.perform_now(company.id, batch.id) }
    end
    Timeout.timeout(20) { in_send.pop }

    # The sender cancels on another connection while the email is going out.
    TenantScope.with_company(company.id) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(batch.reload).to be_cancelled
    expect(batch.sends.first.status).to eq("cancelled")

    release << true
    Timeout.timeout(20) { job.join }

    send = batch.sends.first.reload
    expect(send.status).to eq("revoked")
    expect(send.message).to eq("Invite revoked when the batch was cancelled")
    expect(EmployeeAccountLink.find(send.employee_account_link_id)).to be_revoked
    expect(batch.reload).to be_cancelled
  ensure
    release&.<<(true)
    job&.join(5)
  end
end
