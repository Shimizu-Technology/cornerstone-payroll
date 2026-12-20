# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Cancel doesn't wait for the batch job (its lock is per company, the job's
# per batch). An invite already going out when the sender cancels must not
# overwrite the cancel or leave a live link: two real connections.
RSpec.describe "Cancelling a W-4 batch while an invite is going out", :postgres_concurrency, :detached_check_corrections, employee_terms_fixture: false do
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

  it "revokes the link that was going out when the cancel came, without waiting for its email" do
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
    # The send named its link before the email, so the cancel closed it at once.
    send = batch.sends.first.reload
    expect(send.status).to eq("revoked")
    expect(EmployeeAccountLink.find(send.employee_account_link_id)).to be_revoked

    release << true
    Timeout.timeout(20) { job.join }

    send.reload
    expect(send.status).to eq("revoked")
    expect(send.email_status).to eq("sent")
    expect(send.message).to eq("Invite revoked when the batch was cancelled")
    expect(EmployeeAccountLink.find(send.employee_account_link_id)).to be_revoked
    expect(batch.reload).to be_cancelled
  ensure
    release&.<<(true)
    job&.join(5)
  end

  it "revokes as the person who cancelled when the starter lost access, and credits them in the audit" do
    starter = create(:user, company: company, role: :client, client_access_level: "manager")
    CompanyAssignment.create!(user: starter, company: company)
    batch, = TenantScope.with_company(company.id) do
      OnboardingForms::Batch.start!(company: company, actor: starter, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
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

    # Staff turn off the starter's login, then cancel the batch.
    starter.update!(active: false)
    TenantScope.with_company(company.id) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }

    release << true
    Timeout.timeout(20) { job.join }

    send = batch.sends.first.reload
    expect(send.status).to eq("revoked")
    link = EmployeeAccountLink.find(send.employee_account_link_id)
    expect(link).to be_revoked
    revoke_audit = AuditLog.where(company_id: company.id, record_id: link.id).where("action LIKE ?", "%revoke%").order(:id).last
    expect(revoke_audit&.user_id).to eq(manager.id)
  ensure
    release&.<<(true)
    job&.join(5)
  end

  it "never overwrites a cancel that commits while the job records a refused send" do
    batch, = TenantScope.with_company(company.id) do
      OnboardingForms::Batch.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    send = batch.sends.first
    allow(OnboardingForms::W4Invite).to receive(:call).and_raise(EmployeeLinks::Forbidden, "Synthetic refusal")
    holding = Queue.new
    release = Queue.new

    # The cancel has written but not committed when the job records its refusal.
    canceller = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction do
            now = Time.current
            OnboardingFormBatch.where(company_id: company.id).lock.find(batch.id)
              .update!(status: "cancelled", cancelled_at: now, cancelled_by: manager, finished_at: now)
            OnboardingFormSend.where(id: send.id).update_all(status: "cancelled", message: "Batch cancelled", updated_at: now)
            holding << true
            release.pop
          end
        end
      end
    end
    Timeout.timeout(20) { holding.pop }

    job = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { OnboardingFormBatchJob.perform_now(company.id, batch.id) }
    end
    sleep 1 # the job reaches its write and waits on the cancel's locks
    release << true
    Timeout.timeout(20) { canceller.join }
    Timeout.timeout(20) { job.join }

    expect(send.reload).to have_attributes(status: "cancelled", message: "Batch cancelled")
  ensure
    release&.<<(true)
    canceller&.join(5)
    job&.join(5)
  end
end
