# frozen_string_literal: true

require "rails_helper"
require "base64"

RSpec.describe "ReleaseNotes services (DraftImporter, EarlierChangesBackfill, ScreenshotStorageService)", type: :model do
  let!(:organization) { create(:organization) }
  let!(:other_organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:super_admin) { create(:user, organization: organization, company: company, role: "super_admin") }

  # Minimal valid 1x1 PNG
  let(:png_bytes) do
    Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=").b
  end

  # Minimal valid 1x1 lossless WebP (VP8L)
  let(:webp_bytes) do
    Base64.decode64("UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=").b
  end

  # Minimal valid 1x1 JPEG
  let(:jpeg_bytes) do
    Base64.decode64(
      "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////" \
      "wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
    ).b
  end

  def uploaded_io(bytes, filename:, content_type:)
    file = Tempfile.new([ File.basename(filename, ".*"), File.extname(filename) ])
    file.binmode
    file.write(bytes)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, original_filename: filename)
  end

  describe ReleaseNotes::DraftImporter do
    it "creates draft notes idempotently by external_key and never auto-publishes client_portal notes" do
      items = [
        {
          "external_key" => "pr-1121",
          "title" => "What's new page for staff",
          "what" => "Added a plain-language What's new page.",
          "why" => "Makes updates easy to follow.",
          "where_label" => "Open What's new",
          "where_path" => "/app/whats-new",
          "audience" => "firm_staff",
          "category" => "new",
          "gates" => { "required_capability" => "payroll_operations" },
          "major" => false
        },
        {
          "external_key" => "pr-1122-client",
          "title" => "Faster file uploads for clients",
          "what" => "Drag multiple files into a pay period at once.",
          "why" => "Saves time every pay run.",
          "where_label" => "Open Pay period files",
          "where_path" => "/payroll-files",
          "audience" => "client_portal",
          "category" => "changed",
          "gates" => { "module_switch_key" => "client_portal_enabled" },
          "major" => true,
          "publish" => true
        }
      ]

      importer = described_class.new(organization: organization, user: super_admin, publish_staff: true)
      first_run = importer.import!(items)

      expect(first_run.created.size).to eq(2)
      expect(first_run.skipped).to be_empty

      staff_note = ReleaseNote.find_by!(organization: organization, external_key: "pr-1121")
      expect(staff_note.status).to eq("published")
      expect(staff_note.published_at).to be_present
      expect(staff_note.required_capability).to eq("payroll_operations")

      client_note = ReleaseNote.find_by!(organization: organization, external_key: "pr-1122-client")
      expect(client_note.status).to eq("draft")
      expect(client_note.published_at).to be_nil
      expect(client_note.approved_at).to be_nil
      expect(client_note.module_switch_key).to eq("client_portal_enabled")
      expect(client_note.major).to be(true)

      # Re-running with the same external_key is idempotent and leaves existing records unchanged
      client_note.update!(title: "Manually refined title")
      second_run = importer.import!(items)
      expect(second_run.created).to be_empty
      expect(second_run.skipped.map(&:id)).to contain_exactly(staff_note.id, client_note.id)
      expect(client_note.reload.title).to eq("Manually refined title")

      # Audit logs were recorded for the created notes
      expect(AuditLog.where(record_type: "ReleaseNote", record_id: [ staff_note.id, client_note.id ]).count).to eq(2)
    end

    it "keeps firm_staff notes in draft when publish_staff is false" do
      importer = described_class.new(organization: organization, publish_staff: false)
      result = importer.import!([
        {
          external_key: "pr-1200",
          title: "Staff draft",
          what: "Drafted at deploy time.",
          why: "Review before publishing.",
          audience: "firm_staff"
        }
      ])

      expect(result.created.first.status).to eq("draft")
      expect(result.created.first.published_at).to be_nil
    end

    it "requires external_key, trims whitespace before lookup, and rolls back the org batch on invalid items" do
      importer = described_class.new(organization: organization, user: super_admin, publish_staff: true)

      # Trimmed external_key creates canonical key and skips subsequent padded lookups
      first = importer.import!([
        {
          external_key: "  pr-trim-42  ",
          title: "Trimmed key note",
          what: "Leading and trailing spaces should trim.",
          why: "Avoids accidental duplicates.",
          audience: "firm_staff"
        }
      ])
      expect(first.created.first.external_key).to eq("pr-trim-42")

      second = importer.import!([
        {
          external_key: "\tpr-trim-42\n",
          title: "Duplicate trimmed key note",
          what: "Should be skipped.",
          why: "Idempotency check.",
          audience: "firm_staff"
        }
      ])
      expect(second.created).to be_empty
      expect(second.skipped.map(&:id)).to eq([ first.created.first.id ])

      # Missing external_key rejects the entire batch atomically
      expect do
        importer.import!([
          {
            external_key: "pr-rollback-1",
            title: "First valid item",
            what: "Should roll back when second fails.",
            why: "Atomic batch.",
            audience: "firm_staff"
          },
          {
            external_key: "   ",
            title: "Blank key item",
            what: "Invalid.",
            why: "No key.",
            audience: "firm_staff"
          }
        ])
      end.to raise_error(described_class::InvalidInput, /missing a required external_key/)
      expect(ReleaseNote.where(organization: organization, external_key: "pr-rollback-1")).to be_empty

      # Model validation failure on a later item rolls back earlier items in the same org transaction
      expect do
        importer.import!([
          {
            external_key: "pr-rollback-2",
            title: "Valid item before invalid one",
            what: "Should roll back on RecordInvalid.",
            why: "Atomic batch.",
            audience: "firm_staff"
          },
          {
            external_key: "pr-invalid-title",
            title: "",
            what: "Missing title.",
            why: "Invalid model.",
            audience: "firm_staff"
          }
        ])
      end.to raise_error(ActiveRecord::RecordInvalid)
      expect(ReleaseNote.where(organization: organization, external_key: "pr-rollback-2")).to be_empty
    end

    it "rescues RecordNotUnique from concurrent imports into skip when present or ConflictError when absent" do
      importer = described_class.new(organization: organization, user: super_admin, publish_staff: false)
      existing = create(:release_note, organization: organization, external_key: "pr-race-existing", title: "Winner")

      # Simulate race: initial find_by misses, save! raises RecordNotUnique, recovery find_by sees winner
      find_calls = 0
      allow(ReleaseNote).to receive(:find_by).and_wrap_original do |orig, **kwargs|
        if kwargs[:external_key] == "pr-race-existing"
          find_calls += 1
          find_calls == 1 ? nil : orig.call(**kwargs)
        else
          orig.call(**kwargs)
        end
      end
      allow_any_instance_of(ReleaseNote).to receive(:save!).and_wrap_original do |orig, *args, **kwargs|
        if orig.receiver.external_key == "pr-race-existing"
          raise ActiveRecord::RecordNotUnique, "duplicate key"
        end
        orig.call(*args, **kwargs)
      end

      result = importer.import!([
        {
          external_key: "pr-race-existing",
          title: "Loser",
          what: "Raced with existing.",
          why: "Should skip cleanly.",
          audience: "firm_staff"
        }
      ])
      expect(result.created).to be_empty
      expect(result.skipped).to eq([ existing ])

      # When the conflicting row still cannot be found, raises ConflictError cleanly
      allow_any_instance_of(ReleaseNote).to receive(:save!).and_raise(ActiveRecord::RecordNotUnique, "duplicate key")
      expect do
        importer.import!([
          {
            external_key: "pr-race-missing",
            title: "Conflict",
            what: "Raced with uncommitted row.",
            why: "Raises ConflictError.",
            audience: "firm_staff"
          }
        ])
      end.to raise_error(described_class::ConflictError, /pr-race-missing/)
    end

    it "ignores status and approved_by_id inputs and never publishes client_portal notes even with publish: true" do
      importer = described_class.new(organization: organization, user: super_admin, publish_staff: false)
      result = importer.import!([
        {
          external_key: "pr-client-ignored-fields",
          title: "Client note with forged fields",
          what: "Should stay draft.",
          why: "Safety invariant.",
          audience: "client_portal",
          publish: true,
          status: "published",
          approved_by_id: super_admin.id,
          approved_at: Time.current
        }
      ])

      note = result.created.first
      expect(note.status).to eq("draft")
      expect(note.approved_by_id).to be_nil
      expect(note.approved_at).to be_nil
      expect(note.published_at).to be_nil
    end
  end

  describe ReleaseNotes::EarlierChangesBackfill do
    it "idempotently creates the Sep–Dec 2026 summary entries for firm staff" do
      first = described_class.run!(organization: organization)
      expect(first.created.size).to eq(4)
      expect(first.skipped).to be_empty

      summaries = ReleaseNote.for_organization(organization).summaries.order(:released_on)
      expect(summaries.map(&:title)).to eq([ "September 2026", "October 2026", "November 2026", "December 2026" ])
      expect(summaries.all?(&:firm_staff?)).to be(true)
      expect(summaries.all?(&:published?)).to be(true)
      expect(summaries.none?(&:major?)).to be(true)
      expect(summaries.first.what_changed).to include("QuickBooks")
      expect(summaries.second.what_changed).to include("flight-school client", "Check printing alignment", "close-out checklist")
      expect(summaries.third.what_changed).to include("W-2 and 1099", "Client portal", "Employee app", "Two-step sign-in prepared")
      expect(summaries.fourth.what_changed).to include("Two-step sign-in required for everyone", "Kiosk time clock", "What's new")

      second = described_class.run!(organization: organization)
      expect(second.created).to be_empty
      expect(second.skipped.size).to eq(4)
    end
  end

  describe ReleaseNotes::ScreenshotStorageService do
    let!(:note) { create(:release_note, organization: organization) }
    let(:service) { described_class.new }

    it "attaches and downloads PNG, JPEG, and WebP screenshots with SHA-256 verification" do
      [
        [ png_bytes, "demo-1.png", "image/png" ],
        [ jpeg_bytes, "demo-2.jpg", "image/jpeg" ],
        [ webp_bytes, "demo-3.webp", "image/webp" ]
      ].each do |bytes, filename, expected_type|
        upload = uploaded_io(bytes, filename: filename, content_type: expected_type)
        screenshot = service.attach!(note: note, file: upload, caption: "Demo #{filename}", uploaded_by: super_admin)

        expect(screenshot.content_type).to eq(expected_type)
        expect(screenshot.byte_size).to eq(bytes.bytesize)
        expect(screenshot.storage_key).to start_with("release-notes/organization-#{organization.id}/note-#{note.id}/")
        expect(service.download(screenshot)).to eq(bytes)
      end
    end

    it "rejects missing captions, unsupported types (SVG/HTML), and oversized files" do
      svg = uploaded_io('<svg xmlns="http://www.w3.org/2000/svg"></svg>', filename: "evil.svg", content_type: "image/svg+xml")
      expect do
        service.attach!(note: note, file: svg, caption: "Should fail", uploaded_by: super_admin)
      end.to raise_error(described_class::InvalidImage, /PNG, JPEG, or WebP/)

      html = uploaded_io("<!DOCTYPE html><html><body><script>alert(1)</script></body></html>", filename: "evil.html", content_type: "text/html")
      expect do
        service.attach!(note: note, file: html, caption: "Should fail", uploaded_by: super_admin)
      end.to raise_error(described_class::InvalidImage, /PNG, JPEG, or WebP/)

      spoofed_html = uploaded_io("<!DOCTYPE html><html><body><script>alert(1)</script></body></html>", filename: "spoof.png", content_type: "image/png")
      expect do
        service.attach!(note: note, file: spoofed_html, caption: "Should fail", uploaded_by: super_admin)
      end.to raise_error(described_class::InvalidImage, /PNG, JPEG, or WebP/)

      valid_png = uploaded_io(png_bytes, filename: "ok.png", content_type: "image/png")
      expect do
        service.attach!(note: note, file: valid_png, caption: "   ", uploaded_by: super_admin)
      end.to raise_error(described_class::InvalidImage, /Caption/)

      oversized = StringIO.new(png_bytes + ("\x00".b * (ReleaseNoteScreenshot::MAX_BYTES + 1)))
      expect do
        service.attach!(note: note, file: oversized, caption: "Too big", uploaded_by: super_admin)
      end.to raise_error(described_class::InvalidImage, /5 MB/)
    end
  end
end
