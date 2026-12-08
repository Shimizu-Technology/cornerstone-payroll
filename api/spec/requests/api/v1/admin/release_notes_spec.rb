# frozen_string_literal: true

require "rails_helper"
require "base64"

RSpec.describe "Api::V1::Admin::ReleaseNotes", type: :request do
  let!(:organization) { create(:organization) }
  let!(:other_organization) { create(:organization) }
  let!(:company_a) { create(:company, organization: organization, name: "Harbor Foods") }
  let!(:other_org_company) { create(:company, organization: other_organization, name: "Other Firm Client") }

  let!(:super_admin) { create(:user, organization: organization, company: company_a, role: "super_admin") }
  let!(:org_admin) { create(:user, organization: organization, company: company_a, role: "org_admin") }
  let!(:regular_admin) { create(:user, organization: organization, company: company_a, role: "admin") }
  let!(:manager) { create(:user, organization: organization, company: company_a, role: "manager") }
  let!(:accountant) { create(:user, organization: organization, company: company_a, role: "accountant") }
  let!(:client_user) { create(:user, :with_client_assignment, organization: organization, company: company_a, role: "client") }
  let!(:other_org_admin) { create(:user, organization: other_organization, company: other_org_company, role: "org_admin") }

  let(:png_bytes) do
    Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=").b
  end

  def act_as(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
  end

  def uploaded_png(filename: "demo-screen.png")
    file = Tempfile.new([ "demo-screen", ".png" ])
    file.binmode
    file.write(png_bytes)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, "image/png", original_filename: filename)
  end

  describe "authorization boundaries" do
    it "refuses client users, regular admins, managers, and accountants from authoring or viewing drafts" do
      draft = create(:release_note, organization: organization, status: "draft", title: "Secret draft")

      [ client_user, regular_admin, manager, accountant ].each do |actor|
        act_as(actor)

        get "/api/v1/admin/release_notes"
        expect(response).to have_http_status(:forbidden), "expected #{actor.role} to be forbidden from index"

        post "/api/v1/admin/release_notes", params: {
          release_note: {
            title: "Unauthorized",
            what_changed: "Nope",
            why: "Nope",
            audience: "firm_staff",
            category: "new",
            released_on: "2026-12-08"
          }
        }
        expect(response).to have_http_status(:forbidden), "expected #{actor.role} to be forbidden from create"

        post "/api/v1/admin/release_notes/#{draft.id}/publish"
        expect(response).to have_http_status(:forbidden), "expected #{actor.role} to be forbidden from publish"
      end
    end

    it "prevents cross-organization access by an org_admin" do
      other_note = create(:release_note, organization: other_organization, status: "draft", title: "Other org draft")
      other_shot = ReleaseNotes::ScreenshotStorageService.new.attach!(
        note: other_note,
        file: uploaded_png,
        caption: "Other org demo shot",
        uploaded_by: other_org_admin
      )

      act_as(org_admin)

      get "/api/v1/admin/release_notes", headers: { "X-Organization-Id" => other_organization.id.to_s }
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/release_notes/#{other_note.id}"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/release_notes/#{other_note.id}/screenshots/#{other_shot.id}"
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "full authoring, approval, publish, unpublish, and audit lifecycle" do
    it "allows org_admin to author, publish, and unpublish firm_staff notes with audit entries" do
      act_as(org_admin)

      get "/api/v1/admin/release_notes"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("permissions", "can_approve")).to be(false)
      expect(response.parsed_body.dig("gate_options", "module_switch_keys")).to be_an(Array)
      expect(response.parsed_body.dig("gate_options", "module_switch_keys").map { |o| o["key"] }).to include("client_portal_enabled", "hr.checklists")

      post "/api/v1/admin/release_notes", params: {
        release_note: {
          title: "Run board keyboard shortcut",
          what_changed: "Press slash to jump straight to the filter box.",
          why: "Speeds up payroll day reviews.",
          where_label: "Open Client Inbox",
          where_path: "/app/client-inbox",
          audience: "firm_staff",
          category: "new",
          released_on: "2026-12-08",
          major: false
        }
      }
      expect(response).to have_http_status(:created)
      note_id = response.parsed_body.dig("release_note", "id")
      version = response.parsed_body.dig("release_note", "lock_version")
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")

      patch "/api/v1/admin/release_notes/#{note_id}", params: {
        lock_version: version,
        release_note: {
          title: "Run board filter shortcut",
          what_changed: "Press slash to jump straight to the filter box.",
          why: "Speeds up payroll day reviews.",
          where_label: "Open Client Inbox",
          where_path: "/app/client-inbox",
          audience: "firm_staff",
          category: "changed",
          released_on: "2026-12-08",
          major: false
        }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "title")).to eq("Run board filter shortcut")
      version = response.parsed_body.dig("release_note", "lock_version")

      post "/api/v1/admin/release_notes/#{note_id}/publish", params: { lock_version: version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("published")
      expect(response.parsed_body.dig("release_note", "published_at")).to be_present
      version = response.parsed_body.dig("release_note", "lock_version")

      # Cannot delete a published note directly
      delete "/api/v1/admin/release_notes/#{note_id}", params: { lock_version: version }
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/release_notes/#{note_id}/unpublish", params: { lock_version: version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "published_at")).to be_nil

      actions = AuditLog.where(record_type: "ReleaseNote", record_id: note_id).order(:id).pluck(:action)
      expect(actions).to eq(%w[
        release_notes#create
        release_notes#update
        release_notes#publish
        release_notes#unpublish
      ])
    end

    it "enforces super_admin approval before publishing client_portal notes and resets approval on edit or unpublish" do
      act_as(org_admin)
      post "/api/v1/admin/release_notes", params: {
        release_note: {
          title: "New client portal upload layout",
          what_changed: "Documents now group by pay period automatically.",
          why: "Makes it easier to check what was sent.",
          where_label: "Open Documents",
          where_path: "/documents",
          audience: "client_portal",
          category: "changed",
          released_on: "2026-12-08",
          major: false
        }
      }
      expect(response).to have_http_status(:created)
      note_id = response.parsed_body.dig("release_note", "id")
      initial_version = response.parsed_body.dig("release_note", "lock_version")
      expect(initial_version).to eq(0)

      # Org admin cannot approve
      post "/api/v1/admin/release_notes/#{note_id}/approve", params: { lock_version: initial_version }
      expect(response).to have_http_status(:forbidden)

      # Neither org_admin nor super_admin can publish an unapproved client note
      post "/api/v1/admin/release_notes/#{note_id}/publish", params: { lock_version: initial_version }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("approved")

      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note_id}/publish", params: { lock_version: initial_version }
      expect(response).to have_http_status(:unprocessable_content)

      # Approving without lock_version is rejected
      post "/api/v1/admin/release_notes/#{note_id}/approve"
      expect(response).to have_http_status(:unprocessable_content)

      # Super admin approves the client_portal note with the reviewed lock_version
      post "/api/v1/admin/release_notes/#{note_id}/approve", params: { lock_version: initial_version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("approved")
      expect(response.parsed_body.dig("release_note", "approved_by_name")).to eq(super_admin.name)
      approved_version = response.parsed_body.dig("release_note", "lock_version")
      expect(approved_version).to eq(initial_version + 1)

      # Editing an approved draft resets approval back to draft so wording can't be swapped post-approval
      act_as(org_admin)
      patch "/api/v1/admin/release_notes/#{note_id}", params: {
        lock_version: approved_version,
        release_note: {
          title: "Updated client portal upload layout"
        }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      edited_version = response.parsed_body.dig("release_note", "lock_version")

      # Re-approve as super_admin, then org_admin can publish
      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note_id}/approve", params: { lock_version: edited_version }
      expect(response).to have_http_status(:ok)
      reapproved_version = response.parsed_body.dig("release_note", "lock_version")

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note_id}/publish", params: { lock_version: reapproved_version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("published")
      published_version = response.parsed_body.dig("release_note", "lock_version")

      # Org admin cannot edit a published client note without unpublishing first
      patch "/api/v1/admin/release_notes/#{note_id}", params: {
        lock_version: published_version,
        release_note: { title: "Sneaky edit" }
      }
      expect(response).to have_http_status(:forbidden)

      # Unpublishing clears approval so it cannot be re-published without re-approval
      post "/api/v1/admin/release_notes/#{note_id}/unpublish", params: { lock_version: published_version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      unpublished_version = response.parsed_body.dig("release_note", "lock_version")

      post "/api/v1/admin/release_notes/#{note_id}/publish", params: { lock_version: unpublished_version }
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "rejects approving firm_staff notes" do
      staff_note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      act_as(super_admin)

      post "/api/v1/admin/release_notes/#{staff_note.id}/approve", params: { lock_version: staff_note.lock_version }
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 409 on approve when the note changed (text edit or screenshot) since it was loaded" do
      note = create(:release_note, organization: organization, audience: "client_portal", status: "draft", title: "Original copy")
      loaded_version = note.lock_version

      # Another admin edits the draft before super_admin clicks Approve
      act_as(org_admin)
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: loaded_version,
        release_note: { title: "Changed after review" }
      }
      expect(response).to have_http_status(:ok)
      after_edit_version = response.parsed_body.dig("release_note", "lock_version")
      expect(after_edit_version).to eq(loaded_version + 1)

      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: loaded_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(response.parsed_body["code"]).to eq("stale_release_note")
      expect(response.parsed_body.dig("release_note", "lock_version")).to eq(after_edit_version)
      expect(note.reload).to be_draft

      # Even a screenshot upload on the draft bumps lock_version so the prior version also returns 409
      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: after_edit_version,
        file: uploaded_png,
        caption: "Newly added draft screenshot"
      }
      expect(response).to have_http_status(:created)
      after_shot_version = response.parsed_body.dig("release_note", "lock_version")
      expect(after_shot_version).to be > after_edit_version

      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: after_edit_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.reload).to be_draft

      # Approving with the latest reviewed version succeeds
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: after_shot_version }
      expect(response).to have_http_status(:ok)
      expect(note.reload).to be_approved
    end

    it "re-reads state inside with_lock during approve-then-edit ordering so approval is revoked" do
      note = create(:release_note, organization: organization, audience: "client_portal", status: "draft", title: "Draft copy")
      stale_loaded_note = ReleaseNote.find(note.id)

      # Simulate controller loading the draft before super_admin approves it, then
      # super_admin approves before update acquires the row lock.
      allow_any_instance_of(Api::V1::Admin::ReleaseNotesController).to receive(:set_release_note) do |controller|
        controller.instance_variable_set(:@release_note, stale_loaded_note)
      end

      note.approve!(by: super_admin)
      expect(stale_loaded_note.status).to eq("draft")
      expect(note.reload.status).to eq("approved")

      act_as(org_admin)
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: note.lock_version,
        release_note: { title: "Edited right after approval" }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil

      note.reload
      expect(note).to be_draft
      expect(note.approved_by_id).to be_nil
      expect(note.approved_at).to be_nil
      expect(note.title).to eq("Edited right after approval")
    end

    it "returns 409 on publish for an already-published note without resetting published_at" do
      original_published_at = 2.hours.ago.change(usec: 0)
      note = create(:release_note, :published, organization: organization, audience: "firm_staff", published_at: original_published_at)

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/publish", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_published")
      expect(note.reload.published_at).to eq(original_published_at)
      expect(AuditLog.where(record_type: "ReleaseNote", record_id: note.id, action: "release_notes#publish")).to be_empty
    end

    it "rejects changing the audience of a published note" do
      staff_published = create(:release_note, :published, organization: organization, audience: "firm_staff")
      client_published = create(:release_note, :published_client_portal, organization: organization, approver: super_admin)

      act_as(super_admin)

      patch "/api/v1/admin/release_notes/#{staff_published.id}", params: {
        lock_version: staff_published.lock_version,
        release_note: { audience: "client_portal" }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Unpublish")
      expect(staff_published.reload.audience).to eq("firm_staff")

      patch "/api/v1/admin/release_notes/#{client_published.id}", params: {
        lock_version: client_published.lock_version,
        release_note: { audience: "firm_staff" }
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Unpublish")
      expect(client_published.reload.audience).to eq("client_portal")
    end

    it "exposes capability audience_label in gate_options matching the live card presenter" do
      act_as(super_admin)
      get "/api/v1/admin/release_notes"
      expect(response).to have_http_status(:ok)

      capabilities = response.parsed_body.dig("gate_options", "required_capabilities")
      platform_cap = capabilities.find { |item| item["key"] == "manage_platform" }
      expect(platform_cap["audience_label"]).to eq("Platform administrators")
    end
  end

  describe "private screenshot upload, preview, and removal" do
    it "uploads with required caption, previews via authenticated admin endpoint, and deletes cleanly" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      act_as(org_admin)

      # Missing caption is rejected
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: ""
      }
      expect(response).to have_http_status(:unprocessable_content)

      # Valid upload succeeds
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "Demo company pay period summary"
      }
      expect(response).to have_http_status(:created)
      screenshot_id = response.parsed_body["screenshot_id"]
      screenshots = response.parsed_body.dig("release_note", "screenshots")
      expect(screenshots.length).to eq(1)
      expect(screenshots.first).to include(
        "id" => screenshot_id,
        "caption" => "Demo company pay period summary",
        "url" => "/api/v1/admin/release_notes/#{note.id}/screenshots/#{screenshot_id}"
      )
      expect(screenshots.first).not_to have_key("storage_key")

      # Admin preview serves exact bytes with private no-store headers
      get "/api/v1/admin/release_notes/#{note.id}/screenshots/#{screenshot_id}"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.headers["Cache-Control"]).to include("private", "no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.body.b).to eq(png_bytes)

      # Delete removes screenshot and records audit
      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{screenshot_id}", params: {
        lock_version: note.reload.lock_version
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "screenshots")).to eq([])
      expect(AuditLog.where(record_type: "ReleaseNote", record_id: note.id, action: %w[
        release_notes#upload_screenshot
        release_notes#delete_screenshot
      ]).count).to eq(2)
    end

    it "revokes approval when an org admin uploads or deletes a screenshot on an approved client note" do
      note = create(:release_note, :approved, organization: organization, audience: "client_portal", approver: super_admin)

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "Client portal summary card"
      }
      expect(response).to have_http_status(:created)
      screenshot_id = response.parsed_body["screenshot_id"]
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      expect(note.reload).to be_draft
      expect(note.approved_by_id).to be_nil

      # Super admin re-approves with the new lock_version
      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:ok)
      expect(note.reload).to be_approved

      # Org admin deletes the screenshot, which must also revoke approval
      act_as(org_admin)
      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{screenshot_id}", params: {
        lock_version: note.lock_version
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      expect(note.reload).to be_draft
      expect(note.approved_by_id).to be_nil
    end

    it "rolls back the attached screenshot if revoking approval fails in the same transaction" do
      note = create(:release_note, :approved, organization: organization, audience: "client_portal", approver: super_admin)
      allow_any_instance_of(ReleaseNote).to receive(:revoke_approval!).and_raise(ActiveRecord::RecordInvalid.new(note))

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "Should roll back on revoke failure"
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(note.reload).to be_approved
      expect(note.release_note_screenshots.count).to eq(0)
    end

    it "returns a clean 502 without stack trace when R2StorageService::DownloadError occurs on admin screenshot proxy" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      shot = ReleaseNotes::ScreenshotStorageService.new.attach!(
        note: note,
        file: uploaded_png,
        caption: "Admin screenshot download error test",
        uploaded_by: org_admin
      )
      allow_any_instance_of(R2StorageService).to receive(:download_with_limit)
        .and_raise(R2StorageService::DownloadError, "S3 timeout details")

      act_as(org_admin)
      get "/api/v1/admin/release_notes/#{note.id}/screenshots/#{shot.id}"
      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to eq("error" => "Screenshot could not be loaded right now")
      expect(response.body).not_to include("S3 timeout", "backtrace", ".rb:")
    end
  end

  describe "deploy-time draft import API" do
    it "idempotently imports notes and keeps client notes in draft even when publish_staff is true" do
      act_as(super_admin)

      payload = {
        publish_staff: true,
        notes: [
          {
            external_key: "pr-1121",
            title: "Staff note from deploy",
            what: "Added new filter.",
            why: "Saves clicks.",
            audience: "firm_staff",
            category: "new"
          },
          {
            external_key: "pr-1122",
            title: "Client note from deploy",
            what: "Updated upload area.",
            why: "Clearer labels.",
            audience: "client_portal",
            category: "changed"
          }
        ]
      }

      post "/api/v1/admin/release_notes/import_drafts", params: payload, as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["counts"]).to eq("created" => 2, "skipped" => 0)
      created = response.parsed_body["created"]
      expect(created.find { |n| n["external_key"] == "pr-1121" }["status"]).to eq("published")
      expect(created.find { |n| n["external_key"] == "pr-1122" }["status"]).to eq("draft")

      # Second call skips both idempotently (including trimmed external_key)
      trimmed_payload = payload.deep_dup
      trimmed_payload[:notes].first[:external_key] = "  pr-1121  "
      post "/api/v1/admin/release_notes/import_drafts", params: trimmed_payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["counts"]).to eq("created" => 0, "skipped" => 2)
    end

    it "ignores per-item publish: true on client_portal notes and ignores status/approved_by_id fields in import_drafts" do
      act_as(super_admin)

      payload = {
        publish_staff: false,
        notes: [
          {
            external_key: "pr-spoof-client",
            title: "Client spoof attempt",
            what: "Tried to pre-approve and publish.",
            why: "Must stay draft.",
            audience: "client_portal",
            category: "changed",
            publish: true,
            publish_staff: true,
            status: "published",
            approved_by_id: super_admin.id,
            approved_at: Time.current.iso8601,
            published_at: Time.current.iso8601
          },
          {
            external_key: "pr-spoof-staff",
            title: "Staff status spoof attempt",
            what: "Tried to set status and approver directly.",
            why: "Must stay draft when publish_staff is false.",
            audience: "firm_staff",
            category: "new",
            status: "published",
            approved_by_id: super_admin.id,
            approved_at: Time.current.iso8601
          }
        ]
      }

      post "/api/v1/admin/release_notes/import_drafts", params: payload, as: :json
      expect(response).to have_http_status(:created)

      client_note = ReleaseNote.find_by!(organization: organization, external_key: "pr-spoof-client")
      expect(client_note.status).to eq("draft")
      expect(client_note.approved_by_id).to be_nil
      expect(client_note.approved_at).to be_nil
      expect(client_note.published_at).to be_nil

      staff_note = ReleaseNote.find_by!(organization: organization, external_key: "pr-spoof-staff")
      expect(staff_note.status).to eq("draft")
      expect(staff_note.approved_by_id).to be_nil
      expect(staff_note.approved_at).to be_nil
      expect(staff_note.published_at).to be_nil
    end

    it "rejects keyless import items atomically and returns 409 on concurrent import conflict" do
      act_as(super_admin)

      post "/api/v1/admin/release_notes/import_drafts", params: {
        notes: [
          {
            external_key: "pr-atomic-valid",
            title: "Valid first item",
            what: "Should roll back with batch.",
            why: "Atomicity check.",
            audience: "firm_staff"
          },
          {
            title: "Missing key item",
            what: "Has no external_key.",
            why: "Must fail.",
            audience: "firm_staff"
          }
        ]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("external_key")
      expect(ReleaseNote.where(organization: organization, external_key: "pr-atomic-valid")).to be_empty

      allow_any_instance_of(ReleaseNotes::DraftImporter).to receive(:import!)
        .and_raise(ReleaseNotes::DraftImporter::ConflictError, "Concurrent import conflicted")

      post "/api/v1/admin/release_notes/import_drafts", params: {
        notes: [
          {
            external_key: "pr-conflict",
            title: "Race item",
            what: "Raced.",
            why: "Returns 409.",
            audience: "firm_staff"
          }
        ]
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("import_conflict")
    end
  end

  describe "view-as support session restrictions" do
    include EmployeeLinkHelpers

    let!(:support_staff) do
      create(:user, organization: organization, company: company_a, role: "super_admin",
        view_as_allowed: true, clerk_id: "user_admin_release_notes_view_as")
    end

    around do |example|
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    it "blocks all admin release note read and write endpoints during a view-as session" do
      draft = create(:release_note, organization: organization, audience: "client_portal", status: "draft", title: "Admin draft")
      shot = ReleaseNotes::ScreenshotStorageService.new.attach!(
        note: draft,
        file: uploaded_png,
        caption: "Admin shot",
        uploaded_by: support_staff
      )

      staff_headers = bearer(support_staff.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
      post "/api/v1/auth/view_as",
        params: { target_type: "client", target_id: client_user.id, reason: "Verify admin release notes blocked in view-as" },
        as: :json,
        headers: staff_headers.merge("X-Company-Id" => company_a.id.to_s)
      expect(response).to have_http_status(:created)
      token = response.parsed_body.fetch("token")
      view_as_headers = staff_headers.merge(ViewAsGrant::HEADER => token, "X-Company-Id" => company_a.id.to_s)

      get "/api/v1/admin/release_notes", headers: view_as_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("view_as_unavailable")

      get "/api/v1/admin/release_notes/#{draft.id}", headers: view_as_headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/release_notes/#{draft.id}/screenshots/#{shot.id}", headers: view_as_headers
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/release_notes", params: {
        release_note: { title: "Blocked", what_changed: "No", why: "No", audience: "firm_staff", released_on: "2026-12-08" }
      }, as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_read_only")

      patch "/api/v1/admin/release_notes/#{draft.id}", params: { release_note: { title: "Blocked" } }, as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/release_notes/#{draft.id}/approve", params: { lock_version: draft.lock_version }, as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/release_notes/#{draft.id}/publish", as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/release_notes/#{draft.id}/unpublish", as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      delete "/api/v1/admin/release_notes/#{draft.id}", headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/release_notes/import_drafts", params: {
        notes: [ { external_key: "pr-view-as", title: "No", what: "No", why: "No" } ]
      }, as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      delete "/api/v1/admin/release_notes/#{draft.id}/screenshots/#{shot.id}", headers: view_as_headers
      expect(response).to have_http_status(:forbidden)

      expect(draft.reload.title).to eq("Admin draft")
      expect(draft).to be_draft
    end
  end

  describe "round 2 hardening: optimistic locking, org scoping, archiving, and upload order" do
    it "returns 409 on stale lock_version for update, destroy, publish, unpublish, and screenshot changes" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft", title: "Original title")
      stale_version = note.lock_version
      note.update!(title: "Newer title")
      expect(note.reload.lock_version).to eq(stale_version + 1)

      act_as(org_admin)

      # Stale update
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: stale_version,
        release_note: { title: "Stale overwrite" }
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(response.parsed_body["code"]).to eq("stale_release_note")
      expect(response.parsed_body.dig("release_note", "title")).to eq("Newer title")
      expect(note.reload.title).to eq("Newer title")

      # Stale publish
      post "/api/v1/admin/release_notes/#{note.id}/publish", params: { lock_version: stale_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.reload).to be_draft

      # Stale destroy
      delete "/api/v1/admin/release_notes/#{note.id}", params: { lock_version: stale_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.reload).not_to be_archived

      # Stale screenshot upload (also verifies uploaded staged R2 object is cleaned up!)
      uploaded_keys = []
      allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private).and_wrap_original do |orig, key, *args, **kwargs|
        uploaded_keys << key
        orig.call(key, *args, **kwargs)
      end

      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: stale_version,
        file: uploaded_png,
        caption: "Stale upload"
      }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.release_note_screenshots.count).to eq(0)
      expect(uploaded_keys.size).to eq(1)
      expect(R2StorageService.new.exists?(uploaded_keys.first)).to be(false)

      # Attach a screenshot with current lock_version, then test stale screenshot deletion
      current_version = note.reload.lock_version
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: current_version,
        file: uploaded_png,
        caption: "Valid shot"
      }
      expect(response).to have_http_status(:created)
      shot_id = response.parsed_body["screenshot_id"]

      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{shot_id}", params: { lock_version: stale_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.release_note_screenshots.count).to eq(1)

      # Publish with current lock_version, then test stale unpublish
      post "/api/v1/admin/release_notes/#{note.id}/publish", params: { lock_version: note.reload.lock_version }
      expect(response).to have_http_status(:ok)
      pub_version = response.parsed_body.dig("release_note", "lock_version")

      post "/api/v1/admin/release_notes/#{note.id}/unpublish", params: { lock_version: stale_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to eq("This note changed since you opened it, review it again")
      expect(note.reload).to be_published

      # Unpublish with current lock_version, then unpublishing again returns 409 not_published with fresh note
      post "/api/v1/admin/release_notes/#{note.id}/unpublish", params: { lock_version: pub_version }
      expect(response).to have_http_status(:ok)
      unpub_version = response.parsed_body.dig("release_note", "lock_version")

      post "/api/v1/admin/release_notes/#{note.id}/unpublish", params: { lock_version: unpub_version }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("not_published")
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")

      # Invalid lock_version format returns 422
      patch "/api/v1/admin/release_notes/#{note.id}", params: { lock_version: "abc", release_note: { title: "Bad" } }
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "requires lock_version (422 if missing) on update, destroy, publish, unpublish, and both screenshot actions" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      shot = ReleaseNotes::ScreenshotStorageService.new.attach!(
        note: note,
        file: uploaded_png,
        caption: "Existing shot",
        uploaded_by: org_admin
      )
      act_as(org_admin)

      patch "/api/v1/admin/release_notes/#{note.id}", params: { release_note: { title: "Missing lock" } }
      expect(response).to have_http_status(:unprocessable_content)

      delete "/api/v1/admin/release_notes/#{note.id}"
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/release_notes/#{note.id}/publish"
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/release_notes/#{note.id}/unpublish"
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        file: uploaded_png,
        caption: "Missing lock upload"
      }
      expect(response).to have_http_status(:unprocessable_content)

      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{shot.id}"
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 404 after taking the lock if the note was archived concurrently" do
      note = create(:release_note, organization: organization, audience: "client_portal", status: "draft")
      shot = ReleaseNotes::ScreenshotStorageService.new.attach!(
        note: note,
        file: uploaded_png,
        caption: "Shot before archive",
        uploaded_by: org_admin
      )
      stale_loaded_note = ReleaseNote.find(note.id)
      version_before_archive = stale_loaded_note.lock_version

      # Archive the note in DB while simulating a controller that loaded it prior to archiving
      note.archive!(by: org_admin)
      allow_any_instance_of(Api::V1::Admin::ReleaseNotesController).to receive(:set_release_note) do |controller|
        controller.instance_variable_set(:@release_note, stale_loaded_note)
      end

      act_as(super_admin)

      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: version_before_archive,
        release_note: { title: "After archive" }
      }
      expect(response).to have_http_status(:not_found)

      delete "/api/v1/admin/release_notes/#{note.id}", params: { lock_version: version_before_archive }
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: version_before_archive }
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/release_notes/#{note.id}/publish", params: { lock_version: version_before_archive }
      expect(response).to have_http_status(:not_found)

      post "/api/v1/admin/release_notes/#{note.id}/unpublish", params: { lock_version: version_before_archive }
      expect(response).to have_http_status(:not_found)

      uploaded_keys = []
      allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private).and_wrap_original do |orig, key, *args, **kwargs|
        uploaded_keys << key
        orig.call(key, *args, **kwargs)
      end
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: version_before_archive,
        file: uploaded_png,
        caption: "Upload after archive"
      }
      expect(response).to have_http_status(:not_found)
      expect(uploaded_keys.size).to eq(1)
      expect(R2StorageService.new.exists?(uploaded_keys.first)).to be(false)

      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{shot.id}", params: { lock_version: version_before_archive }
      expect(response).to have_http_status(:not_found)
    end

    it "keeps approval intact on a no-op save by another admin and avoids special super-admin approver stamping on published edits" do
      other_super_admin = create(:user, organization: organization, company: company_a, role: "super_admin")
      original_approved_at = 1.hour.ago.change(usec: 0)
      note = create(
        :release_note,
        :approved,
        organization: organization,
        audience: "client_portal",
        approver: super_admin,
        approved_at: original_approved_at,
        updated_by: super_admin,
        title: "Approved client copy"
      )

      # No-op save by a different admin (org_admin) must NOT reset approval
      act_as(org_admin)
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: note.lock_version,
        release_note: {
          title: "  Approved client copy  ",
          what_changed: note.what_changed,
          why: note.why,
          where_label: note.where_label,
          where_path: note.where_path,
          audience: note.audience,
          category: note.category,
          released_on: note.released_on.iso8601,
          major: note.major
        }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("approved")
      expect(note.reload).to be_approved
      expect(note.approved_by_id).to eq(super_admin.id)
      expect(note.approved_at.change(usec: 0)).to eq(original_approved_at)

      # Publish, then another super_admin edits text -> approval metadata stays consistent (no approver re-stamping)
      post "/api/v1/admin/release_notes/#{note.id}/publish", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:ok)

      act_as(other_super_admin)
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: note.reload.lock_version,
        release_note: { title: "Minor typo fix on published client note" }
      }
      expect(response).to have_http_status(:ok)
      expect(note.reload).to be_published
      expect(note.title).to eq("Minor typo fix on published client note")
      expect(note.approved_by_id).to eq(super_admin.id)
      expect(note.approved_at.change(usec: 0)).to eq(original_approved_at)
      expect(note.updated_by_id).to eq(other_super_admin.id)
    end

    it "returns 503 when libvips is unavailable instead of a NameError 500" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      allow_any_instance_of(ReleaseNotes::ScreenshotStorageService)
        .to receive(:load_vips!)
        .and_raise(ReleaseNotes::ScreenshotStorageService::ImageProcessorUnavailable, "Screenshot image processing is temporarily unavailable")

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "No libvips test"
      }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to eq("error" => "Screenshot image processing is temporarily unavailable")
    end

    it "allows a super admin from organization A to manage release notes in organization B via X-Organization-Id" do
      org_a_note = create(:release_note, organization: organization, status: "draft", title: "Org A draft")
      org_b_note = create(:release_note, organization: other_organization, audience: "client_portal", status: "draft", title: "Org B client draft")
      headers = { "X-Organization-Id" => other_organization.id.to_s }

      act_as(super_admin)

      # Lists only Org B's notes
      get "/api/v1/admin/release_notes", headers: headers
      expect(response).to have_http_status(:ok)
      ids = response.parsed_body["release_notes"].map { |n| n["id"] }
      expect(ids).to contain_exactly(org_b_note.id)
      expect(ids).not_to include(org_a_note.id)

      # Org A note is hidden when targeting Org B
      get "/api/v1/admin/release_notes/#{org_a_note.id}", headers: headers
      expect(response).to have_http_status(:not_found)

      # Create in Org B
      post "/api/v1/admin/release_notes", params: {
        release_note: {
          title: "Created in Org B",
          what_changed: "Scoped to Org B.",
          why: "Cross-org super admin support.",
          audience: "firm_staff",
          category: "new",
          released_on: "2026-12-08"
        }
      }, headers: headers
      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.dig("release_note", "id")
      expect(ReleaseNote.find(created_id).organization_id).to eq(other_organization.id)

      # Upload, preview, and delete screenshot in Org B
      post "/api/v1/admin/release_notes/#{org_b_note.id}/screenshots", params: {
        file: uploaded_png,
        caption: "Org B demo shot",
        lock_version: org_b_note.lock_version
      }, headers: headers
      expect(response).to have_http_status(:created)
      shot_id = response.parsed_body["screenshot_id"]
      expect(ReleaseNoteScreenshot.find(shot_id).organization_id).to eq(other_organization.id)

      get "/api/v1/admin/release_notes/#{org_b_note.id}/screenshots/#{shot_id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(png_bytes)

      # Approve and publish Org B client note as Org A super admin
      post "/api/v1/admin/release_notes/#{org_b_note.id}/approve", params: { lock_version: org_b_note.reload.lock_version }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(org_b_note.reload).to be_approved

      post "/api/v1/admin/release_notes/#{org_b_note.id}/publish", params: { lock_version: org_b_note.lock_version }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(org_b_note.reload).to be_published

      # Delete Org B staff draft
      delete "/api/v1/admin/release_notes/#{created_id}", params: { lock_version: ReleaseNote.find(created_id).lock_version }, headers: headers
      expect(response).to have_http_status(:no_content)
      expect(ReleaseNote.find(created_id)).to be_archived
    end

    it "resets client_portal approval when a super admin edits text or adds/removes a screenshot" do
      note = create(:release_note, :approved, organization: organization, audience: "client_portal", approver: super_admin)
      act_as(super_admin)

      # Super admin text edit resets approval
      patch "/api/v1/admin/release_notes/#{note.id}", params: {
        lock_version: note.lock_version,
        release_note: { title: "Super admin refined title" }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil

      # Re-approve, then super admin uploads a screenshot -> approval must reset
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: note.reload.lock_version }
      expect(response).to have_http_status(:ok)
      expect(note.reload).to be_approved

      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "Super admin screenshot"
      }
      expect(response).to have_http_status(:created)
      shot_id = response.parsed_body["screenshot_id"]
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      expect(note.reload).to be_draft

      # Re-approve, then super admin deletes the screenshot -> approval must reset
      post "/api/v1/admin/release_notes/#{note.id}/approve", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:ok)
      expect(note.reload).to be_approved

      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{shot_id}", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil
      expect(note.reload).to be_draft
    end

    it "archives drafts on destroy while preserving read receipts and skipping R2 init for text-only drafts" do
      note = create(:release_note, :published, organization: organization, audience: "firm_staff", title: "Previously published")
      ReleaseNoteRead.mark_read!(organization_id: organization.id, user: regular_admin, release_note_ids: [ note.id ])

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/unpublish", params: { lock_version: note.lock_version }
      expect(response).to have_http_status(:ok)

      # Text-only draft deletion must NOT construct R2StorageService
      expect(R2StorageService).not_to receive(:new)
      delete "/api/v1/admin/release_notes/#{note.id}", params: { lock_version: note.reload.lock_version }
      expect(response).to have_http_status(:no_content)

      # Soft-deleted (archived), read receipts preserved, excluded from admin index & show
      expect(note.reload).to be_archived
      expect(ReleaseNoteRead.where(release_note_id: note.id).count).to eq(1)

      get "/api/v1/admin/release_notes"
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).not_to include(note.id)

      get "/api/v1/admin/release_notes/#{note.id}"
      expect(response).to have_http_status(:not_found)
    end

    it "uploads staged screenshots to R2 before taking the note row lock" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      call_order = []

      allow_any_instance_of(ReleaseNotes::ScreenshotStorageService).to receive(:upload_staged!).and_wrap_original do |orig, **kwargs|
        call_order << :upload_staged
        orig.call(**kwargs)
      end
      allow_any_instance_of(ReleaseNote).to receive(:with_lock).and_wrap_original do |orig, *args, &block|
        call_order << :with_lock
        orig.call(*args, &block)
      end

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        lock_version: note.lock_version,
        file: uploaded_png,
        caption: "Order verification shot"
      }
      expect(response).to have_http_status(:created)
      expect(call_order.first(2)).to eq(%i[upload_staged with_lock])
    end
  end
