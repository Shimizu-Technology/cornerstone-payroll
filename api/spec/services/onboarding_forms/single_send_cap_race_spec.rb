# frozen_string_literal: true

require "rails_helper"
require "timeout"

# The last place under the daily cap goes to one single send, even when two
# are sent at once: each reserves its row under the company lock first.
RSpec.describe "Single W-4 invites at the daily cap", :postgres_concurrency, :detached_check_corrections, employee_terms_fixture: false do
  include EmployeeLinkHelpers

  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  let!(:company) { create(:company, name: "Cap Race Synthetic Co") }
  let!(:manager) { create(:user, company: company, role: :admin) }
  let!(:first) { create(:employee, company: company, email: "cap.first@example.test") }
  let!(:second) { create(:employee, company: company, email: "cap.second@example.test") }

  before do
    enable_employee_app!(company)
    now = Time.current
    used = OnboardingForms::Batch::DAILY_CAP - 1
    filler = create(:employee, company: company, email: "cap.filler@example.test")
    OnboardingFormSend.insert_all!(Array.new(used) do
      { company_id: company.id, employee_id: filler.id, form_kind: "w4", wording: "please_complete", status: "failed",
        sent_by_id: manager.id, created_at: now, updated_at: now }
    end)
  end

  def send_to(employee)
    ActiveRecord::Base.connection_pool.with_connection do
      TenantScope.with_company(company.id) { OnboardingForms::W4Invite.call(employee: employee, actor: manager) }
    end
  end

  it "gives the last place to one of two sends that overlap" do
    in_send = Queue.new
    release = Queue.new
    allow(EmployeeLinks::InviteEmail).to receive(:deliver) do
      in_send << true
      release.pop
      :sent
    end

    sending = Thread.new { send_to(first) }
    Timeout.timeout(20) { in_send.pop }
    # The first send is out the door but not recorded; the second must see its place taken.
    expect { send_to(second) }.to raise_error(OnboardingForms::W4Invite::Refused, /sent 200 W-4 invites today/)
    release << true
    Timeout.timeout(20) { sending.join }

    expect(OnboardingFormSend.where(company_id: company.id, employee_id: [ first.id, second.id ]).pluck(:status)).to eq([ "sent" ])
    expect(OnboardingForms::Batch.daily_remaining(company)).to eq(0)
  ensure
    release&.<<(true)
    sending&.join(5)
  end
end
