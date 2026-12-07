# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Native-time switch dates RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Switch Dates RLS A") }
  let!(:company_b) { create(:company, name: "Switch Dates RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers switch dates as a direct-protected company table" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_time_authority_boundaries")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("timekeeping_time_authority_boundaries")
    expect(RlsTables::RLS_EXEMPT_TABLES).not_to include("timekeeping_time_authority_boundaries")
  end

  it "isolates switch dates by company and keeps them as recorded under RLS" do
    boundary_id = TenantScope.with_company(company_a.id) do
      boundary = TimekeepingTimeAuthorityBoundary.create!(company: company_a, subject_kind: "company", effective_on: Date.new(2026, 12, 16),
                                                          reason: "First native period", set_by_user: admin_a)
      {
        "UPDATE timekeeping_time_authority_boundaries SET effective_on = '2026-12-01' WHERE id = #{boundary.id}" => /identity is immutable/,
        "DELETE FROM timekeeping_time_authority_boundaries WHERE id = #{boundary.id}" => /cannot be deleted/,
        "UPDATE timekeeping_time_authority_boundaries SET updated_at = now() WHERE id = #{boundary.id}" => /only be retired once/
      }.each do |sql, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end
      boundary.update!(status: "retired", retired_by_user: admin_a, retired_at: Time.current, retire_reason: "Pushed back")
      expect { ActiveRecord::Base.transaction(requires_new: true) { boundary.update!(retire_reason: "Changed my mind") } }
        .to raise_error(ActiveRecord::StatementInvalid, /only be retired once/)
      boundary.id
    end

    TenantScope.with_company(company_a.id) { expect(TimekeepingTimeAuthorityBoundary.where(id: boundary_id).count).to eq(1) }
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingTimeAuthorityBoundary.where(id: boundary_id).count).to eq(0)
      expect(TimekeepingTimeAuthorityBoundary.where(company_id: company_a.id).update_all(reason: "Hijacked")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingTimeAuthorityBoundary.create!(company_id: company_a.id, subject_kind: "company", effective_on: Date.new(2026, 12, 1),
                                                   reason: "Cross-tenant", set_by_user: admin_a)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    expect { TimekeepingTimeAuthorityBoundary.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_time_authority_boundaries/)
  end
end
