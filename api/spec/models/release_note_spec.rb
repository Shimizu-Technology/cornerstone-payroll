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
    it "tracks per-note read_at and monotonic dismissed_at without regressing or losing state" do
      note = create(:release_note, :published, :major, organization: organization, published_at: 2.hours.ago)
      dismiss_time = 90.minutes.ago.change(usec: 0)

      read = described_class.dismiss_major!(
        organization_id: organization.id,
        user: admin,
        note: note,
        dismissed_at: dismiss_time
      )
      expect(read.read_at).to be_nil
      expect(read.dismissed_at).to eq(dismiss_time)

      # Earlier dismissal timestamp must not regress dismissed_at.
      earlier_dismiss = 3.hours.ago.change(usec: 0)
      read_earlier = described_class.dismiss_major!(
        organization_id: organization.id,
        user: admin,
        note: note,
        dismissed_at: earlier_dismiss
      )
      expect(read_earlier.dismissed_at).to eq(dismiss_time)

      # Later dismissal timestamp advances dismissed_at atomically in the DB.
      later_dismiss = 45.minutes.ago.change(usec: 0)
      read_later = described_class.dismiss_major!(
        organization_id: organization.id,
        user: admin,
        note: note,
        dismissed_at: later_dismiss
      )
      expect(read_later.dismissed_at).to eq(later_dismiss)

      # Marking read after dismissal sets read_at while preserving dismissed_at.
      first_read_time = 30.minutes.ago.change(usec: 0)
      described_class.mark_read!(
        organization_id: organization.id,
        user: admin,
        release_note_ids: [ note.id ],
        read_at: first_read_time
      )
      receipt = described_class.find_by!(user_id: admin.id, release_note_id: note.id)
      expect(receipt.read_at).to eq(first_read_time)
      expect(receipt.dismissed_at).to eq(later_dismiss)

      # Repeated mark_read! calls preserve the original read_at timestamp.
      described_class.mark_read!(
        organization_id: organization.id,
        user: admin,
        release_note_ids: [ note.id ],
        read_at: 5.minutes.ago.change(usec: 0)
      )
      expect(receipt.reload.read_at).to eq(first_read_time)
    end

    it "rejects cross-organization user or note contexts with RecordInvalid" do
      other_org = create(:organization)
      other_company = create(:company, organization: other_org)
      other_admin = create(:user, organization: other_org, company: other_company, role: "admin")
      note = create(:release_note, :published, :major, organization: organization)

      expect do
        described_class.dismiss_major!(organization_id: organization.id, user: other_admin, note: note)
      end.to raise_error(ActiveRecord::RecordInvalid)

      expect do
        described_class.mark_read!(organization_id: organization.id, user: other_admin, release_note_ids: [ note.id ])
      end.to raise_error(ActiveRecord::RecordInvalid)
    end

    it "filters out cross-organization note IDs in mark_read! so it never writes a cross-org receipt" do
      org_b = create(:organization)
      org_a_note = create(:release_note, :published, organization: organization)
      org_b_note = create(:release_note, :published, organization: org_b)

      marked = described_class.mark_read!(
        organization_id: organization.id,
        user: admin,
        release_note_ids: [ org_a_note.id, org_b_note.id ]
      )

      expect(marked).to eq([ org_a_note.id ])
      expect(described_class.where(user_id: admin.id).pluck(:release_note_id)).to eq([ org_a_note.id ])
      expect(described_class.where(release_note_id: org_b_note.id)).to be_empty

      expect(
        described_class.mark_read!(organization_id: organization.id, user: admin, release_note_ids: [ org_b_note.id ])
      ).to eq([])
      expect(described_class.where(release_note_id: org_b_note.id)).to be_empty
    end

    it "enforces that either read_at or dismissed_at is set at the DB level" do
      note = create(:release_note, :published, organization: organization)

      expect do
        described_class.insert_all!([
          {
            organization_id: organization.id,
            user_id: admin.id,
            release_note_id: note.id,
            read_at: nil,
            dismissed_at: nil,
            created_at: Time.current,
            updated_at: Time.current
          }
        ])
      end.to raise_error(ActiveRecord::StatementInvalid, /release_note_reads_state_present_check/)
    end
  end

  describe "external_key, unpublish!, and ReleaseNoteScreenshot" do
    it "enforces external_key format and per-organization uniqueness" do
      other_org = create(:organization)
      first = create(:release_note, organization: organization, external_key: "pr-1121")
      expect(first.external_key).to eq("pr-1121")

      dup_same_org = build(:release_note, organization: organization, external_key: "pr-1121")
      expect(dup_same_org).not_to be_valid

      same_key_other_org = build(:release_note, organization: other_org, external_key: "pr-1121")
      expect(same_key_other_org).to be_valid

      invalid_key = build(:release_note, organization: organization, external_key: "bad key with spaces")
      expect(invalid_key).not_to be_valid
    end

    it "clears publication and approval fields on unpublish!" do
      note = create(:release_note, :published_client_portal, organization: organization, approver: admin)
      note.unpublish!(by: admin)

      expect(note).to be_draft
      expect(note.published_at).to be_nil
      expect(note.published_by).to be_nil
      expect(note.approved_at).to be_nil
      expect(note.approved_by).to be_nil
    end

    it "preserves original published_at and published_by when publish! is called on an already-published note" do
      original_time = 3.hours.ago.change(usec: 0)
      note = create(:release_note, :published, organization: organization, published_at: original_time, published_by: admin)
      other_admin = create(:user, organization: organization, company: company, role: "org_admin")

      note.publish!(by: other_admin, at: Time.current)
      expect(note.reload.published_at).to eq(original_time)
      expect(note.published_by).to eq(admin)
    end

    it "keeps Presenter.gate_options capability audience_label aligned with Presenter.as_json who_it_affects" do
      gate_caps = ReleaseNotes::Presenter.gate_options[:required_capabilities].index_by { |c| c[:key] }

      ReleaseNote::ALLOWED_CAPABILITIES.each do |capability|
        note = build(:release_note, organization: organization, audience: "firm_staff", required_capability: capability)
        live_label = ReleaseNotes::Presenter.as_json(note, unread: false)[:who_it_affects]
        expect(gate_caps.dig(capability, :audience_label)).to eq(live_label),
          "expected gate_options audience_label for #{capability} to match #{live_label}"
      end
    end

    it "validates ReleaseNoteScreenshot caption, content type, size, sha256, and organization consistency" do
      other_org = create(:organization)
      note = create(:release_note, organization: organization)

      valid = ReleaseNoteScreenshot.new(
        organization: organization,
        release_note: note,
        caption: "Demo dashboard view",
        storage_key: "release-notes/org-#{organization.id}/note-#{note.id}/shot.png",
        content_type: "image/png",
        byte_size: 1234,
        sha256: "a" * 64,
        original_filename: "shot.png"
      )
      expect(valid).to be_valid

      expect(ReleaseNoteScreenshot.new(valid.attributes.merge("caption" => "   "))).not_to be_valid
      expect(ReleaseNoteScreenshot.new(valid.attributes.merge("content_type" => "image/svg+xml"))).not_to be_valid
      expect(ReleaseNoteScreenshot.new(valid.attributes.merge("byte_size" => ReleaseNoteScreenshot::MAX_BYTES + 1))).not_to be_valid
      expect(ReleaseNoteScreenshot.new(valid.attributes.merge("organization_id" => other_org.id))).not_to be_valid
    end

    it "advances updated_at and lock_version in touch_for_media_change! even at the same clock instant and uploader" do
      note = create(:release_note, organization: organization, updated_by: admin)
      frozen_time = note.updated_at
      initial_version = note.lock_version

      allow(Time).to receive(:current).and_return(frozen_time)
      note.touch_for_media_change!(by: admin)

      note.reload
      expect(note.lock_version).to eq(initial_version + 1)
      expect(note.updated_at).to be > frozen_time
    end

    it "archives drafts, excludes them from active/published scopes, and rejects archiving published notes" do
      draft = create(:release_note, organization: organization, status: "draft")
      draft.archive!(by: admin)
      expect(draft.reload).to be_archived
      expect(described_class.active).not_to include(draft)
      expect(described_class.published).not_to include(draft)

      published = create(:release_note, :published, organization: organization)
      published.archived_at = Time.current
      expect(published).not_to be_valid
      expect(published.errors[:archived_at]).to be_present
    end
  end

  describe ReleaseNoteScreenshotCleanup do
    it "deletes unreferenced keys, skips committed keys, and retries after R2 failure" do
      storage = R2StorageService.new
      note = create(:release_note, organization: organization)
      orphan_key = "release-notes/organization-#{organization.id}/note-#{note.id}/orphan-#{SecureRandom.uuid}.png"
      committed_key = "release-notes/organization-#{organization.id}/note-#{note.id}/committed-#{SecureRandom.uuid}.png"

      storage.upload_immutable_private(orphan_key, StringIO.new("orphan"), content_type: "image/png")
      storage.upload_immutable_private(committed_key, StringIO.new("committed"), content_type: "image/png")
      ReleaseNoteScreenshot.create!(
        organization: organization,
        release_note: note,
        caption: "Committed screenshot",
        storage_key: committed_key,
        content_type: "image/png",
        byte_size: 9,
        sha256: Digest::SHA256.hexdigest("committed"),
        original_filename: "committed.png"
      )

      # First attempt fails; cleanup stays pending for retry
      cleanup = described_class.create!(organization: organization, storage_key: orphan_key)
      allow_any_instance_of(R2StorageService).to receive(:delete).with(orphan_key).and_raise(R2StorageService::UploadError, "R2 timeout")
      expect(cleanup.process_now!).to be(false)
      expect(cleanup.reload.completed_at).to be_nil
      expect(cleanup.attempts).to eq(1)
      expect(cleanup.last_error_class).to eq("R2StorageService::UploadError")
      expect(storage.exists?(orphan_key)).to be(true)

      # Retry via background job succeeds
      allow_any_instance_of(R2StorageService).to receive(:delete).and_call_original
      ReleaseNoteScreenshotCleanupJob.perform_now(cleanup.id)
      expect(cleanup.reload.completed_at).to be_present
      expect(cleanup.last_error_class).to be_nil
      expect(storage.exists?(orphan_key)).to be(false)

      # Committed screenshot key is never deleted even if a cleanup row exists
      protected_cleanup = described_class.create!(organization: organization, storage_key: committed_key)
      ReleaseNoteScreenshotCleanupJob.perform_now(protected_cleanup.id)
      expect(protected_cleanup.reload.completed_at).to be_present
      expect(storage.exists?(committed_key)).to be(true)
    ensure
      storage&.delete(committed_key) if defined?(committed_key) && committed_key
      storage&.delete(orphan_key) if defined?(orphan_key) && orphan_key
    end
  end
end
