# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Release notes RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a1) { create(:company, organization: org_a) }
  let!(:company_a2) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let!(:admin_a) { create(:user, organization: org_a, company: company_a1, role: "admin") }
  let!(:admin_b) { create(:user, organization: org_b, company: company_b, role: "admin") }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  it "dual-registers release_notes, release_note_reads, release_note_screenshots, and release_note_screenshot_cleanups in RLS_PROTECTED_TABLES and RLS_ORG_PROTECTED_TABLES" do
    tables = %w[release_notes release_note_reads release_note_screenshots release_note_screenshot_cleanups]
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
      expect(RlsTables::RLS_EXEMPT_TABLES).not_to include(table)
    end

    TenantScope.as_system(reason: "Verify release notes RLS policies") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, tables)).to be_empty
    end

    tables.each do |table|
      policy = RlsDatabase.policy_definitions(connection, "public.#{table}")
        .map { |row| row["qual"].to_s }
        .join(" ")
      expect(policy).to include("organization_id")
    end
  end

  it "isolates release_notes, release_note_reads, and release_note_screenshots across organizations under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    note_a = TenantScope.with_company(company_a1.id) do
      create(:release_note, :published, organization: org_a, title: "Org A update")
    end
    note_b = TenantScope.with_company(company_b.id) do
      create(:release_note, :published, organization: org_b, title: "Org B update")
    end
    read_a = TenantScope.with_company(company_a1.id) do
      ReleaseNoteRead.mark_read!(organization_id: org_a.id, user: admin_a, release_note_ids: [ note_a.id ])
      ReleaseNoteRead.find_by!(user_id: admin_a.id, release_note_id: note_a.id)
    end
    read_b = TenantScope.with_company(company_b.id) do
      ReleaseNoteRead.mark_read!(organization_id: org_b.id, user: admin_b, release_note_ids: [ note_b.id ])
      ReleaseNoteRead.find_by!(user_id: admin_b.id, release_note_id: note_b.id)
    end
    shot_a = TenantScope.with_company(company_a1.id) do
      ReleaseNoteScreenshot.create!(
        organization: org_a,
        release_note: note_a,
        uploaded_by: admin_a,
        caption: "Org A demo screenshot",
        storage_key: "release-notes/org-#{org_a.id}/note-#{note_a.id}/a.png",
        content_type: "image/png",
        byte_size: 128,
        sha256: "a" * 64,
        original_filename: "a.png"
      )
    end
    shot_b = TenantScope.with_company(company_b.id) do
      ReleaseNoteScreenshot.create!(
        organization: org_b,
        release_note: note_b,
        uploaded_by: admin_b,
        caption: "Org B demo screenshot",
        storage_key: "release-notes/org-#{org_b.id}/note-#{note_b.id}/b.png",
        content_type: "image/png",
        byte_size: 128,
        sha256: "b" * 64,
        original_filename: "b.png"
      )
    end
    cleanup_a = TenantScope.with_company(company_a1.id) do
      ReleaseNoteScreenshotCleanup.create!(
        organization: org_a,
        storage_key: "release-notes/org-#{org_a.id}/cleanup-a.png"
      )
    end
    cleanup_b = TenantScope.with_company(company_b.id) do
      ReleaseNoteScreenshotCleanup.create!(
        organization: org_b,
        storage_key: "release-notes/org-#{org_b.id}/cleanup-b.png"
      )
    end

    # Any company in org_a sees org_a's notes, reads, and screenshots, never org_b's.
    [ company_a1, company_a2 ].each do |company|
      TenantScope.with_company(company.id) do
        expect(ReleaseNote.where(id: note_a.id).count).to eq(1)
        expect(ReleaseNote.where(id: note_b.id).count).to eq(0)
        expect(ReleaseNote.where(id: note_b.id).update_all(title: "Tampered")).to eq(0)

        expect(ReleaseNoteRead.where(id: read_a.id).count).to eq(1)
        expect(ReleaseNoteRead.where(id: read_b.id).count).to eq(0)
        expect(ReleaseNoteRead.where(id: read_b.id).update_all(read_at: Time.current)).to eq(0)

        expect(ReleaseNoteScreenshot.where(id: shot_a.id).count).to eq(1)
        expect(ReleaseNoteScreenshot.where(id: shot_b.id).count).to eq(0)
        expect(ReleaseNoteScreenshot.where(id: shot_b.id).update_all(caption: "Tampered")).to eq(0)

        expect(ReleaseNoteScreenshotCleanup.where(id: cleanup_a.id).count).to eq(1)
        expect(ReleaseNoteScreenshotCleanup.where(id: cleanup_b.id).count).to eq(0)
        expect(ReleaseNoteScreenshotCleanup.where(id: cleanup_b.id).update_all(attempts: 99)).to eq(0)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            create(:release_note, :published, organization: org_b, title: "Cross-org insert")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ReleaseNoteRead.insert_all!([
              {
                organization_id: org_b.id,
                user_id: admin_b.id,
                release_note_id: note_b.id,
                read_at: Time.current,
                created_at: Time.current,
                updated_at: Time.current
              }
            ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ReleaseNoteScreenshot.insert_all!([
              {
                organization_id: org_b.id,
                release_note_id: note_b.id,
                caption: "Cross-org screenshot",
                position: 1,
                storage_key: "release-notes/org-#{org_b.id}/note-#{note_b.id}/evil.png",
                content_type: "image/png",
                byte_size: 128,
                sha256: "c" * 64,
                original_filename: "evil.png",
                created_at: Time.current,
                updated_at: Time.current
              }
            ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)

        # Composite foreign key rejects a screenshot in org_a referencing a release note in org_b
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ReleaseNoteScreenshot.insert_all!([
              {
                organization_id: org_a.id,
                release_note_id: note_b.id,
                caption: "Mismatched parent org screenshot",
                position: 1,
                storage_key: "release-notes/org-#{org_a.id}/note-#{note_b.id}/mismatch.png",
                content_type: "image/png",
                byte_size: 128,
                sha256: "d" * 64,
                original_filename: "mismatch.png",
                created_at: Time.current,
                updated_at: Time.current
              }
            ])
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_release_note_screenshots_org_note/)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ReleaseNoteScreenshotCleanup.insert_all!([
              {
                organization_id: org_b.id,
                storage_key: "release-notes/org-#{org_b.id}/evil-cleanup.png",
                attempts: 0,
                created_at: Time.current,
                updated_at: Time.current
              }
            ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      end
    end

    # Missing tenant context is refused before querying Postgres.
    expect { ReleaseNote.limit(1).load }.to raise_error(TenantScope::MissingContextError, /release_notes/)
    expect { ReleaseNoteRead.limit(1).load }.to raise_error(TenantScope::MissingContextError, /release_note_reads/)
    expect { ReleaseNoteScreenshot.limit(1).load }.to raise_error(TenantScope::MissingContextError, /release_note_screenshots/)
    expect { ReleaseNoteScreenshotCleanup.limit(1).load }.to raise_error(TenantScope::MissingContextError, /release_note_screenshot_cleanups/)

    # System scope sees across organizations.
    TenantScope.as_system(reason: "Verify release notes across organizations") do
      expect(ReleaseNote.where(id: [ note_a.id, note_b.id ]).count).to eq(2)
      expect(ReleaseNoteRead.where(id: [ read_a.id, read_b.id ]).count).to eq(2)
      expect(ReleaseNoteScreenshot.where(id: [ shot_a.id, shot_b.id ]).count).to eq(2)
      expect(ReleaseNoteScreenshotCleanup.where(id: [ cleanup_a.id, cleanup_b.id ]).count).to eq(2)
    end
  end
end
