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

  it "adds a not-null column that defaults to false and keeps the append-only guards" do
    ApplicationRecord.with_connection do |connection|
      described_class.new.down
      expect(connection.column_exists?(:employee_signed_form_uploads, :linked_to_legacy_source)).to be(false)

      described_class.new.up
      column = connection.columns(:employee_signed_form_uploads).find { |item| item.name == "linked_to_legacy_source" }
      expect(column.null).to be(false)
      expect(column.default).to eq("false")
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    ensure
      EmployeeSignedFormUpload.reset_column_information
    end
  end

  it "defaults a new upload to false" do
    company = create(:company)
    upload = create_upload(company: company, employee: create(:employee, company: company), actor: create(:user, company: company, role: "admin"))

    expect(upload.reload.linked_to_legacy_source).to be(false)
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
