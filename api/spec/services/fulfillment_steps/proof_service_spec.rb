# frozen_string_literal: true

require "rails_helper"

RSpec.describe FulfillmentSteps::ProofService do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
      pay_date: Date.new(2026, 12, 4))
  end
  let(:step) { PayPeriodFulfillmentStep.find_by!(pay_period_id: period.id, step_key: "drop_tax_checks") }
  let(:storage) { R2StorageService.new }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  before do
    create(:payroll_item, company: company, pay_period: period, employee: create(:employee, company: company), net_pay: 400)
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
    FulfillmentSteps::Initializer.call(pay_period: period, actor: admin)
    allow(R2StorageService).to receive(:new).and_return(storage)
  end

  def file
    Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain", original_filename: "receipt.txt")
  end

  it "refuses a file over the upload budget before storing anything" do
    big = file
    allow(big).to receive(:size).and_return(ClientDocumentUploadService::MAX_TOTAL_BYTES + 1)
    expect(storage).not_to receive(:upload)

    expect do
      described_class.upload!(pay_period: period, step_id: step.id, actor: admin, expected_lock_version: step.lock_version, file: big)
    end.to raise_error(FulfillmentSteps::TransitionService::Invalid, /larger than 50 MB/)
  end

  it "removes the stored file when the step can't be linked, and keeps nothing behind" do
    stored = []
    allow(storage).to receive(:upload).and_wrap_original { |method, key, *args, **options| stored << key; method.call(key, *args, **options) }

    expect do
      described_class.upload!(pay_period: period, step_id: step.id, actor: admin, expected_lock_version: step.lock_version + 1, file: file)
    end.to raise_error(FulfillmentSteps::TransitionService::Conflict)

    expect(stored.size).to eq(1)
    expect(storage.exists?(stored.first)).to be(false)
    expect(ClientDocument.where(company: company)).to be_empty
    expect(step.reload.proof_document_id).to be_nil
  end

  it "files tax-check proof as filing evidence and payroll-check proof as a staff-only misc file" do
    described_class.upload!(pay_period: period, step_id: step.id, actor: admin, expected_lock_version: step.lock_version, file: file)
    deliver = PayPeriodFulfillmentStep.find_by!(pay_period_id: period.id, step_key: "deliver_payroll_checks")
    described_class.upload!(pay_period: period, step_id: deliver.id, actor: admin, expected_lock_version: deliver.lock_version, file: file)

    expect(step.reload.proof_document).to have_attributes(category: "filing_evidence", visible_to_client: false, uploaded_by_id: admin.id)
    expect(deliver.reload.proof_document).to have_attributes(category: "misc", visible_to_client: false)
  end
end
