# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 2: onboarding_form_requests is company-scoped (spec v5
# §10.3). Policy, ENABLE/FORCE, same-company keys, and cross-company reads and
# writes refused under the runtime role.
RSpec.describe "onboarding_form_requests RLS", :rls do
  include EnforcedRlsHelpers
  include W9SpecHelpers
  include OnboardingSlice2Helpers

  let(:connection) { ActiveRecord::Base.connection }

  before { stub_w9_fingerprint_key! }

  def seed_request(company, suffix)
    admin = create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "s2_rls_#{suffix}")
    TenantScope.with_company(company.id) { slice2_gates_on!(company, admin) }
    employee = slice2_intake!(company, admin, email: "intake-#{suffix}@example.test")
    TenantScope.with_company(company.id) do
      create_approved_w9_ceremony! unless W9CeremonyVersion.where(status: "approved").exists?
      W9InviteService.create!(company: company, employee: employee, actor: admin,
        recipient_email: employee.email, email_binding_confirmed: true)
      [ employee, admin, OnboardingFormRequest.find_by!(employee_id: employee.id) ]
    end
  end

  it "is in the RLS inventory with ENABLE/FORCE parity and the company policy" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("onboarding_form_requests")
    flags = lambda do |table|
      connection.select_one(<<~SQL)
        SELECT relrowsecurity, relforcerowsecurity FROM pg_class WHERE oid = 'public.#{table}'::regclass
      SQL
    end
    # ENABLE/FORCE parity with the other company tables (the migration
    # follows non_employee_checks, as earlier company-table migrations do).
    expect(flags.call("onboarding_form_requests")).to eq(flags.call("non_employee_checks"))
    policies = connection.select_values("SELECT polname FROM pg_policy WHERE polrelid = 'public.onboarding_form_requests'::regclass")
    expect(policies).not_to be_empty
  end

  it "isolates requests across companies under the runtime role" do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    employee_a, admin_a, request_a = seed_request(create(:company), "a")
    employee_b, _admin_b, request_b = seed_request(create(:company), "b")
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    expect { OnboardingFormRequest.limit(1).load }.to raise_error(TenantScope::MissingContextError, /onboarding_form_requests/)

    TenantScope.with_company(employee_a.company_id) do
      expect(OnboardingFormRequest.ids).to eq([ request_a.id ])
      expect(OnboardingFormRequest.find_by(id: request_b.id)).to be_nil
      expect(OnboardingFormRequest.where(id: request_b.id).update_all(status: "cancelled")).to eq(0)

      expect do
        OnboardingFormRequest.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO onboarding_form_requests
              (company_id, employee_id, form_kind, channel, requested_by_id, requested_at, request_key, status, created_at, updated_at)
            VALUES (#{employee_b.company_id}, #{employee_b.id}, 'w9', 'paper', #{admin_a.id}, now(), 'cross-company-key', 'open', now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security|violates/)

      # Same-company composite key: company A's row can't point at B's worker.
      expect do
        OnboardingFormRequest.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO onboarding_form_requests
              (company_id, employee_id, form_kind, channel, requested_by_id, requested_at, request_key, status, created_at, updated_at)
            VALUES (#{employee_a.company_id}, #{employee_b.id}, 'w4', 'paper', #{admin_a.id}, now(), 'mixed-company-key', 'open', now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /foreign key|violates/)
    end
  end

  it "allows one open request per worker and form" do
    employee, admin, request = seed_request(create(:company), "c")
    TenantScope.with_company(employee.company_id) do
      duplicate = OnboardingFormRequest.new(company_id: employee.company_id, employee: employee, form_kind: "w9",
        channel: "paper", requested_by: admin, requested_at: Time.current, request_key: "second-open-key")
      expect { duplicate.save! }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(request.reload.status).to eq("open")
    end
  end
end
