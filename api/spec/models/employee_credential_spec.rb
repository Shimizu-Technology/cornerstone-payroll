# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeCredential do
  let(:today) { PayrollBusinessClock.today }
  let(:company) { create(:company, name: "Lineage Test Co") }
  let(:other_company) { create(:company, name: "Other Tenant Co") }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:other_actor) { create(:user, company: other_company, role: "org_admin") }
  let(:employee) { create(:employee, company: company) }
  let(:other_employee) { create(:employee, company: company) }
  let(:other_company_employee) { create(:employee, company: other_company) }
  let!(:checklists_switch) { ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil) }
  let!(:cred_switch) do
    ModuleSwitch.turn_on!(company, "hr.credentials", actor: actor, expected_id: nil,
      checks: { "credential_type" => "Health cert" })
  end
  let!(:cred_type) do
    EmployeeCredentials::Manager.create_type!(company: company, actor: actor, attrs: { name: "DPHSS Health Certificate" })
  end

  let!(:other_employee_termination) do
    EmployeeStatusTransitionService.terminate!(
      employee: other_employee, actor: actor,
      attributes: { effective_date: today - 4, reason_category: "voluntary" }
    )
  end

  let!(:other_company_termination) do
    EmployeeStatusTransitionService.terminate!(
      employee: other_company_employee, actor: other_actor,
      attributes: { effective_date: today - 4, reason_category: "voluntary" }
    )
  end

  let!(:own_termination) do
    EmployeeStatusTransitionService.terminate!(
      employee: employee, actor: actor,
      attributes: { effective_date: today - 4, reason_category: "voluntary" }
    )
  end

  let!(:own_reactivation) do
    EmployeeStatusTransitionService.reactivate!(
      employee: employee.reload, actor: actor,
      attributes: { effective_date: today - 2 }
    )
  end

  let!(:own_deactivation) do
    EmployeeStatusTransitionService.deactivate!(
      employee: employee.reload, actor: actor,
      attributes: { effective_date: today - 1, reason_category: "leave_of_absence" }
    )
  end

  def build_credential(prior_termination_event_id:)
    described_class.new(
      company: company,
      employee: employee,
      company_credential_type: cred_type,
      module_switch: cred_switch,
      issued_on: today - 10,
      recorded_by: actor,
      state: "inactive",
      state_reason: "Lineage test",
      prior_termination_event_id: prior_termination_event_id
    )
  end

  def bypass_insert!(prior_termination_event_id:)
    ApplicationRecord.transaction(requires_new: true) do
      described_class.insert!({
        company_id: company.id,
        employee_id: employee.id,
        company_credential_type_id: cred_type.id,
        module_switch_id: cred_switch.id,
        issued_on: today - 10,
        recorded_by_id: actor.id,
        state: "inactive",
        state_reason: "DB guard test",
        prior_termination_event_id: prior_termination_event_id,
        created_at: Time.current,
        updated_at: Time.current
      })
    end
  end

  describe "prior_termination_event lineage guards" do
    it "accepts a termination event belonging to the same employee and company" do
      credential = build_credential(prior_termination_event_id: own_termination.id)
      expect(credential).to be_valid
      expect { credential.save! }.not_to raise_error
    end

    it "refuses another employee's termination event at both model and DB level" do
      credential = build_credential(prior_termination_event_id: other_employee_termination.id)
      expect(credential).not_to be_valid
      expect(credential.errors[:prior_termination_event]).to include("must belong to the same employee and company")

      expect { bypass_insert!(prior_termination_event_id: other_employee_termination.id) }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_employee_credentials_prior_termination_event/)
    end

    it "refuses another company's termination event at both model and DB level" do
      credential = build_credential(prior_termination_event_id: other_company_termination.id)
      expect(credential).not_to be_valid
      expect(credential.errors[:prior_termination_event]).to include("must belong to the same employee and company")

      TenantScope.with_company(company.id) do
        scoped = build_credential(prior_termination_event_id: other_company_termination.id)
        expect(scoped).not_to be_valid
        expect(scoped.errors[:prior_termination_event]).to be_present
      end

      expect { bypass_insert!(prior_termination_event_id: other_company_termination.id) }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_employee_credentials_prior_termination_event/)
    end

    it "refuses a reactivation event at both model and DB level" do
      credential = build_credential(prior_termination_event_id: own_reactivation.id)
      expect(credential).not_to be_valid
      expect(credential.errors[:prior_termination_event]).to include("must be a termination event")

      expect { bypass_insert!(prior_termination_event_id: own_reactivation.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /Credential prior termination event must be a termination event/)
    end

    it "refuses a deactivation event at both model and DB level" do
      credential = build_credential(prior_termination_event_id: own_deactivation.id)
      expect(credential).not_to be_valid
      expect(credential.errors[:prior_termination_event]).to include("must be a termination event")

      expect { bypass_insert!(prior_termination_event_id: own_deactivation.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /Credential prior termination event must be a termination event/)
    end
  end
end
