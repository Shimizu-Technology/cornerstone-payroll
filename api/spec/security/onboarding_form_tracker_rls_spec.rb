# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Forms tracker tables RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include EmployeeLinkHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Forms RLS A") }
  let!(:company_b) { create(:company, name: "Forms RLS B") }
  let!(:staff) { create(:user, company: company_a, role: :admin) }
  let!(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, email: "forms.rls@example.test") } }
  let!(:imported) do
    TenantScope.as_system(reason: "Fixture") do
      create(:employee, company: company_a, email: "forms.imported@example.test").tap do |worker|
        EmployeeW4Election.create!(EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
          company: company_a, employee: worker, effective_on: Date.new(2026, 1, 1), source: "legacy_profile",
          reason: "Synthetic RLS fixture"))
      end
    end
  end
  let(:tables) { %w[onboarding_form_settings onboarding_form_batches onboarding_form_sends employee_form_searches] }

  before do
    TenantScope.as_system(reason: "Fixture") { enable_employee_app!(company_a) }
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers the four tables as direct-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(*tables)
  end

  it "runs the tracker, a batch, a search and the setting as the runtime role, and hides them from another company" do
    batch = TenantScope.with_company(company_a.id) do
      OnboardingForms::Settings.update!(company: company_a, actor: staff, redo_all: true)
      OnboardingForms::PaperSearch.record!(employee: imported, actor: staff, form_kind: "w4", reason: "Looked in the binder")
      batch, = OnboardingForms::Batch.start!(company: company_a, actor: staff, employee_ids: [ employee.id ],
        request_key: SecureRandom.uuid)
      OnboardingForms::Batch.process!(batch)
      expect(batch.reload.status).to eq("finished")
      expect(OnboardingForms::Tracker.new(company_a).row_for(imported.id).status).to eq("missing_no_paper_found")
      batch
    end

    TenantScope.with_company(company_b.id) do
      expect(OnboardingFormBatch.where(id: batch.id)).to be_empty
      expect(OnboardingFormSend.where(onboarding_form_batch_id: batch.id)).to be_empty
      expect(EmployeeFormSearch.where(employee_id: imported.id)).to be_empty
      expect(OnboardingFormSetting.where(company_id: company_a.id)).to be_empty
      expect(OnboardingFormBatch.where(id: batch.id).update_all(status: "cancelled")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          EmployeeFormSearch.insert_all!([ { company_id: company_a.id, employee_id: imported.id, form_kind: "w4", reason: "x",
            outcome: "not_found", recorded_by_id: staff.id, recorded_at: Time.current, created_at: Time.current } ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    [ OnboardingFormSetting, OnboardingFormBatch, OnboardingFormSend, EmployeeFormSearch ].each do |model|
      expect { model.limit(1).load }.to raise_error(TenantScope::MissingContextError, /#{model.table_name}/)
    end
  end
end
