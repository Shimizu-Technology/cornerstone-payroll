# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261202180300_index_digital_w9_links")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261202180000_add_w9_digital_module_switch_key")

RSpec.describe "Digital W-9 migrations and database constraints" do
  include W9SpecHelpers

  before { stub_w9_fingerprint_key! }

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor_a) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      email: "contractor-a@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:contractor_b) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      email: "contractor-b@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW, w9_on_file: false)
  end
  let(:w2_employee) { create(:employee, company: company, employment_type: "hourly", ssn_encrypted: "900-44-1111") }

  it "enforces same-worker and same-form-kind composite foreign keys at the database boundary" do
    TenantScope.with_company(company.id) do
      contractor_a
      contractor_b
      w2_employee
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      ceremony = create_approved_w9_ceremony!

      # 1. Paper upload belonging to contractor B cannot be linked to contractor A's W-9 submission.
      upload_b = SignedFormUploadService.new(
        company: company, employee: contractor_b, actor: admin, form_kind: "w9",
        file: synthetic_pdf_upload(filename: "b-w9.pdf"), received_on: Date.current, legibility_confirmed: true
      ).call!

      payload = QuickbooksHistory::CanonicalJson.normalize("form_revision" => "2024-03", "paper_upload_id" => upload_b.id)
      payload_sha = Digest::SHA256.hexdigest(JSON.generate(payload))

      expect do
        EmployeeW9Submission.transaction(requires_new: true) do
          EmployeeW9Submission.insert_all!([ {
            company_id: company.id, employee_id: contractor_a.id, source: "paper_upload",
            form_revision: "2024-03", signed_form_upload_id: upload_b.id, upload_form_kind: "w9",
            payload: payload, payload_sha256: payload_sha, received_on: Date.current,
            access_events: [], created_at: Time.current
          } ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w9_submissions_signed_form_upload/)

      # 2. A W-4 upload for contractor A cannot be linked to contractor A's W-9 submission (form_kind mismatch).
      enable_w4_switch!(company, admin)
      w4_election = EmployeeW4Election.create!(
        company: company, employee: w2_employee, source: "paper",
        effective_on: Date.current, filing_status: "single", w4_form_version: 2026,
        w4_signed_on: Date.current, received_on: Date.current, receipt_method: "paper",
        reason: "Synthetic paper W-4"
      )
      w4_upload = SignedFormUploadService.new(
        company: company, employee: w2_employee, actor: admin, form_kind: "w4",
        employee_w4_election_id: w4_election.id,
        file: synthetic_pdf_upload(filename: "w4.pdf", content: "%PDF-1.4\n%w4\n%%EOF\n"),
        received_on: Date.current, legibility_confirmed: true
      ).call!

      expect do
        EmployeeW9Submission.transaction(requires_new: true) do
          EmployeeW9Submission.insert_all!([ {
            company_id: company.id, employee_id: w2_employee.id, source: "paper_upload",
            form_revision: "2024-03", signed_form_upload_id: w4_upload.id, upload_form_kind: "w9",
            payload: payload, payload_sha256: payload_sha, received_on: Date.current,
            access_events: [], created_at: Time.current
          } ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w9_submissions_signed_form_upload/)

      # 3. Contractor B's invite cannot be linked to contractor A's submission.
      invite_b = W9InviteService.create!(
        company: company, employee: contractor_b, actor: admin,
        recipient_email: contractor_b.email, email_binding_confirmed: true
      ).invite
      built = W9PayloadBuilder.new(synthetic_w9_entries).call!
      tin_key = EmployeeTaxIdHistory.capture_w9_version!(contractor_a, built)

      expect do
        EmployeeW9Submission.transaction(requires_new: true) do
          EmployeeW9Submission.insert_all!([ {
            company_id: company.id, employee_id: contractor_a.id, source: "contractor_esigned",
            form_revision: "2024-03", ceremony_version_id: ceremony.id, ceremony_digest: ceremony.digest,
            invite_id: invite_b.id, payload: built.payload, payload_sha256: built.payload_sha256,
            w9_tin_key: tin_key, requester_text: "Synthetic requester", typed_name: "Jordan Synthetic", signed_at: Time.current,
            received_on: Date.current, ip_address: "127.0.0.1", user_agent: "RSpec",
            session_ref_sha256: "a" * 64, auth_method: "invite_email_otp", verified_at: 1.minute.ago,
            access_events: [], pdf_storage_key: "w9_evidence/test/#{SecureRandom.uuid}.pdf",
            pdf_sha256: "b" * 64, renderer_version: W9OfficialPdf::VERSION, created_at: Time.current
          } ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w9_submissions_invite/)

      # 4. Contractor B's submission cannot be linked to contractor A's review request.
      upload_b2 = SignedFormUploadService.new(
        company: company, employee: contractor_b, actor: admin, form_kind: "w9",
        file: synthetic_pdf_upload(filename: "b2-w9.pdf", content: "%PDF-1.4\n%b2\n%%EOF\n"),
        received_on: Date.current, legibility_confirmed: true
      ).call!
      sub_b_payload = QuickbooksHistory::CanonicalJson.normalize("form_revision" => "2024-03", "paper_upload_id" => upload_b2.id)
      sub_b = EmployeeW9Submission.create!(
        company: company, employee: contractor_b, source: "paper_upload", form_revision: "2024-03",
        signed_form_upload: upload_b2, upload_form_kind: "w9",
        payload: sub_b_payload, payload_sha256: Digest::SHA256.hexdigest(JSON.generate(sub_b_payload)),
        received_on: Date.current, access_events: []
      )

      expect do
        EmployeeW9ReviewRequest.transaction(requires_new: true) do
          EmployeeW9ReviewRequest.insert_all!([ {
            company_id: company.id, employee_id: contractor_a.id, employee_w9_submission_id: sub_b.id,
            status: "pending", created_at: Time.current, updated_at: Time.current
          } ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w9_review_requests_submission/)
    end
  end

  it "rejects raw TIN keys inside employee_w9_submissions.payload at the database check constraint" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      upload = SignedFormUploadService.new(
        company: company, employee: contractor_a, actor: admin, form_kind: "w9",
        file: synthetic_pdf_upload(filename: "raw-tin-check.pdf", content: "%PDF-1.4\n%check\n%%EOF\n"),
        received_on: Date.current, legibility_confirmed: true
      ).call!

      bad_payload = { "tin" => W9SpecHelpers::SYNTHETIC_SSN }
      expect do
        EmployeeW9Submission.transaction(requires_new: true) do
          EmployeeW9Submission.insert_all!([ {
            company_id: company.id, employee_id: contractor_a.id, source: "paper_upload",
            form_revision: "2024-03", signed_form_upload_id: upload.id, upload_form_kind: "w9",
            payload: bad_payload, payload_sha256: Digest::SHA256.hexdigest(JSON.generate(bad_payload)),
            received_on: Date.current, access_events: [], created_at: Time.current
          } ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /w9_submissions_masked_payload_check/)
    end
  end

  it "refuses rollback when ceremony or module-switch history exists" do
    W9CeremonyVersion.ensure_draft!
    expect do
      ActiveRecord::Base.transaction(requires_new: true) { CreateDigitalW9Tables.new.down }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /roll back the application code/)
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    expect do
      ActiveRecord::Base.transaction(requires_new: true) { AddW9DigitalModuleSwitchKey.new.down }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /roll back the application code/)
  end

  it "rejects a null upload kind and missing or JSON-null electronic TIN type on direct inserts" do
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      paper = W9PaperUploadService.new(company: company, employee: contractor_a, actor: admin,
        file: synthetic_pdf_upload, received_on: Date.current, legibility_confirmed: true).call!
      paper_row = paper.submission.attributes.except("id").merge("upload_form_kind" => nil)
      expect do
        EmployeeW9Submission.transaction(requires_new: true) { EmployeeW9Submission.insert_all!([ paper_row ]) }
      end.to raise_error(ActiveRecord::StatementInvalid, /w9_submissions_upload_kind_check|w9_submissions_source_fields_check/)

      ceremony = create_approved_w9_ceremony!
      invite = W9InviteService.create!(company: company, employee: contractor_a, actor: admin,
        recipient_email: contractor_a.email, email_binding_confirmed: true).invite
      [ {}, { "tin_type" => nil } ].each do |payload|
        expect do
          EmployeeW9Submission.transaction(requires_new: true) do
            EmployeeW9Submission.insert_all!([ {
              company_id: company.id, employee_id: contractor_a.id, source: "contractor_esigned",
              ceremony_version_id: ceremony.id, ceremony_digest: ceremony.digest, invite_id: invite.id,
              payload: payload, payload_sha256: Digest::SHA256.hexdigest(JSON.generate(payload)),
              requester_text: company.name, typed_name: "Synthetic Contractor",
              received_on: Date.current, ip_address: "127.0.0.1", user_agent: "RSpec",
              session_ref_sha256: "a" * 64, auth_method: "invite_email_otp", verified_at: 1.minute.ago,
              signed_at: Time.current, pdf_storage_key: "w9_evidence/test/synthetic.pdf",
              pdf_sha256: "b" * 64, renderer_version: W9OfficialPdf::VERSION, created_at: Time.current
            } ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /w9_submissions_source_fields_check/)
      end
    end
  end

  def enable_w4_switch!(company, actor)
    summary_latest = CompanyModuleSwitch.where(company: company, key: "hr.w4_summary").order(id: :desc).first
    unless summary_latest&.open?
      ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: actor, expected_id: summary_latest&.id, checks: {})
    end
    digital_latest = CompanyModuleSwitch.where(company: company, key: W4PaperEntryService::KEY).order(id: :desc).first
    return if digital_latest&.open?

    ModuleSwitch.turn_on!(company, W4PaperEntryService::KEY, actor: actor, expected_id: digital_latest&.id,
      checks: { "staff_script" => "Passed" }, session_claims: second_factor_claims)
  end
end

RSpec.describe IndexDigitalW9Links do
  self.use_transactional_tests = false

  it "removes an invalid concurrent index and can rerun after all indexes are valid" do
    ApplicationRecord.with_connection do |connection|
      original_path = connection.schema_search_path
      schema = "w9_index_retry_#{SecureRandom.hex(6)}"
      connection.create_schema(schema)
      connection.schema_search_path = schema
      connection.execute(<<~SQL)
        CREATE TABLE employee_signed_form_uploads (company_id bigint, employee_id bigint, form_kind text, sha256 text);
        CREATE TABLE employee_w9_submissions (id bigint PRIMARY KEY, invite_id bigint, signed_form_upload_id bigint);
        CREATE TABLE employee_w9_review_requests (id bigint PRIMARY KEY, employee_id bigint, employee_w9_submission_id bigint, status text);
        INSERT INTO employee_w9_review_requests VALUES (1, 10, 5, 'pending'), (2, 10, 6, 'pending');
      SQL
      index_valid = lambda do
        connection.select_value(<<~SQL)
          SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass('idx_w9_review_requests_one_pending')
        SQL
      end

      migration = described_class.new
      expect { migration.up }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(index_valid.call).to be(false)
      connection.execute("DELETE FROM employee_w9_review_requests WHERE id = 2")

      migration.up
      migration.up

      expect(index_valid.call).to be(true)
      expect(connection.indexes(:employee_signed_form_uploads).map(&:name)).to include("idx_signed_form_uploads_w9_unique_sha256")
      expect(connection.indexes(:employee_w9_submissions).map(&:name)).to include(
        "idx_w9_submissions_once_per_invite",
        "idx_w9_submissions_once_per_upload"
      )
      expect(connection.indexes(:employee_w9_review_requests).map(&:name)).to include(
        "idx_w9_review_requests_once_per_submission",
        "idx_w9_review_requests_one_pending"
      )
    ensure
      connection.schema_search_path = original_path
      connection.drop_schema(schema, if_exists: true)
    end
  end
end
