# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202160200_add_linked_to_legacy_source_to_employee_signed_form_uploads")

RSpec.describe AddLinkedToLegacySourceToEmployeeSignedFormUploads do
  def create_upload(company:, employee:, actor:, **attrs)
    election = employee.employee_w4_elections.create!(
      company: company, effective_on: Date.new(2026, 2, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20), received_on: Date.new(2026, 1, 21), receipt_method: "paper",
      source: "paper", reason: "Paper W-4", created_by: actor
    )
    EmployeeSignedFormUpload.create!({
      company: company, employee: employee, uploaded_by: actor, form_kind: "w4", employee_w4_election: election,
      received_on: Date.new(2026, 1, 21), form_year: 2026, legibility_confirmed_at: Time.current,
      original_filename: "w4.pdf", content_type: "application/pdf", byte_size: 24,
      sha256: Digest::SHA256.hexdigest(SecureRandom.hex), scan_status: "not_scanned",
      storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
    }.merge(attrs))
  end

  def upload_attrs(company:, employee:, actor:, election:, **attrs)
    {
      company: company, employee: employee, uploaded_by: actor, form_kind: "w4", employee_w4_election: election,
      received_on: Date.new(2026, 1, 21), form_year: 2026, legibility_confirmed_at: Time.current,
      original_filename: "w4.pdf", content_type: "application/pdf", byte_size: 24,
      sha256: Digest::SHA256.hexdigest(SecureRandom.hex), scan_status: "not_scanned",
      storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
    }.merge(attrs)
  end

  it "adds a nullable column with no default, a check that binds new W-4 rows only, and keeps the append-only guards" do
    ApplicationRecord.with_connection do |connection|
      described_class.new.down
      expect(connection.column_exists?(:employee_signed_form_uploads, :linked_to_legacy_source)).to be(false)

      described_class.new.up
      column = connection.columns(:employee_signed_form_uploads).find { |item| item.name == "linked_to_legacy_source" }
      expect(column.null).to be(true)
      expect(column.default).to be_nil
      check = connection.check_constraints(:employee_signed_form_uploads)
        .find { |item| item.name == "signed_form_uploads_w4_legacy_flag_check" }
      expect(check).to be_present
      expect(check.validate?).to be(false)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    ensure
      EmployeeSignedFormUpload.reset_column_information
    end
  end

  it "stores an explicit flag on a new W-4 upload and refuses a W-4 row without one at the database" do
    company = create(:company)
    employee = create(:employee, company: company)
    actor = create(:user, company: company, role: "admin")
    upload = create_upload(company: company, employee: employee, actor: actor, linked_to_legacy_source: false)
    expect(upload.reload.linked_to_legacy_source).to be(false)

    election = upload.employee_w4_election
    row = upload_attrs(company: company, employee: employee, actor: actor, election: election)
      .except(:company, :employee, :uploaded_by, :employee_w4_election)
      .merge(company_id: company.id, employee_id: employee.id, uploaded_by_id: actor.id, employee_w4_election_id: election.id)
    expect do
      EmployeeSignedFormUpload.transaction(requires_new: true) { EmployeeSignedFormUpload.insert_all!([ row ]) }
    end.to raise_error(ActiveRecord::StatementInvalid, /signed_form_uploads_w4_legacy_flag_check/)
  end

  it "reports a legacy-linked scan from before the migration as true, and a paper one as false" do
    company = create(:company, subdomain_slug: "upgrade-w4-legacy")
    employee = create(:employee, company: company)
    admin = create(:user, company: company, role: "admin", clerk_id: "user_upgrade_legacy")
    legacy = employee.employee_w4_elections.create!(
      company: company, effective_on: Date.new(2026, 2, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20), source: "client_direct", reason: "Entered by the client", created_by: admin
    )
    paper = employee.employee_w4_elections.create!(
      company: company, effective_on: Date.new(2026, 3, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20), received_on: Date.new(2026, 1, 21), receipt_method: "paper",
      source: "paper", reason: "Paper W-4", created_by: admin
    )

    ids = ApplicationRecord.with_connection do |connection|
      described_class.new.down
      EmployeeSignedFormUpload.reset_column_information
      # Rows as they exist before this migration: the column is not there to set.
      base = lambda do |election|
        upload_attrs(company: company, employee: employee, actor: admin, election: election)
          .except(:company, :employee, :uploaded_by, :employee_w4_election)
          .merge(company_id: company.id, employee_id: employee.id, uploaded_by_id: admin.id, employee_w4_election_id: election.id)
      end
      result = EmployeeSignedFormUpload.insert_all!([ base.call(legacy), base.call(paper) ], returning: %w[id])
      described_class.new.up
      result.rows.flatten
    ensure
      EmployeeSignedFormUpload.reset_column_information
    end

    legacy_upload, paper_upload = EmployeeSignedFormUpload.where(id: ids).order(:id).to_a
    expect(legacy_upload.read_attribute(:linked_to_legacy_source)).to be_nil
    expect(legacy_upload.linked_to_legacy_source?).to be(true)
    expect(paper_upload.linked_to_legacy_source?).to be(false)
  end

  it "can't be rolled back once an upload is flagged, and leaves the column in place" do
    company = create(:company)
    employee = create(:employee, company: company)
    actor = create(:user, company: company, role: "admin")
    election = employee.employee_w4_elections.create!(
      company: company, effective_on: Date.new(2026, 2, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20), source: "staff", reason: "Entered by staff", created_by: actor
    )
    EmployeeSignedFormUpload.create!(
      company: company, employee: employee, uploaded_by: actor, form_kind: "w4", employee_w4_election: election,
      received_on: Date.new(2026, 1, 21), form_year: 2026, legibility_confirmed_at: Time.current,
      original_filename: "w4.pdf", content_type: "application/pdf", byte_size: 24, linked_to_legacy_source: true,
      sha256: Digest::SHA256.hexdigest("legacy"), scan_status: "not_scanned",
      storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
    )

    expect { ApplicationRecord.transaction(requires_new: true) { described_class.new.down } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /roll forward/)
    expect(EmployeeSignedFormUpload.connection.column_exists?(:employee_signed_form_uploads, :linked_to_legacy_source)).to be(true)
  end
end
