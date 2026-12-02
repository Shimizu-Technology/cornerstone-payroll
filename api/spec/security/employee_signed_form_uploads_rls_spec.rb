# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee signed form uploads RLS and composite FKs", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def seed_upload(company, suffix:)
    TenantScope.with_company(company.id) do
      actor = create(:user, company: company, role: "admin")
      employee = create(:employee, company: company)
      election = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 2, 1),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 20),
        received_on: Date.new(2026, 1, 21),
        receipt_method: "paper",
        source: "paper",
        reason: "Paper W-4 #{suffix}",
        created_by: actor
      )
      i9_record = EmployeeI9Record.create!(
        company: company,
        employee: employee,
        employment_span_start: Date.new(2026, 1, 10),
        first_work_day: Date.new(2026, 1, 10),
        form_choice: "new_form"
      )
      w4_upload = EmployeeSignedFormUpload.create!(
        company: company,
        employee: employee,
        uploaded_by: actor,
        form_kind: "w4",
        employee_w4_election: election,
        received_on: Date.new(2026, 1, 21),
        form_year: 2026,
        legibility_confirmed_at: Time.current,
        original_filename: "w4-#{suffix}.pdf",
        content_type: "application/pdf",
        byte_size: 30,
        sha256: Digest::SHA256.hexdigest("w4-bytes-#{suffix}"),
        storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf",
        scan_status: "not_scanned",
        linked_to_legacy_source: false
      )
      i9_upload = EmployeeSignedFormUpload.create!(
        company: company,
        employee: employee,
        uploaded_by: actor,
        form_kind: "i9",
        employee_i9_record: i9_record,
        received_on: Date.new(2026, 1, 21),
        legibility_confirmed_at: Time.current,
        original_filename: "i9-#{suffix}.pdf",
        content_type: "application/pdf",
        byte_size: 30,
        sha256: Digest::SHA256.hexdigest("i9-bytes-#{suffix}"),
        storage_key: "signed_forms/company_#{company.id}/i9/2026/01/#{SecureRandom.uuid}.pdf",
        scan_status: "not_scanned"
      )
      { actor: actor, employee: employee, election: election, i9_record: i9_record, w4_upload: w4_upload, i9_upload: i9_upload }
    end
  end

  it "isolates reads and writes across tenants under the enforced runtime role" do
    company_a = create(:company)
    company_b = create(:company)
    a = seed_upload(company_a, suffix: "a")
    b = seed_upload(company_b, suffix: "b")

    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(company_a.id) do
      expect(EmployeeSignedFormUpload.pluck(:id)).to contain_exactly(a[:w4_upload].id, a[:i9_upload].id)

      expect do
        EmployeeSignedFormUpload.transaction(requires_new: true) do
          EmployeeSignedFormUpload.insert_all!([
            b[:w4_upload].attributes.except("id").merge(
              "storage_key" => "signed_forms/company_#{company_b.id}/w4/2026/01/#{SecureRandom.uuid}.pdf",
              "sha256" => Digest::SHA256.hexdigest("cross-tenant-insert")
            )
          ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
  end

  it "refuses same-company wrong-worker and wrong-form-kind foreign keys at the database boundary" do
    company = create(:company)
    worker_a = seed_upload(company, suffix: "worker-a")
    worker_b = seed_upload(company, suffix: "worker-b")

    TenantScope.as_system(reason: "Verify composite same-worker foreign keys") do
      base = {
        company_id: company.id,
        employee_id: worker_a[:employee].id,
        uploaded_by_id: worker_a[:actor].id,
        received_on: Date.new(2026, 1, 22),
        legibility_confirmed_at: Time.current,
        original_filename: "mismatch.pdf",
        content_type: "application/pdf",
        byte_size: 25,
        scan_status: "not_scanned",
        linked_to_legacy_source: false,
        created_at: Time.current,
        updated_at: Time.current
      }

      # Worker A upload pointing at Worker B's W-4 election (same company!)
      expect do
        EmployeeSignedFormUpload.transaction(requires_new: true) do
          EmployeeSignedFormUpload.insert_all!([
            base.merge(
              form_kind: "w4",
              employee_w4_election_id: worker_b[:election].id,
              sha256: Digest::SHA256.hexdigest("wrong-worker-w4"),
              storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
            )
          ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)

      # Worker A upload pointing at Worker B's I-9 record (same company!)
      expect do
        EmployeeSignedFormUpload.transaction(requires_new: true) do
          EmployeeSignedFormUpload.insert_all!([
            base.merge(
              form_kind: "i9",
              employee_i9_record_id: worker_b[:i9_record].id,
              sha256: Digest::SHA256.hexdigest("wrong-worker-i9"),
              storage_key: "signed_forms/company_#{company.id}/i9/2026/01/#{SecureRandom.uuid}.pdf"
            )
          ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)

      # Worker A W-4 upload replacing Worker B's W-4 upload (same company!)
      expect do
        EmployeeSignedFormUpload.transaction(requires_new: true) do
          EmployeeSignedFormUpload.insert_all!([
            base.merge(
              form_kind: "w4",
              employee_w4_election_id: worker_a[:election].id,
              replaces_upload_id: worker_b[:w4_upload].id,
              sha256: Digest::SHA256.hexdigest("wrong-worker-replace"),
              storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
            )
          ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)

      # Worker A W-4 upload replacing Worker A's I-9 upload (wrong form_kind!)
      expect do
        EmployeeSignedFormUpload.transaction(requires_new: true) do
          EmployeeSignedFormUpload.insert_all!([
            base.merge(
              form_kind: "w4",
              employee_w4_election_id: worker_a[:election].id,
              replaces_upload_id: worker_a[:i9_upload].id,
              sha256: Digest::SHA256.hexdigest("wrong-kind-replace"),
              storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
            )
          ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end
end
