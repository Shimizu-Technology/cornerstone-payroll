# frozen_string_literal: true

require "rails_helper"

RSpec.describe FulfillmentSteps::Canceller do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Operator") }
  let(:period) { create(:pay_period, :committed, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let(:proof) do
    create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false,
      scan_status: "clean")
  end

  def steps
    PayPeriodFulfillmentStep.where(pay_period_id: period.id).ordered
  end

  before do
    create(:payroll_item, employee: employee, pay_period: period, net_pay: 0)
    activation = CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current,
      turned_on_by: actor)
    FulfillmentSteps::Generator.generate!(pay_period: period, company: company,
      activations: { ModuleSwitch::FIRM_OPS_KEY => activation }, actor: actor)
    steps.find_by!(step_key: "prep_tax_checks").update!(status: "done", completed_at: Time.current, completed_by: actor,
      proof_document: proof, proof_note: "Prepared checks filed")
    steps.find_by!(step_key: "drop_tax_checks").update!(status: "blocked", blocker_reason: "Waiting on signature")
    # payroll.firm_ops is turned off before the rollback.
    activation.update!(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Paused")
    expect(ModuleSwitch.on?(company, ModuleSwitch::FIRM_OPS_KEY)).to be(false)
  end

  { false => :void, true => :reopen_unpaid }.each do |reopen, reason|
    it "cancels unfinished steps on #{reason} while payroll.firm_ops is off and keeps done steps and their proof" do
      AdminOverrideService.rollback_payroll!(pay_period: period, actor: actor, verified: true, impersonated: false,
        reason: "Review the synthetic payroll records", confirmation: AdminOverrideService.payroll_confirmation(period),
        unpaid_acknowledgement: true, reopen: reopen)

      expect(period.reload).to be_voided
      expect(steps.pluck(:step_key, :status)).to eq([
        %w[prep_tax_checks done], %w[drop_tax_checks cancelled],
        %w[prep_payroll_checks not_applicable], %w[deliver_payroll_checks not_applicable]
      ])
      expect(steps.first).to have_attributes(proof_document_id: proof.id, proof_note: "Prepared checks filed", completed_by_id: actor.id)
      cancelled = PayPeriodFulfillmentStepEvent.where(event_type: "cancelled", pay_period_fulfillment_step_id: steps.select(:id))
      expect(cancelled.pluck(:from_status, :to_status, :note, :actor_id))
        .to eq([ [ "blocked", "cancelled", described_class::REASONS.fetch(reason), actor.id ] ])
      audit = AuditLog.find_by!(action: "pay_period_fulfillment_steps#cancelled", record_id: period.id)
      expect(audit.metadata).to include("step_keys" => %w[drop_tax_checks], "reason" => reason.to_s)
      expect { proof.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
    end
  end

  it "is a no-op once nothing is open" do
    described_class.cancel_open!(pay_period: period, reason: :void, actor: actor)

    expect(described_class.cancel_open!(pay_period: period, reason: :void, actor: actor)).to eq([])
    expect(steps.find_by!(step_key: "drop_tax_checks").lock_version).to eq(2)
  end
end
