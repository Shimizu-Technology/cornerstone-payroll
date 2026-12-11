# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping time-only RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company, name: "Time-only RLS Client A")
  end
  let!(:company_b) do
    create(:company, name: "Time-only RLS Client B")
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:contributor) { create(:user, role: :portal_employee, organization: company_a.organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers both tables as direct-protected in RlsTables" do
    %w[timekeeping_time_only_grants timekeeping_time_only_entries].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates grants and entries by company and keeps them append-only under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      grant = TimekeepingTimeOnlyGrant.create!(
        company: company_a, user: contributor, status: "active", grant_reason: "Owner costing",
        granted_by_user: admin_a, granted_at: Time.current
      )
      entry = TimekeepingTimeOnlyEntry.create!(
        company: company_a, grant: grant, user: contributor, work_date: Date.new(2026, 12, 7), minutes: 60,
        description: "Review", action_key: "rls-1", request_fingerprint: "a" * 64, submitted_at: Time.current
      )

      expect { ActiveRecord::Base.transaction(requires_new: true) { entry.update_columns(minutes: 30) } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { entry.delete } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { grant.delete } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { grant.update_columns(user_id: admin_a.id) } }
        .to raise_error(ActiveRecord::StatementInvalid, /immutable/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          grant.update_columns(status: "revoked", revoked_by_user_id: admin_a.id, revoked_at: Time.current, revocation_reason: nil)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_time_only_grants_lifecycle_check/)

      grant.reload
      grant.assign_attributes(status: "revoked", revoked_by_user: admin_a, revoked_at: Time.current, revocation_reason: nil)
      expect(grant).not_to be_valid
      expect(grant.errors[:revocation_reason]).to be_present

      grant.reload
      grant.update!(status: "revoked", revoked_by_user: admin_a, revoked_at: Time.current, revocation_reason: "Done")
      expect { ActiveRecord::Base.transaction(requires_new: true) { grant.update_columns(status: "active", revoked_at: nil, revoked_by_user_id: nil, revocation_reason: nil) } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be modified or reactivated/)

      { grant_id: grant.id, entry_id: entry.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingTimeOnlyGrant.where(id: ids[:grant_id])).to be_empty
      expect(TimekeepingTimeOnlyEntry.where(id: ids[:entry_id])).to be_empty
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingTimeOnlyEntry.insert!(
            { company_id: company_a.id, grant_id: ids[:grant_id], user_id: contributor.id, work_date: Date.new(2026, 12, 7),
              minutes: 15, description: "Cross tenant", action_key: "rls-2", request_fingerprint: "b" * 64, submitted_at: Time.current }
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingTimeOnlyGrant.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_time_only_grants/)
    expect { TimekeepingTimeOnlyEntry.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_time_only_entries/)
  end
end
