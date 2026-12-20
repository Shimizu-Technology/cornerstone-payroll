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

  it "leaves a later generation of the same link open" do
    link = invite!(employee, actor: manager).link
    issued = link.invite_generation
    as_staff_in(company) { EmployeeLinks::Resend.call(link: link.reload, actor: manager) }
    expect(link.reload.invite_generation).to be > issued

    result = as_staff_in(company) { described_class.revoke_open_invite!(link, manager, nil, generation: issued) }
    expect(result).to eq(:superseded)
    expect(link.reload).to be_invited
  end

  it "records the generation a batch send issued and a cancel leaves a later resend open" do
    batch, = as_staff_in(company) do
      described_class.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    send = batch.sends.first
    as_staff_in(company) { OnboardingForms::W4Invite.call(employee: employee, actor: manager, batch_send: send, ignore_open_request: false) }
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    expect(send.invite_generation).to eq(link.invite_generation)

    as_staff_in(company) { EmployeeLinks::Resend.call(link: link, actor: manager) }
    as_staff_in(company) { described_class.cancel!(batch: batch, actor: manager) }
    expect(link.reload).to be_invited
    expect(send.reload).to have_attributes(status: "sent", message: a_string_including("newer invite"))
  end
end
