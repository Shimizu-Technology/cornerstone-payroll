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

  def replaced_wd_document!(key, replaced: nil)
    AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
      action: "certified_payroll_wage_determination#attach_document", record_type: "CertifiedPayrollWageDetermination", record_id: 1,
      event_category: "compliance", metadata: { storage_key: key, project_id: project.id, replaced: replaced && { storage_key: replaced } })
  end

  def sql_held?(key)
    ApplicationRecord.connection.select_value("SELECT certified_payroll_storage_key_held(#{ApplicationRecord.connection.quote(key)})")
  end

  # Spellings of a held key that a backend or File.expand_path may resolve to
  # the same object (review round 1).
  def spellings(key)
    head, tail = key.split("/signed_reports/")
    [
      "#{head}/./signed_reports/#{tail}", "#{head}//signed_reports/#{tail}", "/#{key}", "#{head}/x/../signed_reports/#{tail}",
      key.sub("certified_payroll/", "CERTIFIED_PAYROLL/"), key.sub("certified_payroll/", "Certified_Payroll/"),
      key.sub("certified_payroll/", "certified_payroll%2F"), key.sub("/signed_reports/", "%2Fsigned_reports/"),
      key.tr("/", "\\"), "#{key}?x=1", "#{key}#x", "#{head}/signed_reports/\t#{tail}", "#{key}\u0001", "#{key}\u0000",
      "#{key}/", "#{key}//",
      # Uppercase after the prefix: the same file on a case-insensitive filesystem (round 2).
      key.sub("/signed_reports/", "/SIGNED_REPORTS/"), key.sub(".pdf", ".PDF"), key.sub("company_", "Company_")
    ]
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

  it "holds every non-canonical spelling of a key, in Ruby without a query and in SQL" do
    key = "#{prefix}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
    signed_report!(pay_date: Date.new(2026, 6, 19), key: key)
    spellings(key).each do |spelling|
      expect(described_class.held?(spelling)).to be(true), spelling.inspect
      # PostgreSQL text can't hold a NUL byte, so that spelling never reaches the function.
      expect(sql_held?(spelling)).to be(true), spelling.inspect unless spelling.include?("\0")
    end
    expect(queries { spellings(key).each { |spelling| described_class.held?(spelling) } }).to eq(0)
    # Not certified at all, but not canonical either: still held, since nothing proves where it lands.
    expect(described_class.held?("company_#{company.id}//paystubs/stub.pdf")).to be(true)
    expect(sql_held?("company_#{company.id}/../paystubs/stub.pdf")).to be(true)
  end

  it "refuses a prefix delete that isn't canonical or names certified payroll, and allows any other" do
    [ "certified_payroll/", "certified_payroll/company_#{company.id}/", "staging/CERTIFIED_PAYROLL/", "a//", "a/./", "/a/", "a%2F", "a/b//",
      "", nil, "/", "certified_payroll", "CERTIFIED_PAYROLL", "staging/2026-10-25/certified_payroll", "cert", "staging/2026-10-25/Cert" ].each do |prefix|
      expect { described_class.refuse_delete_prefix!(prefix) }.to raise_error(described_class::Held), prefix.inspect
    end
    [ "variants/abc/", "variants/abc", "staging/", "staging/2026-10-25/cleanup/", "cert/", "release_notes/certified_payroll_page" ].each do |prefix|
      expect(described_class.refuse_delete_prefix!(prefix)).to be(true), prefix
    end
  end

  it "holds an uppercase certified key in SQL too, and leaves a canonical one that only names certified_payroll in a file name" do
    expect(sql_held?("CERTIFIED_PAYROLL/company_#{company.id}/signed_reports/x.pdf")).to be(true)
    expect(sql_held?("staging/CERTIFIED_PAYROLL/company_#{company.id}/x.pdf")).to be(true)
    expect(sql_held?("certified_payroll/company_#{company.id}/SIGNED_REPORTS/x.pdf")).to be(true)
    expect(sql_held?("certified_payroll/company_#{company.id}/signed_reports/x.pdf/")).to be(true)
    expect(queries { expect(described_class.held?("release_notes/certified_payroll_page.png")).to be(false) }).to eq(0)
    expect(sql_held?("release_notes/certified_payroll_page.png")).to be(false)
  end

  it "holds a WD PDF named only as the replaced document of a later attach" do
    replaced = "#{prefix}/wage_determinations/2026/10/#{SecureRandom.uuid}.pdf"
    replaced_wd_document!("#{prefix}/wage_determinations/2026/11/#{SecureRandom.uuid}.pdf", replaced: replaced)
    expect(described_class.held?(replaced)).to be(true)
    project.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
    expect(described_class.held?(replaced)).to be(false)
  end

  it "holds a superseded report's signed PDF while its revision is held" do
    other = CertifiedPayrollProject.create!(company: company, code: "PROJ-REV", name: "Revised", contractor_role: "prime", created_by: actor)
    other.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
    old_key = "#{prefix}/signed_reports/2001/01/#{SecureRandom.uuid}.pdf"
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2001, 1, 7), end_date: Date.new(2001, 1, 13), pay_date: Date.new(2001, 1, 19))
    original = raw_certified_report!(company: company, project: other, actor: actor, week: period.start_date, pay_period: period)
    original.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    raw_signature!(report: original, official: designate_official!(company, signer, actor: actor), pdf_storage_key: old_key)
    original.update!(status: "signed")
    expect(described_class.held?(old_key)).to be(false)

    original.update!(status: "submitted")
    original.update!(status: "superseded")
    later = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
    revision = raw_certified_report!(company: company, project: other, actor: actor, week: period.start_date, pay_period: period,
      revision_number: 1, supersedes_report: original, revision_reason: "Corrected paycheck")
    ApplicationRecord.connection.execute(
      "UPDATE certified_payroll_reports SET source_pay_period_ids = ARRAY[#{period.id}, #{later.id}]::bigint[] WHERE id = #{revision.id}"
    )
    expect(described_class.held?(old_key)).to be(true)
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

    it "refuses to delete a held file through any other spelling of its key, and keeps it" do
      held = "#{prefix}/signed_reports/2026/06/#{SecureRandom.uuid}.pdf"
      signed_report!(pay_date: Date.new(2026, 6, 19), key: held)
      storage.upload_immutable_private(held, "%PDF-1.4 spec", content_type: "application/pdf")
      spellings(held).each do |spelling|
        expect { storage.delete(spelling) }.to raise_error(described_class::Held), spelling.inspect
      end
      expect(storage.exists?(held)).to be(true)
    end

    it "resolves only canonical keys to a local file" do
      [ "a/./b.pdf", "a//b.pdf", "/a/b.pdf", "a/../b.pdf", "a\\b.pdf", "a%2Fb.pdf", "a/b.pdf?x", "a/b.pdf/", "", "/" ].each do |key|
        expect { storage.send(:local_path_for, key) }.to raise_error(R2StorageService::InvalidKeyError), key
      end
      expect(storage.send(:local_path_for, "company_1/paystubs/b.pdf").to_s).to end_with("company_1/paystubs/b.pdf")
    end

    it "deletes any other file exactly as before, with no extra query" do
      key = "company_#{company.id}/paystubs/#{SecureRandom.uuid}.pdf"
      storage.upload(key, "%PDF-1.4 spec")
      expect(queries { storage.delete(key) }).to eq(0)
      expect(storage.exists?(key)).to be(false)
    end
  end
end
