# frozen_string_literal: true

require "rails_helper"

# p3.06 (#987): the staff Intake Match Review queue behind
# TaxPractice::BaseController. Review revokes the upload token first, creates
# or merges the client and return, moves bank details off the payload,
# attaches the staged uploads, and writes tax_audit_logs in the same
# transaction; a post-review upload with the old token is refused.
RSpec.describe "Api::V1::TaxPractice::IntakeSubmissions", type: :request do
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_intake_preparer", name: "Pat Preparer")
  end
  let(:queue_path) { "/api/v1/tax_practice/intake_submissions" }
  let(:origin) { intake_site!(organization, label: "alpha-review") }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    with_intake_base_domain { example.run }
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  # A submission staged through the public API, with one upload.
  def staged!(answers = intake_answers, upload: true)
    post "/api/v1/public/tax_intake/submissions", params: { submission: answers }, headers: { "Origin" => origin }, as: :json
    expect(response).to have_http_status(:created), response.body
    submission = response.parsed_body.fetch("submission")
    if upload
      upload_with(submission)
      expect(response).to have_http_status(:created), response.body
    end
    submission
  end

  def upload_with(submission)
    post "/api/v1/public/tax_intake/submissions/#{submission['id']}/documents", params: { file: intake_pdf, category: "w2" },
      headers: { "Origin" => origin, TaxIntakeUploadToken::HEADER => submission["upload_token"] }
  end

  def review(id, action, **params)
    post "#{queue_path}/#{id}/#{action}", headers: tax_sign_in(preparer), params: params, as: :json
  end

  it "lists pending submissions with their matched client and shows masked answers and staged uploads" do
    existing = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Existing", last_name: "Client", email: "sample.filer@example.test")
    end
    submission = staged!

    get queue_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    row = response.parsed_body.fetch("submissions").sole
    expect(row).to include("id" => submission["id"], "status" => "pending_review", "first_name" => "Sample",
      "matched_tax_client" => { "id" => existing.id, "display_name" => "Client, Existing" }, "upload_files_count" => 1)

    get "#{queue_path}/#{submission['id']}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    detail = response.parsed_body.fetch("submission")
    expect(detail.fetch("answers")).to include("bank_account_number" => "****6789", "bank_routing_number" => "****6780",
      "date_of_birth" => "****-**-**")
    expect(response.body).not_to include("000123456789", "1985-04-12", "upload_token")
    expect(detail.fetch("documents").sole).to include("scan_status" => "pending", "tax_return_id" => nil)
    expect(tax_audit_entries.select { |entry| entry.actor_user_id == preparer.id }.map(&:event_category)).to eq(%w[read read])
  end

  it "approves a new client: revokes the token, moves bank details, attaches uploads, then refuses the old token" do
    submission = staged!

    review(submission["id"], :approve_new)
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body.fetch("submission")
    expect(body).to include("status" => "approved_new", "upload_open" => false)

    stored = intake_submission(organization, submission["id"])
    expect(stored.upload_token_revoked_at).to be_present
    expect(stored.payload.keys).not_to include("bank_routing_number", "bank_account_number")
    client, tax_return = as_tax_staff(organization) { [ TaxClient.find(stored.tax_client_id), TaxReturn.find(stored.tax_return_id) ] }
    expect(client).to have_attributes(first_name: "Sample", last_name: "Filer", email: "sample.filer@example.test",
      bank_routing_number: "123456780", bank_account_number: "000123456789", wants_direct_deposit: true, is_new_client: true)
    expect(tax_return).to have_attributes(tax_client_id: client.id, tax_year: Date.current.year - 1, source: "public_intake")
    expect(intake_documents(organization, submission["id"]).sole).to have_attributes(tax_client_id: client.id,
      tax_return_id: tax_return.id)

    entry = tax_audit_entries.find { |row| row.action == "tax_intake.approve_new" }
    expect(entry).to have_attributes(outcome: "success", actor_user_id: preparer.id, tax_client_id: client.id,
      resource_id: submission["id"])
    expect(entry.metadata).to include("bank_details_moved" => true, "attached_document_count" => 1)

    # The visitor's token stops working the moment review commits.
    upload_with(submission)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_intake_upload_closed")
    expect(intake_documents(organization, submission["id"]).size).to eq(1)

    review(submission["id"], :reject)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_intake_already_reviewed")

    ready = as_tax_staff(organization) do
      TaxWorkflowStage.seed_defaults!(organization).find { |stage| stage.platform_default_key == "ready_to_sign" }
    end
    post "/api/v1/tax_practice/returns/#{tax_return.id}/transition", headers: tax_sign_in(preparer), as: :json,
      params: { tax_workflow_stage_id: ready.id }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_review_required")
  end

  it "queues the practice company's choices refresh after a review commits once the Tax Practice timekeeping master is on, not after a rejection" do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Existing", last_name: "Client", email: "sample.filer@example.test")
    end
    merged = staged!
    rejected = staged!(intake_answers(tax_year: Date.current.year - 2), upload: false)
    native_clock_master_on!(organization)

    expect { review(merged["id"], :merge) }.to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob).with(organization.id)
    expect(response).to have_http_status(:ok), response.body
    expect { review(rejected["id"], :reject) }.not_to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob)
    expect(response).to have_http_status(:ok), response.body
  end

  it "merges into the matched client, filling blanks and keeping its bank details unless asked to replace them" do
    existing = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Existing", last_name: "Client", email: "sample.filer@example.test",
        bank_routing_number: "011000015", bank_account_number: "987654321")
    end
    kept = staged!
    review(kept["id"], :merge)
    expect(response).to have_http_status(:ok), response.body
    as_tax_staff(organization) do
      expect(existing.reload).to have_attributes(first_name: "Existing", phone: "671-555-0100", bank_account_number: "987654321")
      expect(TaxClient.count).to eq(1)
    end
    expect(intake_submission(organization, kept["id"])).to have_attributes(status: "merged", tax_client_id: existing.id)

    replaced = staged!(intake_answers(tax_year: Date.current.year - 2), upload: false)
    review(replaced["id"], :merge, tax_client_id: existing.id, replace_bank_details: true)
    expect(response).to have_http_status(:ok), response.body
    expect(as_tax_staff(organization) { existing.reload.bank_account_number }).to eq("000123456789")
    expect(intake_submission(organization, replaced["id"]).payload).not_to have_key("bank_account_number")
  end

  it "keeps a matched submission separate as a new client, and refuses another organization's client" do
    other_client = as_tax_staff(other_org) { TaxClient.create!(organization: other_org, first_name: "Other", last_name: "Org") }
    matched = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Same", last_name: "Email", email: "sample.filer@example.test")
    end
    submission = staged!(upload: false)
    expect(intake_submission(organization, submission["id"]).matched_tax_client_id).to eq(matched.id)

    review(submission["id"], :merge, tax_client_id: other_client.id)
    expect(response).to have_http_status(:not_found)

    review(submission["id"], :keep_separate)
    expect(response).to have_http_status(:ok), response.body
    stored = intake_submission(organization, submission["id"])
    expect(stored).to have_attributes(status: "kept_separate", matched_tax_client_id: matched.id)
    expect(stored.tax_client_id).not_to eq(matched.id)
    as_tax_staff(organization) do
      expect(TaxClient.find(stored.tax_client_id).first_name).to eq("Sample")
      expect(matched.reload).to have_attributes(first_name: "Same", last_name: "Email", bank_account_number: nil)
    end
  end

  it "rejects: no client, uploads tombstoned and their stored objects removed" do
    submission = staged!
    document = intake_documents(organization, submission["id"]).sole
    quarantined = TaxDocumentStorage::LOCAL_ROOT.join("quarantine", document.quarantine_key)
    expect(File.exist?(quarantined)).to be(true)

    expect { review(submission["id"], :reject) }.not_to(change { as_tax_staff(organization) { TaxClient.count } })
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("storage_purged" => true)
    expect(intake_submission(organization, submission["id"])).to have_attributes(status: "rejected", tax_client_id: nil)
    expect(intake_documents(organization, submission["id"]).sole).to have_attributes(quarantine_key: nil, tax_return_id: nil,
      client_visible: false, deleted_by_id: preparer.id)
    expect(File.exist?(quarantined)).to be(false)
  end

  it "rejects cleanly after the quarantine cleanup already tombstoned an upload, leaving that object to its leftover pass" do
    submission = staged!
    upload_with(submission)
    first, second = intake_documents(organization, submission["id"])
    TenantScope.as_tax_system(reason: "Spec cleanup tombstone", actor: "spec") do
      TaxReturnDocument.where(id: first.id).update_all(deleted_at: Time.current, client_visible: false)
    end

    review(submission["id"], :reject)
    expect(response).to have_http_status(:ok), response.body
    # The earlier tombstone still holds its key, so storage isn't fully purged yet.
    expect(response.parsed_body).to include("storage_purged" => false)
    expect(intake_submission(organization, submission["id"])).to have_attributes(status: "rejected")
    first_after, second_after = intake_documents(organization, submission["id"])
    expect(second_after).to have_attributes(quarantine_key: nil, deleted_at: be_present)
    expect(File.exist?(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", second.quarantine_key))).to be(false)
    # Never cleared without its object being removed.
    expect(first_after.quarantine_key).to eq(first.quarantine_key)
    expect(File.exist?(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", first.quarantine_key))).to be(true)
  end

  it "keeps a committed rejection a 200 with storage_purged false when the key clear or its audit entry fails" do
    submission = staged!
    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      raise ActiveRecord::StatementInvalid, "spec audit outage" if attributes[:action] == "tax_intake.reject_storage_purged"

      original.call(**attributes)
    end

    review(submission["id"], :reject)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("storage_purged" => false)
    expect(response.parsed_body.dig("submission", "status")).to eq("rejected")
    expect(intake_submission(organization, submission["id"])).to have_attributes(status: "rejected", tax_client_id: nil)
    # The key clear rolled back with its audit entry, so the cleanup job retries it.
    expect(intake_documents(organization, submission["id"]).sole).to have_attributes(deleted_at: be_present,
      quarantine_key: be_present)
  end

  it "attaches clean and pending uploads but never an infected one, and a later scan files into the return's vault" do
    clean_scanner = Class.new do
      def initial_status = "pending"
      def scan(document:, storage:) = storage.download(document.scan_storage_keys.first) && "clean"
    end.new
    submission = staged!(upload: false)
    TaxDocumentScanner.adapter = clean_scanner
    perform_enqueued_jobs { upload_with(submission) }
    upload_with(submission)
    upload_with(submission)
    clean, infected, pending = intake_documents(organization, submission["id"])
    TenantScope.as_tax_system(reason: "Spec infected verdict", actor: "spec") do
      TaxReturnDocument.where(id: infected.id).update_all(scan_status: "infected", scanned_at: Time.current)
    end
    expect([ clean.scan_status, pending.scan_status ]).to eq(%w[clean pending])

    review(submission["id"], :approve_new)
    expect(response).to have_http_status(:ok), response.body
    stored = intake_submission(organization, submission["id"])
    attached = intake_documents(organization, submission["id"]).index_by(&:id)
    expect(attached.fetch(clean.id)).to have_attributes(tax_return_id: stored.tax_return_id)
    expect(attached.fetch(pending.id)).to have_attributes(tax_return_id: stored.tax_return_id)
    expect(attached.fetch(infected.id)).to have_attributes(tax_return_id: nil, tax_client_id: nil)
    entry = tax_audit_entries.find { |row| row.action == "tax_intake.approve_new" }
    expect(entry.metadata).to include("attached_document_count" => 2)

    ScanTaxReturnDocumentJob.perform_now(pending.id, organization.id)
    promoted = intake_documents(organization, submission["id"]).find { |document| document.id == pending.id }
    expect(promoted).to have_attributes(scan_status: "clean", quarantine_key: nil)
    expect(promoted.storage_key).to start_with("tax_vault/org/#{organization.id}/tax_returns/#{stored.tax_return_id}/")
  ensure
    TaxDocumentScanner.adapter = nil
  end

  it "rechecks the merge target under its lock and replaces all four bank fields together" do
    archived = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Archived", last_name: "Client").tap { |client| client.archive!(preparer) }
    end
    submission = staged!(intake_answers(bank_account_number: nil, wants_direct_deposit: false, bank_account_type: nil), upload: false)
    review(submission["id"], :merge, tax_client_id: archived.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_intake_merge_target_invalid")

    # The service refuses too when the client changed after the request's check.
    refused_code = nil
    as_tax_staff(organization) do
      TaxIntakeSubmission.transaction(requires_new: true) do
        row = TaxIntakeSubmission.lock.find(submission["id"])
        TaxIntakeReview.new(submission: row, organization: organization, reviewer: preparer).merge!(archived)
      rescue TaxIntakeReview::Refused => error
        refused_code = error.code
        raise ActiveRecord::Rollback
      end
    end
    expect(refused_code).to eq("tax_intake_merge_target_invalid")
    expect(intake_submission(organization, submission["id"])).to have_attributes(status: "pending_review",
      upload_token_revoked_at: nil)

    target = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Banked", last_name: "Client", bank_routing_number: "011000015",
        bank_account_number: "987654321", bank_account_type: "savings")
    end
    review(submission["id"], :merge, tax_client_id: target.id, replace_bank_details: true)
    expect(response).to have_http_status(:ok), response.body
    expect(as_tax_staff(organization) { target.reload }).to have_attributes(bank_routing_number: "123456780",
      bank_account_number: nil, bank_account_type: nil, wants_direct_deposit: false)
  end

  it "is paused with the rest of the API during write maintenance" do
    submission = staged!(upload: false)
    original = ENV.fetch("WRITE_MAINTENANCE", nil)
    ENV["WRITE_MAINTENANCE"] = "true"
    review(submission["id"], :approve_new)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "write_maintenance")
  ensure
    original.nil? ? ENV.delete("WRITE_MAINTENANCE") : ENV["WRITE_MAINTENANCE"] = original
  end

  it "refuses a submission from another organization (404) and staff without a grant (403)" do
    submission = staged!(upload: false)
    outsider = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_intake_outsider")
    tax_workspace_on!(other_org)
    tax_grant!(outsider, other_org)
    post "#{queue_path}/#{submission['id']}/approve_new", headers: tax_sign_in(outsider), as: :json
    expect(response).to have_http_status(:not_found)

    ungranted = create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_intake_ungranted")
    get queue_path, headers: tax_sign_in(ungranted)
    expect(response).to have_http_status(:forbidden)
    expect(intake_submission(organization, submission["id"])).to be_pending_review
  end
end
