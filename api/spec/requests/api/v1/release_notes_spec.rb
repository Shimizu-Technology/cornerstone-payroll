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
      expect(body["snapshot_unread_note_ids"]).to eq([])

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
      expect(body["snapshot_unread_note_ids"]).to eq([ newest.id, newer.id, older.id ])

      get "/api/v1/release_notes", params: { page: 2, per_page: 2 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ older.id ])
      expect(response.parsed_body["pagination"]).to include("page" => 2, "has_more" => false)
      expect(response.parsed_body).not_to have_key("snapshot_unread_note_ids")

      # Oversized page/per_page values return an empty page cleanly without raising RangeError.
      get "/api/v1/release_notes", params: { page: "1000000000000000000000000000000", per_page: "999999999999999999999999" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"]).to eq([])
      expect(response.parsed_body["pagination"]).to include("per_page" => 50, "has_more" => false)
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
      config_note = create(:release_note, :published, organization: organization, required_capability: "manage_client_configuration",
        title: "Client setup update")

      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      create(:company_assignment, user: accountant, company: company_a)
      accountant.update!(explicit_company_assignments: true)

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to contain_exactly(switch_note.id, admin_only_note.id, config_note.id)
      # Plain-language who_it_affects labels never leak raw switch keys and include delegated accountants.
      labels = response.parsed_body["release_notes"].map { |n| n["who_it_affects"] }
      expect(labels).to include(
        "Firm staff using Staff checklists",
        "Firm administrators",
        "Staff with access to client configuration"
      )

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

      # Visiting What's new and sending the loaded note_ids clears unread count for those exact notes
      post "/api/v1/release_notes/mark_read", params: { note_ids: [ regular.id, major.id ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(0)
      expect(response.parsed_body["has_unread"]).to be(false)
      expect(response.parsed_body["major_note"]).to be_nil

      # A newer published note (in the past, after major.published_at) makes unread_count 1 again
      newer_major = create(:release_note, :published, :major, organization: organization, title: "Even newer major update",
        released_on: Date.new(2026, 12, 8), published_at: 10.minutes.ago)
      # A future-dated published note stays hidden
      create(:release_note, :published, :major, organization: organization, title: "Scheduled future update",
        released_on: Date.new(2026, 12, 9), published_at: 5.minutes.from_now)

      get "/api/v1/release_notes/unread_count"
      expect(response.parsed_body["unread_count"]).to eq(1)
      expect(response.parsed_body.dig("major_note", "id")).to eq(newer_major.id)
      expect(regular.id).not_to eq(newer_major.id)
    end

    it "marks only the explicit visible note_ids submitted so intervening publications stay unread" do
      loaded_note = create(:release_note, :published, organization: organization, title: "Loaded note",
        published_at: 2.hours.ago)
      intervening_note = create(:release_note, :published, :major, organization: organization, title: "Went live after GET",
        published_at: 1.minute.ago)
      other_org_note = create(:release_note, :published, organization: other_organization, title: "Other org note",
        published_at: 2.hours.ago)

      act_as(admin)
      post "/api/v1/release_notes/mark_read", params: { note_ids: [ loaded_note.id, other_org_note.id ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)
      expect(response.parsed_body["has_unread"]).to be(true)
      expect(response.parsed_body.dig("major_note", "id")).to eq(intervening_note.id)

      # Never creates a receipt for invisible/cross-org note IDs
      expect(ReleaseNoteRead.where(user_id: admin.id).pluck(:release_note_id)).to eq([ loaded_note.id ])
    end

    it "marks all >20 unread notes from the first-page snapshot read while leaving an intervening publication unread" do
      base_time = 2.days.ago.change(usec: 0)
      created_notes = 25.times.map do |idx|
        create(
          :release_note,
          :published,
          organization: organization,
          title: "Update ##{idx + 1}",
          released_on: Date.new(2026, 12, 1) + (idx / 5).days,
          published_at: base_time + idx.minutes
        )
      end

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["release_notes"].size).to eq(20)
      expect(body["pagination"]).to include("page" => 1, "per_page" => 20, "total_count" => 25, "has_more" => true)
      expect(body["unread_count"]).to eq(25)

      expected_newest_first = ReleaseNote.for_organization(organization).newest_first.pluck(:id)
      snapshot_ids = body["snapshot_unread_note_ids"]
      expect(snapshot_ids).to eq(expected_newest_first)
      expect(snapshot_ids.size).to eq(25)

      # A note goes live between GET and POST mark_read.
      intervening = create(
        :release_note,
        :published,
        :major,
        organization: organization,
        title: "Published right after GET",
        released_on: Date.new(2026, 12, 8),
        published_at: Time.current
      )

      post "/api/v1/release_notes/mark_read", params: { note_ids: snapshot_ids }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)
      expect(response.parsed_body["has_unread"]).to be(true)
      expect(response.parsed_body.dig("major_note", "id")).to eq(intervening.id)

      read_ids = ReleaseNoteRead.where(user_id: admin.id).pluck(:release_note_id)
      expect(read_ids).to match_array(created_notes.map(&:id))
      expect(read_ids).not_to include(intervening.id)
    end

    it "binds the mark_read snapshot to the reader and current company context, ignoring other users' or companies' IDs" do
      create(:company_assignment, user: client_a, company: company_b)
      client_a.reload

      ModuleSwitch.turn_on!(company_b, "hr.checklists", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on!(company_b, "hr.checklists.client_view", actor: admin, expected_id: nil,
        checks: { "staff_script" => "Walkthrough complete" })

      staff_note = create(:release_note, :published, organization: organization, audience: "firm_staff",
        title: "Staff-only update", published_at: 3.hours.ago)
      company_b_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        module_switch_key: "hr.checklists.client_view", title: "Company B gated update", published_at: 2.hours.ago)
      shared_client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "General client update", published_at: 1.hour.ago)

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response.parsed_body["snapshot_unread_note_ids"]).to eq([ staff_note.id ])

      act_as(client_a)
      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_b.id.to_s }
      expect(response.parsed_body["snapshot_unread_note_ids"]).to eq([ shared_client_note.id, company_b_note.id ])

      # Submitting admin's staff_note and company_b's gated note while in company_a context
      # only marks notes visible to client_a in company_a.
      post "/api/v1/release_notes/mark_read",
        params: { note_ids: [ staff_note.id, company_b_note.id, shared_client_note.id ] },
        as: :json,
        headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(0)

      expect(ReleaseNoteRead.where(user_id: client_a.id).pluck(:release_note_id)).to eq([ shared_client_note.id ])

      # Company B's gated note remains unread when client_a switches to company_b.
      get "/api/v1/release_notes/unread_count", headers: { "X-Company-Id" => company_b.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)

      # Admin's staff note remains unread for admin.
      act_as(admin)
      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)
    end

    it "caps snapshot_unread_note_ids at 200 newest-first and rejects >200 note_ids on mark_read with 422" do
      now = Time.current.change(usec: 0)
      base_time = now - 210.minutes
      rows = 205.times.map do |idx|
        {
          organization_id: organization.id,
          title: "Bulk note #{idx + 1}",
          what_changed: "Changed #{idx + 1}",
          why: "Reason #{idx + 1}",
          audience: "firm_staff",
          category: "changed",
          released_on: Date.new(2026, 12, 8),
          status: "published",
          published_at: base_time + idx.minutes,
          major: false,
          screenshots: [],
          created_at: now,
          updated_at: now
        }
      end
      ReleaseNote.insert_all!(rows)

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      expected_top_200 = ReleaseNote.for_organization(organization).newest_first.limit(200).pluck(:id)
      snapshot_ids = response.parsed_body["snapshot_unread_note_ids"]
      expect(snapshot_ids.size).to eq(200)
      expect(snapshot_ids).to eq(expected_top_200)

      # Rejects >200 note_ids with 422 and writes no receipts.
      post "/api/v1/release_notes/mark_read", params: { note_ids: snapshot_ids + [ 999_999_999 ] }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(ReleaseNoteRead.where(user_id: admin.id)).to be_empty

      # Accepts exactly 200 note_ids.
      post "/api/v1/release_notes/mark_read", params: { note_ids: snapshot_ids }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(5)
    end

    it "never exposes stored arbitrary screenshot URLs in the API response" do
      create(:release_note, :published, organization: organization,
        screenshots: [ { "key" => "shot-1", "url" => "https://evil.example/track.png", "alt" => "Bad" } ])

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].first["screenshots"]).to eq([])
    end

    it "returns 404 when a client attempts to dismiss a hidden firm_staff note ID" do
      staff_major = create(:release_note, :published, :major, organization: organization, audience: "firm_staff")

      act_as(client_a)
      post "/api/v1/release_notes/mark_read", params: { dismiss_major_note_id: staff_major.id }, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "leaves other users' read rows untouched when one user calls mark_read" do
      earlier_note = create(:release_note, :published, organization: organization, published_at: 5.hours.ago)
      note = create(:release_note, :published, organization: organization, published_at: 2.hours.ago)
      accountant_read_at = 4.hours.ago.change(usec: 0)
      ReleaseNoteRead.mark_read!(
        organization_id: organization.id,
        user: accountant,
        release_note_ids: [ earlier_note.id ],
        read_at: accountant_read_at
      )
      other_read = ReleaseNoteRead.find_by!(user_id: accountant.id, release_note_id: earlier_note.id)

      act_as(admin)
      post "/api/v1/release_notes/mark_read", params: { note_ids: [ earlier_note.id, note.id ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(0)

      expect(other_read.reload.read_at).to eq(accountant_read_at)

      act_as(accountant)
      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)
      expect(note.id).to be_present
    end
  end

  describe "negative security and fail-closed cases" do
    it "returns an empty feed when a client sends X-Company-Id for an unassigned company or another organization" do
      create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Org A client note")
      other_org_admin = create(:user, organization: other_organization, company: other_org_company, role: "admin")
      create(:release_note, :published_client_portal, organization: other_organization, approver: other_org_admin,
        title: "Org B client note")

      act_as(client_a)

      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_b.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"]).to eq([])
      expect(response.parsed_body["unread_count"]).to eq(0)

      get "/api/v1/release_notes/unread_count", headers: { "X-Company-Id" => company_b.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("unread_count" => 0, "has_unread" => false, "major_note" => nil)

      get "/api/v1/release_notes", headers: { "X-Company-Id" => other_org_company.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"]).to eq([])
      expect(response.parsed_body["unread_count"]).to eq(0)
    end

    it "keeps a client_portal note with required_capability hidden" do
      hidden_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        required_capability: "manage_organization", title: "Misconfigured client note")
      visible_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Normal client note")

      act_as(client_a)
      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ visible_note.id ])
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).not_to include(hidden_note.id)
    end

    it "never shows org A's notes to staff in org B" do
      org_a_note = create(:release_note, :published, organization: organization, title: "Org A staff note")
      org_b_admin = create(:user, organization: other_organization, company: other_org_company, role: "admin")
      org_b_note = create(:release_note, :published, organization: other_organization, title: "Org B staff note")

      act_as(org_b_admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ org_b_note.id ])
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).not_to include(org_a_note.id)
      expect(response.parsed_body["unread_count"]).to eq(1)
    end

    it "fails closed without 500 when stored notes contain unknown module, capability, or switch keys" do
      bad_module = create(:release_note, :published, organization: organization, title: "Bad module")
      bad_module.update_columns(platform_module_key: "nonexistent.module")

      bad_cap = create(:release_note, :published, organization: organization, title: "Bad capability")
      bad_cap.update_columns(required_capability: "nonexistent_capability")

      bad_switch = create(:release_note, :published, organization: organization, title: "Bad switch")
      bad_switch.update_columns(module_switch_key: "employee_portal.features.nonexistent")

      good_note = create(:release_note, :published, organization: organization, title: "Good note")

      act_as(admin)
      get "/api/v1/release_notes"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ good_note.id ])

      get "/api/v1/release_notes/unread_count"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)
    end
  end

  describe "view-as support sessions" do
    include EmployeeLinkHelpers

    let!(:support_staff) do
      create(:user, organization: organization, company: company_a, role: "super_admin",
        view_as_allowed: true, clerk_id: "user_release_notes_support")
    end

    around do |example|
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    it "allows read-only index and unread_count in client view-as while blocking mark_read" do
      client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Visible client update")
      create(:release_note, :published, organization: organization, audience: "firm_staff", title: "Hidden staff update")

      staff_headers = bearer(support_staff.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
      post "/api/v1/auth/view_as",
        params: { target_type: "client", target_id: client_a.id, reason: "Verify What's new page for client" },
        as: :json,
        headers: staff_headers.merge("X-Company-Id" => company_a.id.to_s)
      expect(response).to have_http_status(:created)
      token = response.parsed_body.fetch("token")
      view_as_headers = staff_headers.merge(ViewAsGrant::HEADER => token, "X-Company-Id" => company_a.id.to_s)

      get "/api/v1/release_notes", headers: view_as_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["release_notes"].map { |n| n["id"] }).to eq([ client_note.id ])

      get "/api/v1/release_notes/unread_count", headers: view_as_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["unread_count"]).to eq(1)

      post "/api/v1/release_notes/mark_read", as: :json, headers: view_as_headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("view_as_read_only")
      expect(ReleaseNoteRead.where(user_id: client_a.id)).to be_empty
    end
  end

  describe "private screenshots endpoint" do
    let(:png_bytes) do
      Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=").b
    end

    def attach_screenshot(note, caption:)
      file = Tempfile.new([ "demo", ".png" ])
      file.binmode
      file.write(png_bytes)
      file.rewind
      upload = Rack::Test::UploadedFile.new(file.path, "image/png", original_filename: "demo.png")
      ReleaseNotes::ScreenshotStorageService.new.attach!(note: note, file: upload, caption: caption, uploaded_by: admin)
    end

    it "serves screenshots only for visible notes and refuses drafts, gated-off notes, wrong audience, and other organizations" do
      visible_client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Visible client note")
      visible_shot = attach_screenshot(visible_client_note, caption: "Demo portal dashboard")

      draft_client_note = create(:release_note, :client_portal, organization: organization, status: "draft",
        title: "Unpublished client draft")
      draft_shot = attach_screenshot(draft_client_note, caption: "Hidden draft screenshot")

      gated_client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Gated client note", module_switch_key: "hr.checklists.client_view")
      gated_shot = attach_screenshot(gated_client_note, caption: "Hidden gated screenshot")

      staff_note = create(:release_note, :published, organization: organization, audience: "firm_staff",
        title: "Staff only note")
      staff_shot = attach_screenshot(staff_note, caption: "Staff only screenshot")

      other_org_admin = create(:user, organization: other_organization, company: other_org_company, role: "admin")
      other_org_note = create(:release_note, :published_client_portal, organization: other_organization,
        approver: other_org_admin, title: "Other org client note")
      other_org_shot = attach_screenshot(other_org_note, caption: "Other org screenshot")

      # Client A feed includes screenshot metadata with authenticated proxy URL (no public bucket URL)
      act_as(client_a)
      get "/api/v1/release_notes", headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:ok)
      item = response.parsed_body["release_notes"].find { |n| n["id"] == visible_client_note.id }
      expect(item["screenshots"]).to match([
        include(
          "id" => visible_shot.id,
          "caption" => "Demo portal dashboard",
          "url" => "/api/v1/release_notes/#{visible_client_note.id}/screenshots/#{visible_shot.id}"
        )
      ])
      expect(item["screenshots"].first).not_to have_key("storage_key")

      # Visible note screenshot succeeds with private no-store headers
      get "/api/v1/release_notes/#{visible_client_note.id}/screenshots/#{visible_shot.id}",
        headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.headers["Cache-Control"]).to include("private", "no-store")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.body.b).to eq(png_bytes)

      # Refuses draft, gated-off, staff-only, and other-org notes
      [
        [ draft_client_note.id, draft_shot.id ],
        [ gated_client_note.id, gated_shot.id ],
        [ staff_note.id, staff_shot.id ],
        [ other_org_note.id, other_org_shot.id ]
      ].each do |note_id, shot_id|
        get "/api/v1/release_notes/#{note_id}/screenshots/#{shot_id}",
          headers: { "X-Company-Id" => company_a.id.to_s }
        expect(response).to have_http_status(:not_found), "expected #{note_id}/#{shot_id} to be refused"
      end

      # Staff can load their own visible staff note screenshot, but not another org's note
      act_as(admin)
      get "/api/v1/release_notes/#{staff_note.id}/screenshots/#{staff_shot.id}"
      expect(response).to have_http_status(:ok)
      expect(response.body.b).to eq(png_bytes)

      get "/api/v1/release_notes/#{other_org_note.id}/screenshots/#{other_org_shot.id}"
      expect(response).to have_http_status(:not_found)
    end

    it "returns a clean 502 without stack trace when R2StorageService::DownloadError occurs on reader screenshot proxy" do
      visible_client_note = create(:release_note, :published_client_portal, organization: organization, approver: admin,
        title: "Visible client note with download error")
      visible_shot = attach_screenshot(visible_client_note, caption: "Demo portal dashboard")
      allow_any_instance_of(R2StorageService).to receive(:download_with_limit)
        .and_raise(R2StorageService::DownloadError, "Upstream R2 error details")

      act_as(client_a)
      get "/api/v1/release_notes/#{visible_client_note.id}/screenshots/#{visible_shot.id}",
        headers: { "X-Company-Id" => company_a.id.to_s }
      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to eq("error" => "Screenshot could not be loaded right now")
      expect(response.body).not_to include("Upstream R2", "backtrace", ".rb:")
    end
  end
end
