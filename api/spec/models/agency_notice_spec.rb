# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgencyNotice, type: :model do
  let!(:organization) { create(:organization, status: "active") }
  let!(:other_organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization) }
  let!(:other_company) { create(:company, organization: organization) }
  let!(:foreign_company) { create(:company, organization: other_organization) }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company) }

  before do
    ModuleSwitch.turn_on!(company, described_class::SWITCH_KEY, actor: org_admin, expected_id: nil)
  end

  def valid_attributes(overrides = {})
    {
      company: company,
      created_by: org_admin,
      agency: "irs",
      notice_code: "CP161",
      title: "Form 941 penalty inquiry",
      tax_year: 2026,
      quarter: 1,
      notice_date: PayrollBusinessClock.today - 5,
      received_on: PayrollBusinessClock.today - 2,
      response_due_on: PayrollBusinessClock.today + 10
    }.merge(overrides)
  end

  describe "Payroll-vs.-Tax routing cue" do
    it "warns on individual, business income-tax, and GRT notices without payroll withholding context" do
      [
        [ "CP2000", "Form 1040 notice" ],
        [ "CP2000", "1120-S CP2000" ],
        [ "CP2000", "1120-S notice" ],
        [ "LTR-1120S", "1120S adjustment" ],
        [ "CP162", "1065 penalty" ],
        [ "DRT-GRT", "Guam GRT deficiency" ],
        [ "LTR", "²1040" ]
      ].each do |code, title|
        expect(AgencyNotices::RoutingCue.routing_warning?(notice_code: code, title: title)).to be(true),
          "Expected routing warning for #{code.inspect} / #{title.inspect}"
      end
    end

    it "does not false-positive on payroll withholding notices or Unicode whitespace / letter boundaries" do
      [
        [ "DRT-W1", "Guam W-1 income tax withheld" ],
        [ "CP210", "Form 941-X withholding adjustment" ],
        [ "SSA-W2", "W-2GU mismatch" ],
        [ "DRT-500", "Form 500 withholding deposit" ],
        [ "DRT-SWICA", "SWICA notice" ],
        [ "CP161", "FICA penalty" ],
        [ "LTR-COMBINED", "Combined 1120-S and Form 941 withholding notice" ],
        [ "CP2000", "1040 Form\u00A0500" ],
        [ "CP2000", "1040 Form\u0085500" ],
        [ "CP2000", "1040 Form\uFEFF500" ],
        [ "LTR", "é1040" ]
      ].each do |code, title|
        expect(AgencyNotices::RoutingCue.routing_warning?(notice_code: code, title: title)).to be(false),
          "Expected NO routing warning for #{code.inspect} / #{title.inspect}"
      end
    end
  end

  describe "assignee validation via CompanyStaffAccess" do
    it "accepts active org_admin and explicitly assigned staff" do
      create(:company_assignment, user: accountant, company: company, expires_at: 2.days.from_now)

      expect(described_class.new(valid_attributes(assigned_to: org_admin))).to be_valid
      expect(described_class.new(valid_attributes(assigned_to: accountant))).to be_valid
    end

    it "rejects client, employee, portal_employee, inactive, cross-org, and expired-assignment users" do
      client_user = create(:user, :with_client_assignment, role: :client, organization: organization, company: company)
      employee_user = create(:user, role: :employee, organization: organization, company: company)
      portal_employee = create(:user, role: :portal_employee, organization: organization, company: company)
      inactive_admin = create(:user, role: :org_admin, organization: organization, company: company, active: false)
      foreign_admin = create(:user, role: :org_admin, organization: other_organization, company: foreign_company)

      # Staff whose explicit assignment expired even though user.company_id == company.id
      expired_staff = create(:user, role: :accountant, organization: organization, company: company)
      create(:company_assignment, user: expired_staff, company: company, expires_at: 1.minute.ago)

      [ client_user, employee_user, portal_employee, inactive_admin, foreign_admin, expired_staff ].each do |invalid_user|
        notice = described_class.new(valid_attributes(assigned_to: invalid_user))
        expect(notice).not_to be_valid, "Expected #{invalid_user.role} (#{invalid_user.id}) to be rejected"
        expect(notice.errors[:assigned_to_id]).to be_present
      end
    end
  end

  describe "validations and constraints" do
    it "enforces date consistency, quarter-requires-tax-year, and disposition on close" do
      bad_dates = described_class.new(valid_attributes(received_on: PayrollBusinessClock.today - 10))
      expect(bad_dates).not_to be_valid
      expect(bad_dates.errors[:received_on]).to include("cannot be earlier than the notice date")

      future_received = described_class.new(valid_attributes(received_on: PayrollBusinessClock.today + 1))
      expect(future_received).not_to be_valid
      expect(future_received.errors[:received_on]).to include("cannot be in the future")

      missing_year = described_class.new(valid_attributes(tax_year: nil, quarter: 2))
      expect(missing_year).not_to be_valid
      expect(missing_year.errors[:tax_year]).to include("is required when quarter is specified")

      missing_disposition = described_class.new(valid_attributes(status: "resolved", resolved_by: org_admin, resolved_at: Time.current, disposition: nil))
      expect(missing_disposition).not_to be_valid
      expect(missing_disposition.errors[:disposition]).to include("is required when resolving or closing a notice")
    end

    it "treats response_sent notices as active but neither overdue nor due_soon" do
      today = PayrollBusinessClock.today
      open_overdue = described_class.new(valid_attributes(status: "open", response_due_on: today - 2))
      in_progress_overdue = described_class.new(valid_attributes(status: "in_progress", response_due_on: today - 2))
      response_sent_past_due = described_class.new(valid_attributes(status: "response_sent", response_due_on: today - 2))
      response_sent_soon = described_class.new(valid_attributes(status: "response_sent", response_due_on: today + 2))

      expect(open_overdue.overdue?(today)).to be(true)
      expect(in_progress_overdue.overdue?(today)).to be(true)
      expect(response_sent_past_due.active?).to be(true)
      expect(response_sent_past_due.overdue?(today)).to be(false)
      expect(response_sent_soon.due_soon?(today)).to be(false)
    end

    it "rejects practice copies and cross-company linked filing records" do
      sandbox = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        migration_source_company: company,
        migration_rehearsal_status: "ready",
        test_workspace_purpose: "sandbox",
        test_workspace_expires_at: 3.days.from_now
      )
      expect(described_class.new(valid_attributes(company: sandbox))).not_to be_valid

      other_filing = PayrollFilingRecord.create!(
        company: other_company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 1,
        submitted_at: Time.current,
        confirmation_number: "DRT-OTHER-1",
        source_fingerprint: "a" * 64
      )
      cross_filing = described_class.new(valid_attributes(linked_filing_record: other_filing))
      expect(cross_filing).not_to be_valid
      expect(cross_filing.errors[:linked_filing_record_id]).to be_present
    end

    it "allows same-company W-2c and Form 941-X links, rejects cross-company or nonexistent IDs identically, and restricts parent destroy" do
      same_w2c = W2cCorrectionBatch.create!(company: company, tax_year: 2025, sequence_number: 1)
      other_w2c = W2cCorrectionBatch.create!(company: other_company, tax_year: 2025, sequence_number: 1)
      same_941x = Form941xCorrection.create!(
        company: company, tax_year: 2026, quarter: 1, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )
      other_941x = Form941xCorrection.create!(
        company: other_company, tax_year: 2026, quarter: 1, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )

      cross_w2c = described_class.new(valid_attributes(linked_w2c_batch_id: other_w2c.id))
      missing_w2c = described_class.new(valid_attributes(linked_w2c_batch_id: 999_999_999))
      expect(cross_w2c).not_to be_valid
      expect(missing_w2c).not_to be_valid
      expect(cross_w2c.errors[:linked_w2c_batch_id]).to eq([ "must belong to the same company" ])
      expect(missing_w2c.errors[:linked_w2c_batch_id]).to eq(cross_w2c.errors[:linked_w2c_batch_id])

      cross_941x = described_class.new(valid_attributes(linked_form_941x_id: other_941x.id))
      missing_941x = described_class.new(valid_attributes(linked_form_941x_id: 999_999_999))
      expect(cross_941x).not_to be_valid
      expect(missing_941x).not_to be_valid
      expect(cross_941x.errors[:linked_form_941x_id]).to eq([ "must belong to the same company" ])
      expect(missing_941x.errors[:linked_form_941x_id]).to eq(cross_941x.errors[:linked_form_941x_id])

      linked = described_class.create!(valid_attributes(linked_w2c_batch: same_w2c, linked_form_941x: same_941x))
      expect(same_w2c.agency_notices).to contain_exactly(linked)
      expect(same_941x.agency_notices).to contain_exactly(linked)

      expect(same_w2c.destroy).to be(false)
      expect(same_w2c.errors[:base]).to be_present
      expect(same_941x.destroy).to be(false)
      expect(same_941x.errors[:base]).to be_present
    end
  end

  describe "append-only agency_notice_events and retained proof DB triggers" do
    it "refuses UPDATE and DELETE on agency_notice_events at both model and PostgreSQL trigger layers" do
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company,
        attributes: valid_attributes.except(:company, :created_by)
      )
      event = notice.events.sole

      expect { event.update!(note: "tampered") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect { event.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(
            "UPDATE agency_notice_events SET note = 'tampered' WHERE id = #{event.id}"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /agency_notice_events are append-only/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(
            "DELETE FROM agency_notice_events WHERE id = #{event.id}"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /agency_notice_events are append-only/)
    end

    it "protects retained proof ClientDocuments from delete and archival at DB trigger layer even after unlink" do
      service = AgencyNotices::NoticeService.new(actor: org_admin)
      notice = service.create!(company: company, attributes: valid_attributes.except(:company, :created_by))
      doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: "clean")

      service.link_existing_document!(notice: notice, client_document_id: doc.id, role: "notice_copy")
      service.unlink_document!(notice: notice, client_document_id: doc.id, note: "Replaced by clean scan")

      expect(doc.reload.evidence_retained).to be(true)
      expect(doc.hard_retained_evidence?).to be(true)
      expect { doc.archive_or_destroy!(actor: org_admin) }.to raise_error(ClientDocument::RetainedEvidenceError)

      # Even if evidence_retained were bypassed directly in SQL, agency_notice_events still protects it
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(
            "UPDATE client_documents SET archived_at = NOW() WHERE id = #{doc.id}"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(
            "DELETE FROM client_documents WHERE id = #{doc.id}"
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)
    end

    it "rejects blocked-scan documents, any link UPDATE (immutability), and invalid proof events at PostgreSQL trigger layer" do
      service = AgencyNotices::NoticeService.new(actor: org_admin)
      notice = service.create!(company: company, attributes: valid_attributes.except(:company, :created_by))
      other_notice = service.create!(company: company, attributes: valid_attributes(notice_code: "CP210").except(:company, :created_by))
      clean_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: "clean")
      other_clean_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: "clean")
      archived_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "misc", scan_status: "clean", archived_at: 1.day.ago, archived_by: org_admin)

      link = service.link_existing_document!(notice: notice, client_document_id: clean_doc.id, role: "notice_copy")
      valid_attach_event_id = link.attached_event_id

      ClientDocumentScanner::BLOCKED_STATUSES.each do |blocked_status|
        blocked_doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: blocked_status)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
              <<~SQL.squish,
                INSERT INTO agency_notice_documents
                  (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
              SQL
              company.id, notice.id, blocked_doc.id, valid_attach_event_id, org_admin.id
            ]))
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /blocked scan status/)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
              <<~SQL.squish,
                INSERT INTO agency_notice_events
                  (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
                VALUES (?, ?, ?, 'document_attached', ?, '{}'::jsonb, NOW(), NOW(), NOW())
              SQL
              company.id, notice.id, org_admin.id, blocked_doc.id
            ]))
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /blocked scan status/)
      end

      # Archived document refused on document_attached event
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_events
                (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
              VALUES (?, ?, ?, 'document_attached', ?, '{}'::jsonb, NOW(), NOW(), NOW())
            SQL
            company.id, notice.id, org_admin.id, archived_doc.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /active and unarchived/)

      # Every UPDATE on agency_notice_documents (including id, role, retargeting) is unconditionally refused as immutable
      [
        "UPDATE agency_notice_documents SET id = #{link.id + 1000} WHERE id = #{link.id}",
        "UPDATE agency_notice_documents SET role = 'response_packet' WHERE id = #{link.id}",
        "UPDATE agency_notice_documents SET client_document_id = #{other_clean_doc.id} WHERE id = #{link.id}",
        "UPDATE agency_notice_documents SET agency_notice_id = #{other_notice.id} WHERE id = #{link.id}"
      ].each do |sql|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(sql)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Agency notice document links are immutable/)
      end

      expect { link.update!(role: "response_packet") }.to raise_error(ActiveRecord::ReadOnlyRecord, /immutable/)

      # document_unlinked on a never-attached document with evidence_retained=true from another workflow is refused
      other_workflow_retained = create(
        :client_document,
        company: company,
        uploaded_by: org_admin,
        category: "tax_notice",
        visible_to_client: false,
        scan_status: "clean",
        evidence_retained: true
      )
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_events
                (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
              VALUES (?, ?, ?, 'document_unlinked', ?, '{}'::jsonb, NOW(), NOW(), NOW())
            SQL
            company.id, notice.id, org_admin.id, other_workflow_retained.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /prior document_attached event/)

      # note_added with non-null client_document_id is refused at DB level
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_events
                (company_id, agency_notice_id, actor_id, event_type, client_document_id, note, metadata, occurred_at, created_at, updated_at)
              VALUES (?, ?, ?, 'note_added', ?, 'Sneaky doc ref', '{}'::jsonb, NOW(), NOW(), NOW())
            SQL
            company.id, notice.id, org_admin.id, other_workflow_retained.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /document_attached and document_unlinked|agency_notice_events_document_event_type_check/)

      # document_attached with client_document_id NULL is refused at DB level
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_events
                (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
              VALUES (?, ?, ?, 'document_attached', NULL, '{}'::jsonb, NOW(), NOW(), NOW())
            SQL
            company.id, notice.id, org_admin.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /require a client_document_id|agency_notice_events_document_event_type_check/)
    end

    it "blocks reusing any prior document_attached event after unlink (even with surplus attach events) and accepts a brand-new event" do
      service = AgencyNotices::NoticeService.new(actor: org_admin)
      notice = service.create!(company: company, attributes: valid_attributes.except(:company, :created_by))
      doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: "clean")

      first_link = service.link_existing_document!(notice: notice, client_document_id: doc.id, role: "notice_copy")
      first_attach_event_id = first_link.attached_event_id

      # Record a surplus document_attached event BEFORE unlinking
      surplus_attach_event = notice.events.create!(
        company: company,
        actor: org_admin,
        event_type: "document_attached",
        client_document: doc,
        metadata: { role: "notice_copy", source: "surplus" },
        occurred_at: Time.current
      )

      service.unlink_document!(notice: notice, client_document_id: doc.id, note: "Temporarily unlinked")

      # Direct SQL reattach reusing EITHER the original OR the pre-unlink surplus document_attached event fails!
      [ first_attach_event_id, surplus_attach_event.id ].each do |stale_event_id|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
              <<~SQL.squish,
                INSERT INTO agency_notice_documents
                  (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
              SQL
              company.id, notice.id, doc.id, stale_event_id, org_admin.id
            ]))
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /fresh document_attached event after the latest unlink/)
      end

      # Direct SQL reattach WITH a brand-new document_attached event succeeds
      fresh_event_id = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        fresh_event_id = ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            INSERT INTO agency_notice_events
              (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
            VALUES (?, ?, ?, 'document_attached', ?, '{}'::jsonb, NOW(), NOW(), NOW())
            RETURNING id
          SQL
          company.id, notice.id, org_admin.id, doc.id
        ])).to_i
        ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            INSERT INTO agency_notice_documents
              (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, 'response_packet', NOW(), NOW())
          SQL
          company.id, notice.id, doc.id, fresh_event_id, org_admin.id
        ]))
      end

      expect(
        AgencyNoticeDocument.exists?(
          company_id: company.id,
          agency_notice_id: notice.id,
          client_document_id: doc.id,
          attached_event_id: fresh_event_id,
          role: "response_packet"
        )
      ).to be(true)
    end

    it "guarantees evidence_retained=true and matching document_attached event in DB even on direct SQL inserts" do
      service = AgencyNotices::NoticeService.new(actor: org_admin)
      notice = service.create!(company: company, attributes: valid_attributes.except(:company, :created_by))
      doc = create(:client_document, company: company, uploaded_by: org_admin, category: "tax_notice", visible_to_client: false, scan_status: "clean", evidence_retained: false)
      created_event = notice.events.find_by!(event_type: "created")

      # Direct SQL insert into agency_notice_documents WITHOUT attached_event_id fails NOT NULL
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_documents
                (company_id, agency_notice_id, client_document_id, attached_by_id, role, created_at, updated_at)
              VALUES (?, ?, ?, ?, 'notice_copy', NOW(), NOW())
            SQL
            company.id, notice.id, doc.id, org_admin.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /attached_event_id|matching document_attached event/)

      # Direct SQL insert referencing a non-document_attached event fails BEFORE INSERT check
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_documents
                (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
              VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
            SQL
            company.id, notice.id, doc.id, created_event.id, org_admin.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /matching document_attached event/)
      expect(doc.reload.evidence_retained).to be(false)

      # Direct SQL insert WITH a matching document_attached event succeeds, sets evidence_retained=true,
      # and survives unlinking (delete/archive refused + downloadable_document_for returns the doc).
      ActiveRecord::Base.transaction(requires_new: true) do
        attach_event_id = ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            INSERT INTO agency_notice_events
              (company_id, agency_notice_id, actor_id, event_type, client_document_id, metadata, occurred_at, created_at, updated_at)
            VALUES (?, ?, ?, 'document_attached', ?, '{}'::jsonb, NOW(), NOW(), NOW())
            RETURNING id
          SQL
          company.id, notice.id, org_admin.id, doc.id
        ])).to_i
        ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            INSERT INTO agency_notice_documents
              (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
          SQL
          company.id, notice.id, doc.id, attach_event_id, org_admin.id
        ]))
      end

      expect(doc.reload.evidence_retained).to be(true)

      # Remove active link directly in SQL
      ActiveRecord::Base.connection.execute(
        "DELETE FROM agency_notice_documents WHERE company_id = #{company.id} AND agency_notice_id = #{notice.id} AND client_document_id = #{doc.id}"
      )

      expect(AgencyNotices::NoticeService.downloadable_document_for(notice: notice, document_id: doc.id)).to eq(doc)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("UPDATE client_documents SET archived_at = NOW() WHERE id = #{doc.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("DELETE FROM client_documents WHERE id = #{doc.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)
    end
  end
end
