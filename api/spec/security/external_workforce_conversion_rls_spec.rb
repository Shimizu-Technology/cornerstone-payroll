# frozen_string_literal: true

require "rails_helper"

RSpec.describe "External workforce conversion RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ExternalWorkforceConversionHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { aire_demo_company(name: "Conversion RLS A") }
  let!(:company_b) { aire_demo_company(name: "Conversion RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, first_name: "Ana", last_name: "Cruz") } }
  let(:tables) { %w[external_workforce_conversion_runs external_workforce_conversion_items external_workforce_conversion_links] }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers every conversion table as direct-protected" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates runs, items and links by company for the runtime role and refuses a cross-tenant write" do
    records = [ bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
                bundle_record("time_category", aire_category(1, name: "Front desk")),
                bundle_record("worker_time_category", aire_worker_category(21, user_id: 11, time_category_id: 1)) ]
    ids = TenantScope.with_company(company_a.id) do
      enable_phone_clock_for!(company_a, admin_a)
      snapshot = import_history!(company_a, admin_a, records)
      match_worker!(company_a, admin_a, 11, employee_a)
      convert_snapshot!(company_a, admin_a, snapshot)
      { snapshot: snapshot.id, run: ExternalWorkforceConversionRun.sole.id, item: ExternalWorkforceConversionItem.find_by!(record_type: "time_category").id,
        link: ExternalWorkforceConversionLink.sole.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(ExternalWorkforceConversionRun.where(id: ids[:run])).to be_empty
      expect(ExternalWorkforceConversionItem.where(id: ids[:item])).to be_empty
      expect(ExternalWorkforceConversionLink.where(id: ids[:link])).to be_empty
      expect(ExternalWorkforceConversionItem.where(id: ids[:item]).update_all(reason: "tamper")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceConversionRun.new(company_id: company_a.id, source_system: "aire", snapshot_id: ids[:snapshot], started_by_user_id: admin_a.id,
            last_attempt_by_user_id: admin_a.id, started_at: Time.current, last_attempt_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security|foreign key/)
    end

    expect { ExternalWorkforceConversionRun.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_conversion_runs/)
    expect { ExternalWorkforceConversionItem.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_conversion_items/)
    expect { ExternalWorkforceConversionLink.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_conversion_links/)
  end
end
