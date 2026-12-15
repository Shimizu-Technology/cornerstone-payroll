# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping hours report exports RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Hours Export RLS Client A") }
  let!(:company_b) { create(:company, name: "Hours Export RLS Client B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def attributes(company, reference, bytes = "Staff hours detail\n")
    {
      company_id: company.id, reference: reference, export_kind: "detail_csv", period_start: Date.new(2026, 12, 1),
      period_end: Date.new(2026, 12, 7), period_source: "custom", scope: { "group_ids" => [ 1 ], "include_time_only" => false },
      summary: { "totals" => { "minutes" => 60 } }, readiness: "complete", content_sha256: Digest::SHA256.hexdigest(bytes),
      source_fingerprint: "a" * 64, file_name: "staff-hours.csv", content_type: "text/csv", byte_size: bytes.bytesize, content: bytes,
      created_by_user_id: admin_a.id, created_at: Time.current
    }
  end

  it "registers the table as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_hours_report_exports")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("timekeeping_hours_report_exports")
  end

  it "isolates saved exports by company, keeps them append-only and checks the checksum against the bytes" do
    id = TenantScope.with_company(company_a.id) do
      export = TimekeepingHoursReportExport.create!(attributes(company_a, "HR-RLS-A"))
      expect(export).to be_readonly
      saved = TimekeepingHoursReportExport.where(id: export.id)
      expect { ActiveRecord::Base.transaction(requires_new: true) { saved.update_all(content: "changed", content_sha256: Digest::SHA256.hexdigest("changed")) } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { saved.delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingHoursReportExport.insert!(attributes(company_a, "HR-RLS-BAD").merge(content_sha256: "b" * 64))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_hours_exports_checksum_check/)
      export.id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingHoursReportExport.where(id: id)).to be_empty
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingHoursReportExport.insert!(attributes(company_a, "HR-RLS-X")) }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingHoursReportExport.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_hours_report_exports/)
  end
end
