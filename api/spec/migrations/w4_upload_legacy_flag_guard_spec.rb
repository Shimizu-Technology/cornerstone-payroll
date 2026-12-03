# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261203220300_require_legacy_flag_for_new_w4_uploads")

RSpec.describe "W-4 upload legacy flag guard" do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company:) }
  let(:actor) { create(:user, company:, role: "admin") }
  let(:election) do
    employee.employee_w4_elections.create!(
      company:, effective_on: Date.new(2026, 2, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20), received_on: Date.new(2026, 1, 21), receipt_method: "paper",
      source: "paper", reason: "Paper W-4", created_by: actor
    )
  end

  def insert_upload(kind, linked_to_legacy_source: nil)
    EmployeeSignedFormUpload.insert_all!([ {
      company_id: company.id, employee_id: employee.id, uploaded_by_id: actor.id, form_kind: kind,
      employee_w4_election_id: kind == "w4" ? election.id : nil, linked_to_legacy_source:,
      received_on: Date.new(2026, 1, 21), legibility_confirmed_at: Time.current,
      original_filename: "#{kind}.pdf", content_type: "application/pdf", byte_size: 24,
      sha256: Digest::SHA256.hexdigest(SecureRandom.uuid),
      storage_key: "signed_forms/company_#{company.id}/#{kind}/2026/01/#{SecureRandom.uuid}.pdf"
    } ], returning: %w[id]).rows.first.first
  end

  it "rejects a direct W-4 insert with a NULL flag" do
    expect {
      ApplicationRecord.transaction(requires_new: true) { insert_upload("w4") }
    }.to raise_error(ActiveRecord::StatementInvalid, /signed_form_uploads_w4_legacy_flag_check/) do |error|
      expect(error.cause).to be_a(PG::CheckViolation)
    end
  end

  it "accepts a direct non-W-4 insert with a NULL flag" do
    expect(EmployeeSignedFormUpload.find(insert_upload("w9")).linked_to_legacy_source).to be_nil
  end

  it "round-trips the constraint without classifying earlier W-4 uploads" do
    migration = RequireLegacyFlagForNewW4Uploads.new
    migration.down
    upload = EmployeeSignedFormUpload.find(insert_upload("w4"))

    expect { migration.up }.not_to change { upload.reload.attributes }
    expect(upload.linked_to_legacy_source).to be_nil
    expect(EmployeeSignedFormUpload.find(insert_upload("w4", linked_to_legacy_source: false)).linked_to_legacy_source).to be(false)
  end
end
