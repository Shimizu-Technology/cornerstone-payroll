# frozen_string_literal: true

require "rails_helper"

RSpec.describe OnboardingForms::Batch, ".nudge!" do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers
  include ActiveJob::TestHelper

  let(:company) { create(:company, name: "Nudge Synthetic Co") }
  let(:manager) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company, email: "nudge.worker@example.test") }

  before { enable_employee_app!(company) }

  after { Current.reset }

  def stalled_batch
    batch, = TenantScope.with_company(company.id) do
      described_class.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    batch.update_columns(started_at: 1.hour.ago)
    batch.sends.update_all(updated_at: 1.hour.ago)
    batch.reload
  end

  it "writes nothing from a Clerk impersonation session" do
    batch = stalled_batch
    Current.clerk_impersonated = true
    expect { described_class.nudge!(batch) }.not_to have_enqueued_job(OnboardingFormBatchJob)
    expect(batch.reload).to be_running
  end

  it "finishes a stalled batch for an ordinary reader" do
    batch = stalled_batch
    described_class.nudge!(batch)
    expect(batch.reload.status).to eq("finished")
  end
end
