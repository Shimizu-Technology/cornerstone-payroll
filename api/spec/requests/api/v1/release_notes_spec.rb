# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::ReleaseNotes", type: :request do
  let!(:organization) { create(:organization) }
  let!(:other_organization) { create(:organization) }
  let!(:company_a) { create(:company, organization: organization, name: "Harbor Foods") }
  let!(:company_b) { create(:company, organization: organization, name: "Island Builders") }
  let!(:other_org_company) { create(:company, organization: other_organization, name: "Other Firm Client") }

  let!(:admin) { create(:user, organization: organization, company: company_a, role: "admin") }
  let!(:accountant) { create(:user, organization: organization, company: company_a, role: "accountant") }
  let!(:client_a) { create(:user, :with_client_assignment, organization: organization, company: company_a, role: "client") }
  let!(:client_b) { create(:user, :with_client_assignment, organization: organization, company: company_b, role: "client") }
  let!(:portal_employee) { create(:user, organization: organization, company: company_a, role: "portal_employee") }

  def act_as(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
  end

  describe "empty state before any notes are published" do
    it "returns empty list and zero unread when only drafts or approved notes exist" do
      create(:release_note, organization: organization, status: "draft", title: "Unpublished draft")
      create(:release_note, :approved, organization: organization, approver: admin, title: "Approved not yet live")

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["release_notes"]).to eq([])
      expect(body["earlier_changes"]).to eq([])
      expect(body["unread_count"]).to eq(0)

      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("unread_count" => 0, "has_unread" => false, "major_note" => nil)
    end
  end

  describe "ordering, pagination, and earlier changes" do
    it "returns newest-first paginated regular notes and separate earlier_changes summaries" do
      older = create(:release_note, :published, organization: organization, title: "Older note",
        released_on: Date.new(2026, 12, 1), published_at: 3.days.ago)
      newer = create(:release_note, :published, organization: organization, title: "Newer note",
        released_on: Date.new(2026, 12, 5), published_at: 2.days.ago)
      newest = create(:release_note, :published, organization: organization, title: "Newest note",
        released_on: Date.new(2026, 12, 8), published_at: 1.day.ago)
      summary = create(:release_note, :published, :summary, organization: organization, title: "November 2026 summary",
        released_on: Date.new(2026, 11, 30), published_at: 10.days.ago)

      act_as(admin)
      get "/api/v1/release_notes", params: { page: 1, per_page: 2 }
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["release_notes"].map { |n| n["id"] }).to eq([ newest.id, newer.id ])
      expect(body["earlier_changes"].map { |n| n["id"] }).to eq([ summary.id ])
      expect(body["pagination"]).to include("page" => 1, "per_page" => 2, "total_count" => 3, "total_pages" => 2, "has_more" => true)
      expect(body["unread_count"]).to eq(3)

      get "/api/v1/release_notes", params: { page: 2, per_page: 2 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ older.id ])
      expect(response.parsed_body["pagination"]).to include("page" => 2, "has_more" => false)
    end
  end

  describe "visibility rules and tenant/audience isolation" do
    it "never shows firm_staff notes, other-organization notes, or another company's gated notes to a client user" do
      staff_note = create(:release_note, :published, organization: organization, audience: "firm_staff", title: "Staff only")
      other_org_admin = create(:user, organization: other_organization, company: other_org_company, role: "admin")
      other_org_client_note = create(:release_note, :published_client_portal, organization: other_organization,
        approver: other_org_admin, title: "Other firm client note")
      ungated_client_note = create(:release_note, :published_client_portal, organization: organization,
        approver: admin, title: "All clients note")
      gated_client_note = create(:release_note, :published_client_portal, organization: organization,
        approver: admin, title: "Client checklist update", module_switch_key: "hr.checklists.client_view")

      # Enable the switch ONLY for company_b
      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on!(company_b, "hr.checklists.client_view", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Walkthrough complete" })

      # Client A sees only ungated_client_note
      act_as(client_a)
      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:ok)
      visible_ids_a = response.parsed_body["release_notes"].map { |n| n["id"] }
      expect(visible_ids_a).to eq([ ungated_client_note.id ])
      expect(visible_ids_a).not_to include(staff_note.id, other_org_client_note.id, gated_client_note.id)

      # Client B sees both ungated_client_note and gated_client_note, but never staff_note
      act_as(client_b)
      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_b.id.to_s }
      expect(response).to have_http_status(:ok)
      visible_ids_b = response.parsed_body["release_notes"].map { |n| n["id"] }
      expect(visible_ids_b).to contain_exactly(ungated_client_note.id, gated_client_note.id)
      expect(visible_ids_b).not_to include(staff_note.id, other_org_client_note.id)
    end

    it "shows staff gated notes when enabled on at least one accessible company and respects capability gates" do
      switch_note = create(:release_note, :published, organization: organization, module_switch_key: "hr.checklists",
        title: "Staff checklist improvement")
      admin_only_note = create(:release_note, :published, organization: organization, required_capability: "manage_organization",
        title: "Admin settings update")

      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      create(:company_assignment, user: accountant, company: company_a)
      accountant.update!(explicit_company_assignments: true)

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to contain_exactly(switch_note.id, admin_only_note.id)
      # Plain-language who_it_affects labels never leak raw switch keys
      labels = response.parsed_body["release_notes"].map { |n| n["who_it_affects"] }
      expect(labels).to include("Firm staff using Staff checklists", "Firm administrators")

      act_as(accountant.reload)
      get "/api/v1/release_notes"
      expect(response.parsed_body["release_notes"]).to eq([])
    end

    it "forbids out-of-scope roles such as portal_employee" do
      act_as(portal_employee)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/release_notes/mark_read"
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "unread tracking, major banner, and mark_read" do
    it "surfaces unread major note once until dismissed, and clears unread count on mark_read" do
      regular = create(:release_note, :published, organization: organization, title: "Regular update",
        released_on: Date.new(2026, 12, 7), published_at: 2.hours.ago)
      major = create(:release_note, :published, :major, organization: organization, title: "Major workflow update",
        released_on: Date.new(2026, 12, 8), published_at: 1.hour.ago)

      act_as(admin)
      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(2)
      expect(response.parsed_body["has_unread"]).to be(true)
      expect(response.parsed_body.dig("major_note", "id")).to eq(major.id)

      # Dismissing the major banner hides the banner without clearing unread count
      post "/api/v1/release_notes/mark_read", params: { dismiss_major_note_id: major.id }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["major_note"]).to be_nil
      expect(response.parsed_body["unread_count"]).to eq(2)

      # Visiting What's new and calling mark_read clears unread count
      post "/api/v1/release_notes/mark_read", as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(0)
      expect(response.parsed_body["has_unread"]).to be(false)
      expect(response.parsed_body["major_note"]).to be_nil

      # A newer published note makes unread_count 1 again
      newer_major = create(:release_note, :published, :major, organization: organization, title: "Even newer major update",
        released_on: Date.new(2026, 12, 9), published_at: 5.minutes.from_now)
      get "/api/v1/release_notes/unread_count"
      expect(response.parsed_body["unread_count"]).to eq(1)
      expect(response.parsed_body.dig("major_note", "id")).to eq(newer_major.id)
      expect(regular.id).not_to eq(newer_major.id)
    end

    it "returns 404 when a client attempts to dismiss a hidden firm_staff note ID" do
      staff_major = create(:release_note, :published, :major, organization: organization, audience: "firm_staff")

      act_as(client_a)
      post "/api/v1/release_notes/mark_read", params: { dismiss_major_note_id: staff_major.id }, as: :json
      expect(response).to have_http_status(:not_found)
    end
  end
end
