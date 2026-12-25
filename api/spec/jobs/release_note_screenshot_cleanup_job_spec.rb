# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a: the release-note screenshot
# cleanup deletes through ReleaseNoteScreenshotCleanup#process_now!, which
# asks CertifiedPayroll::RetentionHold first.
RSpec.describe ReleaseNoteScreenshotCleanupJob, type: :job do
  let(:organization) { create(:organization) }
  let(:storage) { instance_double(R2StorageService) }

  before { allow(R2StorageService).to receive(:new).and_return(storage) }

  def cleanup!(key)
    ReleaseNoteScreenshotCleanup.create!(organization: organization, storage_key: key)
  end

  it "never deletes a held certified payroll file, and deletes a key that isn't held" do
    held = cleanup!("certified_payroll/company_1/signed_reports/2026/12/held.pdf")
    loose = cleanup!("release_notes/#{organization.id}/screenshots/loose.png")
    allow(CertifiedPayroll::RetentionHold).to receive(:held?).and_call_original
    allow(CertifiedPayroll::RetentionHold).to receive(:held?).with(held.storage_key).and_return(true)
    expect(storage).not_to receive(:delete).with(held.storage_key)
    expect(storage).to receive(:delete).with(loose.storage_key)

    described_class.perform_now

    expect([ held.reload.completed_at, loose.reload.completed_at ]).to all(be_present)
    expect(CertifiedPayroll::RetentionHold).to have_received(:held?).with(loose.storage_key)
  end
end
