# frozen_string_literal: true

require "rails_helper"
require "timeout"

# A cancel's revoke takes the company first, as every EmployeeLinks path
# does, so it waits behind a path that holds the company FOR UPDATE and then
# locks the link (an email change, retire, the demo stop), never deadlocking
# with it: two real connections.
RSpec.describe "Revoking a cancelled batch's invite in EmployeeLinks lock order", :postgres_concurrency,
  :detached_check_corrections, employee_terms_fixture: false do
  include EmployeeLinkHelpers

  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let!(:company) { create(:company, name: "Lock Order Synthetic Co") }
  let!(:manager) { create(:user, company: company, role: :admin) }
  let!(:employee) do
    create(:employee, company: company, first_name: "Lockorder", last_name: "Synthetic", email: "lockorder.synthetic@example.test")
  end

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  it "waits behind a company-then-link path instead of deadlocking with it" do
    link = TenantScope.with_company(company.id) { invite!(employee, actor: manager).link }
    holding = Queue.new
    release = Queue.new

    # Like an email change: the company FOR UPDATE, then the link.
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          ApplicationRecord.transaction do
            Company.where(id: company.id).lock.pick(:id)
            holding << true
            release.pop
            EmployeeAccountLink.where(id: link.id).lock.pick(:id)
            :done
          end
        end
      end
    end
    Timeout.timeout(20) { holding.pop }

    revoker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          OnboardingForms::Batch.revoke_open_invite!(EmployeeAccountLink.find(link.id), manager, nil)
        end
      end
    end
    sleep 1 # the revoke reaches its first lock and waits on the company
    expect(revoker).to be_alive
    release << true

    expect(Timeout.timeout(20) { holder.value }).to eq(:done)
    expect(Timeout.timeout(20) { revoker.value }).to eq(:revoked)
    expect(link.reload).to be_revoked
  ensure
    release&.<<(true)
    holder&.join(5)
    revoker&.join(5)
  end
end
