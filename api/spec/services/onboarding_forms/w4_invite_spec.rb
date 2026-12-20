# frozen_string_literal: true

require "rails_helper"

RSpec.describe OnboardingForms::W4Invite do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Invite Synthetic Co") }
  let(:manager) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company, email: "invite.worker@example.test") }

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::Invite).to receive(:call).and_raise(EmployeeLinks::Error, "Synthetic invite failure")
  end

  def batch_send
    batch, = TenantScope.with_company(company.id) do
      OnboardingForms::Batch.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    batch.sends.first
  end

  def invite(send)
    described_class.call(employee: employee, actor: manager, batch_send: send)
  rescue described_class::Refused
    nil
  end

  it "records a failed invite on a send that is still queued" do
    send = batch_send
    invite(send)
    # A staff sender's refusal detail is kept for staff only.
    expect(send.reload).to have_attributes(status: "skipped", reason_code: "invite_refused",
      message: "This invite couldn't be sent. Ask Cornerstone why.", staff_message: "Synthetic invite failure")
  end

  it "never overwrites a send the batch's cancel already settled" do
    stale = batch_send # what the job read before the cancel committed
    TenantScope.with_company(company.id) do
      OnboardingForms::Batch.cancel!(batch: OnboardingFormBatch.find(stale.onboarding_form_batch_id), actor: manager)
    end
    expect(stale.status).to eq("queued")

    invite(stale)
    expect(OnboardingFormSend.find(stale.id)).to have_attributes(status: "cancelled", message: "Batch cancelled")
  end
end
