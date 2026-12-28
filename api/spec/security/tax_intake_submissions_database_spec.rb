# frozen_string_literal: true

require "rails_helper"

# p3.06 (#987): staged Public Personal Tax Intake, proven under the real
# non-owner payroll_app role. An intake session reads and writes only its own
# submission and staged uploads, never a live tax client or return; staff
# review revokes the upload token in PostgreSQL as well as in the app; and a
# reviewed submission and its attached uploads can't be moved back.
RSpec.describe "Tax intake submissions database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }
  let(:quarantine) { TaxDocumentStorage::QUARANTINE_PREFIX }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def submit!(organization, email: "taxpayer@example.test", submitted_at: Time.current, expires_at: 1.day.from_now)
    id = SecureRandom.uuid
    TenantScope.with_public_tax_intake(organization.id, id) do
      TaxIntakeSubmission.create!(id: id, organization: organization, submitted_at: submitted_at,
        payload: { "first_name" => "Sample", "last_name" => "Filer", "email" => email, "bank_account_number" => "000123456789" },
        upload_token_digest: SecureRandom.hex(32), upload_token_expires_at: expires_at)
    end
  end

  def stage!(submission)
    TenantScope.with_public_tax_intake(submission.organization_id, submission.id) do
      TaxReturnDocument.create!(organization_id: submission.organization_id, tax_intake_submission: submission, category: "w2",
        filename: "w2.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, client_visible: true,
        scan_status: "pending", upload_source: "public_intake",
        quarantine_key: TaxDocumentStorage.key_for(quarantine, organization_id: submission.organization_id,
          tax_intake_submission_id: submission.id, filename: "w2.pdf"))
    end
  end

  def insert_staged_sql(organization_id, submission_id)
    key = "#{quarantine}org/#{organization_id}/tax_intake/#{submission_id}/x/y.pdf"
    "INSERT INTO tax_return_documents (organization_id, tax_intake_submission_id, filename, content_type, byte_size, " \
      "checksum_sha256, quarantine_key, upload_source, client_visible, created_at, updated_at) VALUES (#{organization_id}, " \
      "'#{submission_id}', 'x.pdf', 'application/pdf', 1, '#{'b' * 64}', '#{key}', 'public_intake', true, now(), now())"
  end

  def ids(table)
    connection.select_values("SELECT id FROM #{table} ORDER BY id")
  end

  it "registers the table as an isolated Tax table (EXPECT_RLS=270, Tax=27, Website=7, ISO_FUNCS=11)" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_intake_submissions")
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_intake_submissions")
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_intake_submissions" }
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_intake_insert:a:permissive tax_intake_select:r:permissive tax_intake_update:w:permissive
        tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive])
    document_insert = connection.select_value("SELECT with_check FROM pg_policies WHERE tablename = 'tax_return_documents' " \
      "AND policyname = 'tax_intake_insert'")
    expect(document_insert).to include("upload_token_revoked_at IS NULL", "upload_token_expires_at > now()", "'pending'::text",
      "'public_intake'::text", "tax_return_id IS NULL", "app_try_tax_intake_submission_id()")
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "isolates an intake session to its own submission and staged uploads as payroll_app" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    sub_a = submit!(org_a)
    sub_b = submit!(org_a)
    sub_c = submit!(org_b)
    doc_a = stage!(sub_a)
    doc_b = stage!(sub_b)
    doc_c = stage!(sub_c)

    TenantScope.with_public_tax_intake(org_a.id, sub_a.id) do
      expect(ids("tax_intake_submissions")).to eq([ sub_a.id ])
      expect(ids("tax_return_documents")).to eq([ doc_a.id ])
      expect(connection.exec_update("UPDATE tax_intake_submissions SET upload_files_count = upload_files_count + 1 " \
        "WHERE id <> '#{sub_a.id}'")).to eq(0)
      expect(connection.exec_update("UPDATE tax_return_documents SET description = 'x' WHERE id = #{doc_b.id}")).to eq(0)
      refused(/row-level security/) { connection.execute(insert_staged_sql(org_a.id, sub_b.id)) }
    end
    TenantScope.with_public_tax_intake(org_a.id, sub_b.id) do
      expect(ids("tax_intake_submissions")).to eq([ sub_b.id ])
      expect(ids("tax_return_documents")).to eq([ doc_b.id ])
    end
    # The right submission under another organization sees nothing.
    TenantScope.with_public_tax_intake(org_b.id, sub_a.id) do
      expect(ids("tax_intake_submissions")).to be_empty
      expect(ids("tax_return_documents")).to be_empty
    end
    TenantScope.with_tax_staff(org_a.id) do
      expect(ids("tax_intake_submissions")).to match_array([ sub_a.id, sub_b.id ])
      expect(ids("tax_return_documents")).to eq([ doc_a.id, doc_b.id ].sort)
    end
    TenantScope.with_company(company_a.id) { expect(ids("tax_intake_submissions")).to be_empty }
    TenantScope.as_system(reason: "Prove Payroll system mode can't see intake") { expect(ids("tax_intake_submissions")).to be_empty }
    client = TenantScope.with_tax_staff(org_a.id) { TaxClient.create!(organization: org_a, first_name: "Portal", last_name: "Client") }
    TenantScope.with_tax_portal(org_a.id, client.id) do
      expect(ids("tax_intake_submissions")).to be_empty
      expect(ids("tax_return_documents")).to be_empty
    end
    expect { TaxIntakeSubmission.count }.to raise_error(TenantScope::MissingContextError, /tax_intake_submissions/)
    TenantScope.as_tax_system(reason: "Count every intake submission", actor: "spec") do
      expect(ids("tax_intake_submissions")).to match_array([ sub_a.id, sub_b.id, sub_c.id ])
      expect(ids("tax_return_documents")).to include(doc_c.id)
    end
  end

  it "never lets an intake session read, create or change a live tax client or return" do
    client, tax_return = TenantScope.with_tax_staff(org_a.id) do
      existing = TaxClient.create!(organization: org_a, first_name: "Existing", last_name: "Filer", email: "match@example.test")
      [ existing, TaxReturn.create!(organization: org_a, tax_client: existing, tax_year: 2026) ]
    end
    enforce_as_runtime_role!
    id = SecureRandom.uuid

    TenantScope.with_public_tax_intake(org_a.id, id) do
      # The match answers only the id, and the visitor's session can't read it.
      expect(connection.select_value("SELECT tax_intake_match_email_digest(#{org_a.id}, 'Match@Example.test')")).to eq(client.id)
      expect(ids("tax_clients")).to be_empty
      expect(ids("tax_returns")).to be_empty
      expect(connection.exec_update("UPDATE tax_clients SET first_name = 'Changed'")).to eq(0)
      expect(connection.exec_update("UPDATE tax_returns SET notes = 'Changed'")).to eq(0)
      refused(/row-level security/) do
        connection.execute("INSERT INTO tax_clients (organization_id, client_type, first_name, last_name, created_at, updated_at) " \
          "VALUES (#{org_a.id}, 'individual', 'New', 'Client', now(), now())")
      end
      # A submission can't claim a live client or return on the way in.
      refused(/row-level security|tax_intake_submission_guarded/) do
        TaxIntakeSubmission.create!(id: id, organization: org_a, tax_client_id: client.id, tax_return_id: tax_return.id,
          payload: {}, upload_token_digest: SecureRandom.hex(32), upload_token_expires_at: 1.day.from_now, submitted_at: Time.current)
      end
    end
    TenantScope.with_tax_staff(org_a.id) do
      expect(TaxClient.find(client.id).first_name).to eq("Existing")
      expect(TaxClient.for_organization(org_a).count).to eq(1)
    end
  end

  it "refuses uploads and counter updates in PostgreSQL once staff revoke the token or it expires" do
    enforce_as_runtime_role!
    submission = submit!(org_a)
    stage!(submission)
    expired = submit!(org_a, submitted_at: 2.days.ago, expires_at: 1.day.ago)

    TenantScope.with_public_tax_intake(org_a.id, expired.id) do
      refused(/row-level security/) { connection.execute(insert_staged_sql(org_a.id, expired.id)) }
      expect(TaxIntakeSubmission.lock.find_by(id: expired.id)).to be_nil
    end

    TenantScope.with_tax_staff(org_a.id) { TaxIntakeSubmission.find(submission.id).update!(upload_token_revoked_at: Time.current) }
    TenantScope.with_public_tax_intake(org_a.id, submission.id) do
      refused(/row-level security/) { connection.execute(insert_staged_sql(org_a.id, submission.id)) }
      expect(TaxIntakeSubmission.lock.find_by(id: submission.id)).to be_nil
      expect(connection.exec_update("UPDATE tax_intake_submissions SET upload_files_count = upload_files_count + 1")).to eq(0)
    end
  end

  it "keeps an intake session to its own upload counters and a reviewed submission final" do
    enforce_as_runtime_role!
    submission = submit!(org_a)
    document = stage!(submission)
    tombstoned = stage!(submission)
    infected = stage!(submission)
    TenantScope.with_tax_staff(org_a.id) { TaxReturnDocument.find(tombstoned.id).update!(deleted_at: Time.current, client_visible: false) }
    TenantScope.as_tax_system(reason: "Settle a spec upload infected", actor: "spec") do
      TaxReturnDocument.where(id: infected.id).update_all(scan_status: "infected", scanned_at: Time.current)
    end
    client, tax_return = TenantScope.with_tax_staff(org_a.id) do
      created = TaxClient.create!(organization: org_a, first_name: "Reviewed", last_name: "Filer")
      [ created, TaxReturn.create!(organization: org_a, tax_client: created, tax_year: 2026) ]
    end

    TenantScope.with_public_tax_intake(org_a.id, submission.id) do
      expect(connection.exec_update("UPDATE tax_intake_submissions SET upload_files_count = 1, upload_bytes_total = 10")).to eq(1)
      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET matched_tax_client_id = #{client.id}") }
      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET upload_files_count = 0") }
      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET upload_token_digest = '#{'c' * 64}'") }
    end

    TenantScope.with_tax_staff(org_a.id) do
      staged = TaxReturnDocument.where(id: document.id)
      # Not attachable before review, and counters change only with an upload.
      refused(/tax_return_document_guarded/) { staged.update_all(tax_client_id: client.id, tax_return_id: tax_return.id) }
      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET upload_files_count = 5") }

      row = TaxIntakeSubmission.find(submission.id)
      row.update!(upload_token_revoked_at: Time.current)
      row.update!(status: "approved_new", tax_client: client, tax_return: tax_return, reviewed_at: Time.current, reviewed_by: staff_a,
        payload: row.scrubbed_payload)
      expect(staged.update_all(tax_client_id: client.id, tax_return_id: tax_return.id)).to eq(1)
      # A tombstoned or infected upload is never attached, even to its own reviewed submission's client.
      [ tombstoned, infected ].each do |refused_document|
        refused(/tax_return_document_guarded/) do
          TaxReturnDocument.where(id: refused_document.id).update_all(tax_client_id: client.id, tax_return_id: tax_return.id)
        end
      end

      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET upload_token_revoked_at = NULL") }
      refused(/tax_intake_submission_guarded/) { connection.execute("UPDATE tax_intake_submissions SET status = 'rejected'") }
      refused(/tax_intake_submission_guarded/) { connection.execute("DELETE FROM tax_intake_submissions") }
      refused(/tax_return_document_guarded/) { staged.update_all(tax_intake_submission_id: SecureRandom.uuid) }
      other = TaxReturn.create!(organization: org_a, tax_client: client, tax_year: 2025)
      refused(/tax_return_document_guarded/) { staged.update_all(tax_return_id: other.id) }
      expect(TaxIntakeSubmission.find(submission.id).payload).not_to have_key("bank_account_number")
    end

    # Attached, or left behind after review revoked the token, nothing is
    # visible to the intake session any more.
    TenantScope.with_public_tax_intake(org_a.id, submission.id) { expect(ids("tax_return_documents")).to be_empty }
  end
end