end

RSpec.describe "Api::V1::Admin::ReleaseNotes committed transactions", type: :request do
  self.use_transactional_tests = false

  let!(:tx_org) { create(:organization) }
  let!(:tx_company) { create(:company, organization: tx_org) }
  let!(:tx_super_admin) { create(:user, organization: tx_org, company: tx_company, role: "super_admin") }
  let!(:tx_org_admin) { create(:user, organization: tx_org, company: tx_company, role: "org_admin") }

  let(:png_bytes) do
    Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=").b
  end

  def act_as(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
  end

  def uploaded_png(filename: "demo-screen.png")
    file = Tempfile.new([ "demo-screen", ".png" ])
    file.binmode
    file.write(png_bytes)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, "image/png", original_filename: filename)
  end

  after do
    TenantScope.as_system(reason: "Clean up non-transactional release notes request spec data") do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("ALTER TABLE audit_logs DISABLE TRIGGER audit_logs_append_only")
        AuditLog.where(organization_id: tx_org.id).delete_all
      ensure
        ActiveRecord::Base.connection.execute("ALTER TABLE audit_logs ENABLE TRIGGER audit_logs_append_only")
      end
      ReleaseNoteScreenshotCleanup.where(organization_id: tx_org.id).delete_all
      ReleaseNoteScreenshot.where(organization_id: tx_org.id).delete_all
      ReleaseNoteRead.where(organization_id: tx_org.id).delete_all
      ReleaseNote.where(organization_id: tx_org.id).delete_all
      CompanyAssignment.where(company_id: tx_company.id).delete_all
      User.where(organization_id: tx_org.id).delete_all
      Company.where(id: tx_company.id).delete_all
      Organization.where(id: tx_org.id).delete_all
    end
  end

  it "rolls back draft creation when the creation audit insert fails" do
    act_as(tx_org_admin)
    allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit insert failed")

    expect do
      post "/api/v1/admin/release_notes", params: {
        release_note: {
          title: "Atomic create test",
          what_changed: "Must roll back with audit failure.",
          why: "No orphaned draft.",
          audience: "firm_staff",
          category: "new",
          released_on: "2026-12-08"
        }
      }
    end.to raise_error(ActiveRecord::StatementInvalid, /audit insert failed/)

    expect(ReleaseNote.where(organization_id: tx_org.id, title: "Atomic create test")).to be_empty
  end

  it "cleans up staged R2 objects on failed attach and deletes R2 objects after commit on destroy and screenshot removal with retryable fallback" do
    storage = R2StorageService.new
    act_as(tx_org_admin)

    # 1) Failed attach cleans up staged R2 object; if immediate delete fails, persists retryable cleanup
    approved_note = create(:release_note, :approved, organization: tx_org, audience: "client_portal", approver: tx_super_admin)
    staged_keys = []
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private).and_wrap_original do |orig, key, *args, **kwargs|
      staged_keys << key
      orig.call(key, *args, **kwargs)
    end
    allow_any_instance_of(ReleaseNote).to receive(:revoke_approval!).and_raise(ActiveRecord::RecordInvalid.new(approved_note))

    post "/api/v1/admin/release_notes/#{approved_note.id}/screenshots", params: {
      lock_version: approved_note.lock_version,
      file: uploaded_png,
      caption: "Failed attach cleanup"
    }
    expect(response).to have_http_status(:unprocessable_content)
    expect(staged_keys.size).to eq(1)
    expect(storage.exists?(staged_keys.last)).to be(false)

    # When immediate R2 delete also fails on a failed attach, cleanup row is persisted and job deletes it
    allow_any_instance_of(R2StorageService).to receive(:delete).and_raise(R2StorageService::UploadError, "R2 delete timeout")
    post "/api/v1/admin/release_notes/#{approved_note.id}/screenshots", params: {
      lock_version: approved_note.lock_version,
      file: uploaded_png,
      caption: "Failed attach deferred cleanup"
    }
    expect(response).to have_http_status(:unprocessable_content)
    deferred_key = staged_keys.last
    expect(storage.exists?(deferred_key)).to be(true)
    expect(ReleaseNoteScreenshotCleanup.pending.where(storage_key: deferred_key)).to exist

    allow_any_instance_of(R2StorageService).to receive(:delete).and_call_original
    allow_any_instance_of(ReleaseNote).to receive(:revoke_approval!).and_call_original
    ReleaseNoteScreenshotCleanupJob.perform_now
    expect(storage.exists?(deferred_key)).to be(false)

    # 2) After-commit delete on screenshot removal (and real rollback preserves R2 object!)
    draft = create(:release_note, organization: tx_org, audience: "firm_staff", status: "draft")
    post "/api/v1/admin/release_notes/#{draft.id}/screenshots", params: {
      lock_version: draft.lock_version,
      file: uploaded_png,
      caption: "Shot to delete"
    }
    expect(response).to have_http_status(:created)
    shot_id = response.parsed_body["screenshot_id"]
    shot_key = ReleaseNoteScreenshot.find(shot_id).storage_key
    expect(storage.exists?(shot_key)).to be(true)

    # Rollback during destroy_screenshot preserves both DB row and R2 object
    allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit error")
    expect do
      delete "/api/v1/admin/release_notes/#{draft.id}/screenshots/#{shot_id}", params: { lock_version: draft.reload.lock_version }
    end.to raise_error(ActiveRecord::StatementInvalid, /audit error/)
    expect(storage.exists?(shot_key)).to be(true)
    expect(ReleaseNoteScreenshot.exists?(shot_id)).to be(true)
    expect(ReleaseNoteScreenshotCleanup.where(storage_key: shot_key)).to be_empty

    # Committed destroy_screenshot with transient R2 error still returns 200 and retries cleanly
    allow(AuditLog).to receive(:record!).and_call_original
    allow_any_instance_of(R2StorageService).to receive(:delete).with(shot_key).and_raise(R2StorageService::UploadError, "transient R2 error")
    delete "/api/v1/admin/release_notes/#{draft.id}/screenshots/#{shot_id}", params: { lock_version: draft.reload.lock_version }
    expect(response).to have_http_status(:ok)
    expect(ReleaseNoteScreenshot.exists?(shot_id)).to be(false)
    expect(storage.exists?(shot_key)).to be(true)
    expect(ReleaseNoteScreenshotCleanup.pending.where(storage_key: shot_key)).to exist

    allow_any_instance_of(R2StorageService).to receive(:delete).and_call_original
    ReleaseNoteScreenshotCleanupJob.perform_now
    expect(storage.exists?(shot_key)).to be(false)

    # 3) After-commit delete on draft destroy (real rollback preserves R2 object; commit deletes it)
    post "/api/v1/admin/release_notes/#{draft.id}/screenshots", params: {
      lock_version: draft.reload.lock_version,
      file: uploaded_png,
      caption: "Shot removed on draft archive"
    }
    expect(response).to have_http_status(:created)
    draft_shot_key = ReleaseNoteScreenshot.find(response.parsed_body["screenshot_id"]).storage_key
    expect(storage.exists?(draft_shot_key)).to be(true)

    allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit error")
    expect do
      delete "/api/v1/admin/release_notes/#{draft.id}", params: { lock_version: draft.reload.lock_version }
    end.to raise_error(ActiveRecord::StatementInvalid, /audit error/)
    expect(storage.exists?(draft_shot_key)).to be(true)
    expect(draft.reload).not_to be_archived
    expect(ReleaseNoteScreenshotCleanup.where(storage_key: draft_shot_key)).to be_empty

    allow(AuditLog).to receive(:record!).and_call_original
    delete "/api/v1/admin/release_notes/#{draft.id}", params: { lock_version: draft.reload.lock_version }
    expect(response).to have_http_status(:no_content)
    expect(draft.reload).to be_archived
    expect(storage.exists?(draft_shot_key)).to be(false)
  end
end
