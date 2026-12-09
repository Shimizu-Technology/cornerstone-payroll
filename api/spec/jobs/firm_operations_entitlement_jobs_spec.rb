# frozen_string_literal: true

require "rails_helper"

# The five Firm Operations jobs run as system so the entitlement check can read
# organization_entitlements (RLS-protected), and skip organizations enforced
# without org.firm_ops. perform_now runs each job under strict RLS checks.
RSpec.describe "Firm Operations background job entitlement checks", type: :job do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company) }
  let(:organization) { company.organization }
  let!(:admin_user) { create(:user, company: company, organization: organization, role: "admin") }
  let!(:profile) { create(:invoice_billing_profile, organization: organization) }
  let!(:recipient) { create(:invoice_recipient, organization: organization, company: nil, email: "customer@example.com") }
  let(:connected) { TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "x") }

  after do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("invoice-center"))
  end

  def entitle!(enforcement_mode, modules = [], target: organization)
    OrganizationEntitlement.create!(organization: target, effective_on: PayrollBusinessClock.today, version: 1,
                                    enforcement_mode: enforcement_mode, enabled_module_keys: modules, reason: "Firm Operations spec")
  end

  def issued_invoice
    invoice = create(:invoice, :with_line_item, company: company, organization: organization,
                                                invoice_billing_profile: profile, invoice_recipient: recipient)
    InvoiceArtifactStorageService.new.issue_native!(invoice: invoice, actor: admin_user)
    invoice.reload
  end

  def due_recurrence
    source = issued_invoice
    InvoiceRecurrence.create!(organization: organization, finance_book: source.finance_book, source_invoice: source,
                              start_on: Date.current - 1, next_on: Date.current - 1, interval_unit: "month",
                              interval_count: 1, due_after_days: 30, time_zone: "Pacific/Guam", created_by: admin_user)
  end

  def due_schedule(status: "pending")
    source = issued_invoice
    InvoiceSendSchedule.create!(organization: organization, invoice: source, recipients: [ "customer@example.com" ],
                                send_at: 1.minute.ago, status: status, created_by: admin_user)
  end

  def stub_mail_provider
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("test-key")
    allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")
    allow(Resend::Emails).to receive(:send).and_return({ id: "email-123" })
  end

  it "runs all five jobs as system" do
    [ InvoiceRecurrenceDispatchJob, InvoiceSendDispatchJob, InvoiceSendJob, TaxWorkHoursNightlyRefreshJob, TaxWorkHoursImportJob ]
      .each { |job| expect(job.rls_mode).to eq(:system), job.name }
  end

  describe InvoiceRecurrenceDispatchJob do
    {
      "a legacy organization" => nil,
      "an advisory organization" => [ "advisory", [] ],
      "an organization entitled to Firm Operations" => [ "enforced", [ "org.firm_ops" ] ]
    }.each do |label, entitlement|
      it "creates the due draft for #{label}" do
        entitle!(*entitlement) if entitlement
        recurrence = due_recurrence

        expect { described_class.perform_now }.to change { recurrence.generated_invoices.count }.by(1)
      end
    end

    it "leaves an enforced organization without Firm Operations untouched" do
      entitle!("enforced")
      recurrence = due_recurrence

      expect { described_class.perform_now }.not_to change(Invoice, :count)
      expect(recurrence.reload).to have_attributes(active: true, next_on: Date.current - 1)
    end
  end

  describe InvoiceSendDispatchJob do
    before { allow(InvoiceSendJob).to receive(:perform_later) }

    it "queues due sends for an advisory organization and an entitled one" do
      advisory = due_schedule
      other = create(:company)
      entitle!("enforced", [ "org.firm_ops" ], target: other.organization)
      entitled = InvoiceSendSchedule.create!(
        organization: other.organization, recipients: [ "customer@example.com" ], send_at: 1.minute.ago,
        invoice: create(:invoice, :with_line_item, company: other, organization: other.organization,
                                                   invoice_billing_profile: create(:invoice_billing_profile, organization: other.organization),
                                                   invoice_recipient: create(:invoice_recipient, organization: other.organization, company: nil))
      )

      described_class.perform_now

      expect([ advisory.reload.status, entitled.reload.status ]).to eq(%w[queued queued])
      expect(InvoiceSendJob).to have_received(:perform_later).with(advisory.id)
      expect(InvoiceSendJob).to have_received(:perform_later).with(entitled.id)
    end

    it "leaves due sends of an enforced organization without Firm Operations pending" do
      entitle!("enforced")
      schedule = due_schedule

      described_class.perform_now

      expect(schedule.reload.status).to eq("pending")
      expect(InvoiceSendJob).not_to have_received(:perform_later)
    end
  end

  describe InvoiceSendJob do
    it "sends for an organization entitled to Firm Operations" do
      entitle!("enforced", [ "org.firm_ops" ])
      schedule = due_schedule(status: "queued")
      stub_mail_provider

      expect { described_class.perform_now(schedule.id) }.to change(InvoiceDelivery, :count).by(1)
      expect(schedule.reload.status).to eq("sent")
    end

    it "returns a queued send to pending without emailing once Firm Operations is revoked" do
      schedule = due_schedule(status: "queued")
      entitle!("enforced")
      stub_mail_provider

      expect { described_class.perform_now(schedule.id) }.not_to change(InvoiceDelivery, :count)
      expect(schedule.reload).to have_attributes(status: "pending", attempts: 0)
      expect(Resend::Emails).not_to have_received(:send)
    end
  end

  describe TaxWorkHoursNightlyRefreshJob do
    before do
      allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
      allow(TaxWorkHours::Importer).to receive(:call)
    end

    it "refreshes advisory organizations and skips one enforced without Firm Operations" do
      ClientProfitabilitySetting.create!(organization: organization, practice_company: company)
      blocked = create(:company)
      ClientProfitabilitySetting.create!(organization: blocked.organization, practice_company: blocked)
      entitle!("enforced", target: blocked.organization)

      expect { described_class.perform_now(today: Date.new(2026, 11, 21)) }.to change(WorkHourImport, :count).by(1)
      expect(WorkHourImport.last.organization).to eq(organization)
      expect(WorkHourImport.where(organization: blocked.organization)).to be_empty
      expect(TaxWorkHours::Importer).to have_received(:call).once
    end
  end

  describe TaxWorkHoursImportJob do
    let(:import) do
      WorkHourImport.reserve!(organization: organization, trigger: "manual",
                              range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 11, 21))
    end

    before { allow(TaxWorkHours::Importer).to receive(:call) }

    it "imports for an organization entitled to Firm Operations" do
      entitle!("enforced", [ "org.firm_ops" ])
      described_class.perform_now(import.id)
      expect(TaxWorkHours::Importer).to have_received(:call).with(import)
    end

    it "fails the import without calling Tax or retrying once Firm Operations is revoked" do
      import
      entitle!("enforced")

      expect { described_class.perform_now(import.id) }.not_to have_enqueued_job(described_class)
      expect(TaxWorkHours::Importer).not_to have_received(:call)
      expect(import.reload).to have_attributes(status: "failed", error_code: "module_not_entitled", claim_token: nil)
      expect(import.error_message).to include("Firm Operations is not in this organization's plan")
    end

    it "fails a running import whose lease is still live instead of waiting for it" do
      expect(import.claim!).to be_truthy
      expect(import.reload).to have_attributes(status: "running", claim_token: be_present)
      expect(import.lease_remaining).to be_positive
      entitle!("enforced")

      expect { described_class.perform_now(import.id) }.not_to have_enqueued_job(described_class)
      expect(TaxWorkHours::Importer).not_to have_received(:call)
      expect(import.reload).to have_attributes(status: "failed", error_code: "module_not_entitled",
                                               claim_token: nil, lease_expires_at: nil)
    end

    it "fails without saving hours when Firm Operations is revoked while Tax is being fetched" do
      allow(TaxWorkHours::Importer).to receive(:call).and_call_original
      entitle!("enforced", [ "org.firm_ops" ])
      earlier = WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 11, 1),
                                       range_end: Date.new(2026, 11, 1), status: "succeeded")
      existing = WorkHourRow.create!(organization: organization, work_hour_import: earlier, tax_user_id: 12, work_date: Date.new(2026, 11, 3),
                                     client_name: "Existing", hours: 2, minutes: 120, approval_state: "approved")
      revoking_feed = Class.new do
        def initialize(&block) = @block = block
        def fetch(start_date:, end_date:) = @block.call
      end.new do
        OrganizationEntitlement.find_by!(organization: organization).update_columns(enabled_module_keys: [])
        { "schema_version" => "1.0", "rows" => [ { "tax_user_id" => 12, "work_date" => "2026-11-03", "client_name" => "New", "hours" => 9,
                                                   "minutes" => 540, "approval_state" => "approved" } ], "counts" => {} }
      end
      allow(TaxWorkHours::Client).to receive(:new).and_return(revoking_feed)

      expect { described_class.perform_now(import.id) }.not_to have_enqueued_job(described_class)
      expect(import.reload).to have_attributes(status: "failed", error_code: "module_not_entitled",
                                               claim_token: nil, lease_expires_at: nil)
      expect(WorkHourRow.where(organization: organization).pluck(:id, :client_name, :hours)).to eq([ [ existing.id, "Existing", 2.to_d ] ])
    end
  end
end
