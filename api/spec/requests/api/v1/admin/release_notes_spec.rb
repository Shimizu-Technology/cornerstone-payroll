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
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")

      patch "/api/v1/admin/release_notes/#{note_id}", params: {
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

      post "/api/v1/admin/release_notes/#{note_id}/publish"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("published")
      expect(response.parsed_body.dig("release_note", "published_at")).to be_present

      # Cannot delete a published note directly
      delete "/api/v1/admin/release_notes/#{note_id}"
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/release_notes/#{note_id}/unpublish"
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

      # Org admin cannot approve
      post "/api/v1/admin/release_notes/#{note_id}/approve"
      expect(response).to have_http_status(:forbidden)

      # Neither org_admin nor super_admin can publish an unapproved client note
      post "/api/v1/admin/release_notes/#{note_id}/publish"
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("approved")

      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note_id}/publish"
      expect(response).to have_http_status(:unprocessable_content)

      # Super admin approves the client_portal note
      post "/api/v1/admin/release_notes/#{note_id}/approve"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("approved")
      expect(response.parsed_body.dig("release_note", "approved_by_name")).to eq(super_admin.name)

      # Editing an approved draft resets approval back to draft so wording can't be swapped post-approval
      act_as(org_admin)
      patch "/api/v1/admin/release_notes/#{note_id}", params: {
        release_note: {
          title: "Updated client portal upload layout"
        }
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil

      # Re-approve as super_admin, then org_admin can publish
      act_as(super_admin)
      post "/api/v1/admin/release_notes/#{note_id}/approve"
      expect(response).to have_http_status(:ok)

      act_as(org_admin)
      post "/api/v1/admin/release_notes/#{note_id}/publish"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("published")

      # Org admin cannot edit a published client note without unpublishing first
      patch "/api/v1/admin/release_notes/#{note_id}", params: {
        release_note: { title: "Sneaky edit" }
      }
      expect(response).to have_http_status(:forbidden)

      # Unpublishing clears approval so it cannot be re-published without re-approval
      post "/api/v1/admin/release_notes/#{note_id}/unpublish"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "status")).to eq("draft")
      expect(response.parsed_body.dig("release_note", "approved_at")).to be_nil

      post "/api/v1/admin/release_notes/#{note_id}/publish"
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "rejects approving firm_staff notes" do
      staff_note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      act_as(super_admin)

      post "/api/v1/admin/release_notes/#{staff_note.id}/approve"
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "private screenshot upload, preview, and removal" do
    it "uploads with required caption, previews via authenticated admin endpoint, and deletes cleanly" do
      note = create(:release_note, organization: organization, audience: "firm_staff", status: "draft")
      act_as(org_admin)

      # Missing caption is rejected
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
        file: uploaded_png,
        caption: ""
      }
      expect(response).to have_http_status(:unprocessable_content)

      # Valid upload succeeds
      post "/api/v1/admin/release_notes/#{note.id}/screenshots", params: {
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
      delete "/api/v1/admin/release_notes/#{note.id}/screenshots/#{screenshot_id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("release_note", "screenshots")).to eq([])
      expect(AuditLog.where(record_type: "ReleaseNote", record_id: note.id, action: %w[
        release_notes#upload_screenshot
        release_notes#delete_screenshot
      ]).count).to eq(2)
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

      # Second call skips both idempotently
      post "/api/v1/admin/release_notes/import_drafts", params: payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["counts"]).to eq("created" => 0, "skipped" => 2)
    end
  end
end
