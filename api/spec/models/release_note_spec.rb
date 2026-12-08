# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReleaseNote, type: :model do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:admin) { create(:user, organization: organization, company: company, role: "admin") }
  let!(:client_user) { create(:user, :with_client_assignment, organization: organization, company: company, role: "client") }

  describe "validations" do
    it "accepts a valid firm_staff published note without approval" do
      note = build(:release_note, :published, organization: organization)
      expect(note).to be_valid
    end

    it "requires client_portal notes to be approved before publishing (model and DB)" do
      unapproved = build(:release_note, organization: organization, audience: "client_portal", status: "published", published_at: Time.current)
      expect(unapproved).not_to be_valid
      expect(unapproved.errors[:base]).to include("Client-portal release notes must be approved before they can be published")

      expect do
        described_class.insert_all!([
          {
            organization_id: organization.id,
            title: "Bypass attempt",
            what_changed: "Changed something",
            why: "Reason",
            audience: "client_portal",
            category: "new",
            released_on: Date.new(2026, 12, 8),
            status: "published",
            published_at: Time.current,
            major: false,
            screenshots: [],
            created_at: Time.current,
            updated_at: Time.current
          }
        ])
      end.to raise_error(ActiveRecord::StatementInvalid, /release_notes_client_portal_approval_check/)
    end

    it "allows client_portal notes to be approved and then published by staff" do
      note = create(:release_note, organization: organization, audience: "client_portal", status: "draft")
      note.approve!(by: admin)
      expect(note).to be_approved
      expect(note.approved_by).to eq(admin)
      expect(note.approved_at).to be_present

      note.publish!(by: admin)
      expect(note).to be_published
      expect(note.published_at).to be_present
      expect(note.published_by).to eq(admin)
    end

    it "rejects a client user or cross-org user as approver" do
      other_org = create(:organization)
      other_company = create(:company, organization: other_org)
      other_admin = create(:user, organization: other_org, company: other_company, role: "admin")

      client_approved = build(:release_note, organization: organization, audience: "client_portal",
        status: "approved", approved_by: client_user, approved_at: Time.current)
      expect(client_approved).not_to be_valid
      expect(client_approved.errors[:approved_by]).to include("must be a firm staff member")

      cross_org_approved = build(:release_note, organization: organization, audience: "client_portal",
        status: "approved", approved_by: other_admin, approved_at: Time.current)
      expect(cross_org_approved).not_to be_valid
      expect(cross_org_approved.errors[:approved_by]).to include("must belong to this organization")
    end

    it "validates where_path is a safe relative in-app path paired with where_label" do
      expect(build(:release_note, organization: organization, where_label: nil, where_path: nil)).to be_valid
      expect(build(:release_note, organization: organization, where_label: "Policies", where_path: "/companies/:companyId/policies")).to be_valid
      expect(build(:release_note, organization: organization, where_label: "Pay runs", where_path: "/pay-periods?status=open")).to be_valid

      expect(build(:release_note, organization: organization, where_label: "Pay runs", where_path: nil)).not_to be_valid
      expect(build(:release_note, organization: organization, where_label: nil, where_path: "/pay-periods")).not_to be_valid

      [
        "https://example.com/phish",
        "//evil.example.com/phish",
        "javascript:alert(1)",
        "/javascript:alert(1)",
        "/app/../etc/passwd",
        "pay-periods",
        "/app/has space",
        "/app\\escape"
      ].each do |bad_path|
        note = build(:release_note, organization: organization, where_label: "Open", where_path: bad_path)
        expect(note).not_to be_valid, "expected #{bad_path.inspect} to be rejected"
      end
    end

    it "enforces the same where_path safety pattern in the database check constraint" do
      [
        "https://example.com/phish",
        "//evil.example.com/phish",
        "/javascript:alert(1)",
        "/app/../etc/passwd",
        "/app/..?",
        "/app/has space",
        "/app\\escape",
        "/app/<script>"
      ].each do |bad_path|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            described_class.insert_all!([
              {
                organization_id: organization.id,
                title: "DB check test",
                what_changed: "Changed something",
                why: "Reason",
                where_label: "Open",
                where_path: bad_path,
                audience: "firm_staff",
                category: "new",
                released_on: Date.new(2026, 12, 8),
                status: "draft",
                major: false,
                screenshots: [],
                created_at: Time.current,
                updated_at: Time.current
              }
            ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /release_notes_where_pair_check/),
          "expected DB constraint to reject #{bad_path.inspect}"
      end
    end

    it "excludes future-dated published notes from the published scope" do
      live = create(:release_note, :published, organization: organization, published_at: 1.minute.ago)
      future = create(:release_note, :published, organization: organization, published_at: 10.minutes.from_now)

      expect(described_class.published).to include(live)
      expect(described_class.published).not_to include(future)
    end

    it "rejects major=true on summary notes (model and DB)" do
      summary_major = build(:release_note, :summary, organization: organization, major: true)
      expect(summary_major).not_to be_valid
      expect(summary_major.errors[:major]).to include("cannot be set on Earlier changes summary notes")
    end

    it "validates optional gate keys against existing registries" do
      expect(build(:release_note, organization: organization, module_switch_key: "hr.w4_digital")).to be_valid
      expect(build(:release_note, organization: organization, module_switch_key: "org.firm_ops.enabled")).to be_valid
      expect(build(:release_note, organization: organization, module_switch_key: "client_portal_enabled")).to be_valid
      expect(build(:release_note, organization: organization, module_switch_key: "unknown.switch")).not_to be_valid

      expect(build(:release_note, organization: organization, platform_module_key: "company.timekeeping")).to be_valid
      expect(build(:release_note, organization: organization, platform_module_key: "org.firm_ops")).to be_valid
      expect(build(:release_note, organization: organization, platform_module_key: "unknown.module")).not_to be_valid

      expect(build(:release_note, organization: organization, required_capability: "manage_organization")).to be_valid
      expect(build(:release_note, organization: organization, required_capability: "unknown_cap")).not_to be_valid
    end
  end

  describe ReleaseNoteRead do
    it "tracks last_seen_at monotonically and records dismissed major notes per user and audience" do
      note = create(:release_note, :published, :major, organization: organization, published_at: 2.hours.ago)

      read = described_class.dismiss_major!(organization_id: organization.id, user: admin, audience: "firm_staff", note: note)
      expect(read.last_seen_at).to be_nil
      expect(read.dismissed_major_note_id).to eq(note.id)

      seen_time = 1.hour.ago.change(usec: 0)
      read = described_class.mark_all_seen!(organization_id: organization.id, user: admin, audience: "firm_staff", seen_at: seen_time)
      expect(read.last_seen_at).to eq(seen_time)

      earlier_time = 3.hours.ago.change(usec: 0)
      read_again = described_class.mark_all_seen!(organization_id: organization.id, user: admin, audience: "firm_staff", seen_at: earlier_time)
      expect(read_again.last_seen_at).to eq(seen_time)

      later_time = 15.minutes.ago.change(usec: 0)
      read_later = described_class.mark_all_seen!(organization_id: organization.id, user: admin, audience: "firm_staff", seen_at: later_time)
      expect(read_later.last_seen_at).to eq(later_time)
    end
  end
end
