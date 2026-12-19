# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Agency notices RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, status: "active") }
  let!(:org_b) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: org_a, name: "Notice RLS Co A") }
  let!(:company_b) { create(:company, organization: org_a, name: "Notice RLS Co B") }
  let!(:practice_copy) do
    create(
      :company,
      organization: org_a,
      name: "Notice RLS Practice",
      payroll_environment: "migration_rehearsal",
      migration_source_company: company_a,
      migration_rehearsal_status: "ready",
      test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now
    )
  end
  let!(:foreign_company) { create(:company, organization: org_b, name: "Notice RLS Foreign Co") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: org_a, company: company_a) }
  let!(:accountant_a) { create(:user, role: :accountant, organization: org_a, company: company_a) }
  let!(:admin_b) { create(:user, role: :org_admin, organization: org_b, company: foreign_company) }

  before do
    create(:company_assignment, user: accountant_a, company: company_a)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers all three agency notice tables as direct-protected in RlsTables" do
    %w[agency_notices agency_notice_events agency_notice_documents].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates agency_notices, agency_notice_events, and agency_notice_documents across tenants under payroll_app NOBYPASSRLS" do
    records_a = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on!(company_a, AgencyNotice::SWITCH_KEY, actor: admin_a, expected_id: nil)
      doc_a = create(:client_document, company: company_a, uploaded_by: admin_a, category: "tax_notice", visible_to_client: false, scan_status: "clean")
      service = AgencyNotices::NoticeService.new(actor: admin_a)
      notice_a = service.create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Form 941 balance due notice",
          tax_year: 2026,
          quarter: 2,
          notice_date: PayrollBusinessClock.today - 5,
          received_on: PayrollBusinessClock.today - 2,
          response_due_on: PayrollBusinessClock.today + 10,
          assigned_to_id: accountant_a.id
        }
      )
      link_a = service.link_existing_document!(notice: notice_a, client_document_id: doc_a.id, role: "notice_copy")
      {
        notice_id: notice_a.id,
        event_ids: notice_a.events.pluck(:id),
        created_event_id: notice_a.events.find_by!(event_type: "created").id,
        link_id: link_a.id,
        attached_event_id: link_a.attached_event_id,
        doc_id: doc_a.id
      }
    end

    records_b = TenantScope.with_company(company_b.id) do
      ModuleSwitch.turn_on!(company_b, AgencyNotice::SWITCH_KEY, actor: admin_a, expected_id: nil)
      doc_b = create(:client_document, company: company_b, uploaded_by: admin_a, category: "tax_notice", visible_to_client: false, scan_status: "clean")
      service = AgencyNotices::NoticeService.new(actor: admin_a)
      notice_b = service.create!(
        company: company_b,
        attributes: {
          agency: "guam_drt",
          notice_code: "DRT-W1",
          title: "Guam W-1 withholding inquiry",
          tax_year: 2026,
          quarter: 2,
          notice_date: PayrollBusinessClock.today - 3,
          received_on: PayrollBusinessClock.today - 1,
          response_due_on: PayrollBusinessClock.today + 5
        }
      )
      link_b = service.link_existing_document!(notice: notice_b, client_document_id: doc_b.id, role: "notice_copy")
      {
        notice_id: notice_b.id,
        event_ids: notice_b.events.pluck(:id),
        link_id: link_b.id,
        attached_event_id: link_b.attached_event_id,
        doc_id: doc_b.id
      }
    end

    foreign_notice_id = TenantScope.with_company(foreign_company.id) do
      ModuleSwitch.turn_on!(foreign_company, AgencyNotice::SWITCH_KEY, actor: admin_b, expected_id: nil)
      AgencyNotices::NoticeService.new(actor: admin_b).create!(
        company: foreign_company,
        attributes: {
          agency: "ssa",
          notice_code: "CAWR-2026",
          title: "W-2 wage mismatch",
          tax_year: 2026,
          notice_date: PayrollBusinessClock.today - 4,
          received_on: PayrollBusinessClock.today - 1
        }
      ).id
    end

    # Cross-tenant isolation under company_a scope
    TenantScope.with_company(company_a.id) do
      expect(AgencyNotice.where(id: records_a[:notice_id]).count).to eq(1)
      expect(AgencyNotice.where(id: [ records_b[:notice_id], foreign_notice_id ]).count).to eq(0)

      expect(AgencyNoticeEvent.where(id: records_a[:event_ids]).count).to eq(records_a[:event_ids].size)
      expect(AgencyNoticeEvent.where(id: records_b[:event_ids]).count).to eq(0)

      expect(AgencyNoticeDocument.where(id: records_a[:link_id]).count).to eq(1)
      expect(AgencyNoticeDocument.where(id: records_b[:link_id]).count).to eq(0)

      # Composite tenant FKs block cross-company client_document and attached_event references even inside SQL
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_documents
                (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
              VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
            SQL
            company_a.id, records_a[:notice_id], records_b[:doc_id], records_a[:created_event_id], admin_a.id
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notice_documents_document_tenant/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO agency_notice_documents
                (company_id, agency_notice_id, client_document_id, attached_event_id, attached_by_id, role, created_at, updated_at)
              VALUES (?, ?, ?, ?, ?, 'notice_copy', NOW(), NOW())
            SQL
            company_a.id, records_a[:notice_id], records_b[:doc_id], records_b[:attached_event_id], admin_a.id
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notice_documents_(?:attached_event|document)_tenant/)
    end

    # Cross-tenant isolation under company_b scope
    TenantScope.with_company(company_b.id) do
      expect(AgencyNotice.where(id: records_b[:notice_id]).count).to eq(1)
      expect(AgencyNotice.where(id: [ records_a[:notice_id], foreign_notice_id ]).count).to eq(0)
      expect(AgencyNoticeEvent.where(id: records_a[:event_ids]).count).to eq(0)
      expect(AgencyNoticeDocument.where(id: records_a[:link_id]).count).to eq(0)
    end

    # Missing tenant context is refused on all 3 tables
    expect { AgencyNotice.limit(1).load }.to raise_error(TenantScope::MissingContextError, /agency_notices/)
    expect { AgencyNoticeEvent.limit(1).load }.to raise_error(TenantScope::MissingContextError, /agency_notice_events/)
    expect { AgencyNoticeDocument.limit(1).load }.to raise_error(TenantScope::MissingContextError, /agency_notice_documents/)

    # Authorized system-scope cross-company queue read strictly respects org & explicit company assignments
    TenantScope.as_system(reason: "Authorized firm agency notice queue read") do
      admin_queue = AgencyNotices::QueueQuery.new(user: admin_a).call
      expect(admin_queue[:data].map { |row| row[:id] }).to contain_exactly(records_a[:notice_id], records_b[:notice_id])
      expect(admin_queue[:meta][:eligible_companies].map { |c| c[:id] }).not_to include(practice_copy.id, foreign_company.id)

      accountant_queue = AgencyNotices::QueueQuery.new(user: accountant_a).call
      expect(accountant_queue[:data].map { |row| row[:id] }).to eq([ records_a[:notice_id] ])
      expect(accountant_queue[:meta][:eligible_companies].map { |c| c[:id] }).to eq([ company_a.id ])
    end

    # Composite tenant FKs enforce amendment link isolation under enforced RLS
    w2c_a_id = nil
    f941x_a_id = nil
    TenantScope.with_company(company_a.id) do
      w2c_a_id = W2cCorrectionBatch.create!(company: company_a, tax_year: 2025, sequence_number: 1).id
      f941x_a_id = Form941xCorrection.create!(
        company: company_a, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      ).id
    end
    w2c_b_id = nil
    f941x_b_id = nil
    TenantScope.with_company(company_b.id) do
      w2c_b_id = W2cCorrectionBatch.create!(company: company_b, tax_year: 2025, sequence_number: 1).id
      f941x_b_id = Form941xCorrection.create!(
        company: company_b, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      ).id
    end

    TenantScope.with_company(company_a.id) do
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            "UPDATE agency_notices SET linked_w2c_batch_id = ? WHERE id = ?",
            w2c_b_id, records_a[:notice_id]
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_w2c_batch_tenant/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            "UPDATE agency_notices SET linked_form_941x_id = ? WHERE id = ?",
            f941x_b_id, records_a[:notice_id]
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_agency_notices_form_941x_tenant/)

      connection.execute(ActiveRecord::Base.sanitize_sql_array([
        "UPDATE agency_notices SET linked_w2c_batch_id = ?, linked_form_941x_id = ? WHERE id = ?",
        w2c_a_id, f941x_a_id, records_a[:notice_id]
      ]))
      expect(AgencyNotice.find(records_a[:notice_id])).to have_attributes(
        linked_w2c_batch_id: w2c_a_id,
        linked_form_941x_id: f941x_a_id
      )
    end
  end
end
