# frozen_string_literal: true

require "rails_helper"

# Cancelling a batch ends only an invite that is still open, decided under
# the link's lock: a worker who finished signing up just before keeps their
# login.
RSpec.describe OnboardingForms::Batch, ".revoke_open_invite!" do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Open Invite Synthetic Co") }
  let(:manager) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company, email: "open.invite@example.test") }

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  def revoke(link)
    as_staff_in(company) { described_class.revoke_open_invite!(link, manager, nil) }
  end

  it "leaves a link alone when signup finished after it was read as invited" do
    stale = invite!(employee, actor: manager).link
    expect(stale).to be_invited
    login = create(:user, role: :portal_employee, company: company)
    EmployeeAccountLink.where(id: stale.id).update_all(status: "active", user_id: login.id, activated_at: Time.current)

    expect(revoke(stale)).to eq(:signed_up)
    expect(stale.reload).to be_active
    expect(login.reload).to be_active
  end

  it "ends a link that is still an open invite" do
    link = invite!(employee, actor: manager).link
    expect(revoke(link)).to eq(:revoked)
    expect(link.reload).to be_revoked
  end
end
