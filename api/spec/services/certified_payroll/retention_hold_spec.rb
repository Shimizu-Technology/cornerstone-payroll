# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a: which stored files are
# certified payroll records under retention, and the storage layer refusing
# to delete them.
RSpec.describe CertifiedPayroll::RetentionHold do
  let(:company) { create(:company, demo: true) }
  let(:actor) { create(:user, company: company) }
  let(:signer) { create(:user, company: company, organization: company.organization) }
  let(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor) }
  let(:prefix) { "certified_payroll/company_#{company.id}" }

  def signed_report!(pay_date:, key:)
    period = create(:pay_period, :committed, company: company, start_date: pay_date - 12, end_date: pay_date - 6, pay_date: pay_date)
    report = raw_certified_report!(company: company, project: project, actor: actor, week: period.start_date, pay_period: period)
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    raw_signature!(report: report, official: designate_official!(company, signer, actor: actor), pdf_storage_key: key)
    report
  end

  def wd_with_document!(key)
    layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2000, 1, 1), created_by: actor)
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU1", modification_number: "0",
      wd_source_type: "sam_dba", effective_on: Date.new(2000, 1, 2), created_by: actor, source_document_storage_key: key, source_document_filename: "wd.pdf",
      source_document_content_type: "application/pdf", source_document_byte_size: 10, source_document_sha256: "a" * 64,
      source_document_uploaded_at: Time.current, source_document_uploaded_by: actor)
  end

  def replaced_wd_document!(key)
    AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
      action: "certified_payroll_wage_determination#attach_document", record_type: "CertifiedPayrollWageDetermination", record_id: 1,
      event_category: "compliance", metadata: { storage_key: key, project_id: project.id })
  end

  def queries
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end

  it "holds a signed WH-347 while its report is held, and lets it go once the report's date has passed" do
    held_key = "#{prefix}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
    signed_report!(pay_date: Date.new(2026, 6, 19), key: held_key)
    expect(described_class.held?(held_key)).to be(true)

    other = CertifiedPayrollProject.create!(company: company, code: "PROJ-OLD", name: "Old project", contractor_role: "prime", created_by: actor)
    old_key = "#{prefix}/signed_reports/2001/01/#{SecureRandom.uuid}.pdf"
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2001, 1, 7), end_date: Date.new(2001, 1, 13), pay_date: Date.new(2001, 1, 19))
    report = raw_certified_report!(company: company, project: other, actor: actor, week: period.start_date, pay_period: period)
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    raw_signature!(report: report, official: CertifiedPayrollCertifyingOfficial.active.find_by!(company_id: company.id), pdf_storage_key: old_key)
    other.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
    expect(described_class.held?(old_key)).to be(false)
  end

  it "holds a wage determination PDF, current or replaced, while the project is held" do
    current = "#{prefix}/wage_determinations/2026/12/#{SecureRandom.uuid}.pdf"
    replaced = "#{prefix}/wage_determinations/2026/11/#{SecureRandom.uuid}.pdf"
    wd_with_document!(current)
    replaced_wd_document!(replaced)
    expect([ described_class.held?(current), described_class.held?(replaced) ]).to eq([ true, true ])

    project.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
    expect([ described_class.held?(current), described_class.held?(replaced) ]).to eq([ false, false ])
  end

  it "doesn't hold an upload no record names (a failed signing), and reads no table for a key outside certified payroll" do
    expect(described_class.held?("#{prefix}/signed_reports/2026/12/#{SecureRandom.uuid}.pdf")).to be(false)
    expect(queries { expect(described_class.held?("company_#{company.id}/paystubs/2026/stub.pdf")).to be(false) }).to eq(0)
    expect(queries { expect(described_class.held?(nil)).to be(false) }).to eq(0)
  end

  it "holds a certified payroll key whose company it can't read (fail closed)" do
    expect(described_class.held?("certified_payroll/unknown/#{SecureRandom.uuid}.pdf")).to be(true)
  end

  it "answers the same from another company's tenant scope" do
    key = "#{prefix}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
    signed_report!(pay_date: Date.new(2026, 6, 19), key: key)
    other = create(:company, demo: true)
    TenantScope.with_company(other.id) { expect(described_class.held?(key)).to be(true) }
  end

  describe "the storage layer" do
    let(:storage) { R2StorageService.new }

    it "refuses to delete a held key and deletes one that isn't held" do
      held = "#{prefix}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
      signed_report!(pay_date: Date.new(2026, 6, 19), key: held)
      loose = "#{prefix}/signed_reports/2026/12/#{SecureRandom.uuid}.pdf"
      [ held, loose ].each { |key| storage.upload_immutable_private(key, "%PDF-1.4 spec", content_type: "application/pdf") }

      expect { storage.delete(held) }.to raise_error(described_class::Held, /retention period/)
      expect(storage.exists?(held)).to be(true)
      storage.delete(loose)
      expect(storage.exists?(loose)).to be(false)
    end

    it "deletes any other file exactly as before, with no extra query" do
      key = "company_#{company.id}/paystubs/#{SecureRandom.uuid}.pdf"
      storage.upload(key, "%PDF-1.4 spec")
      expect(queries { storage.delete(key) }).to eq(0)
      expect(storage.exists?(key)).to be(false)
    end
  end
end
