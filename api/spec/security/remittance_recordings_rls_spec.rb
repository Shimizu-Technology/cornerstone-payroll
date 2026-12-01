# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Remittance recording tenant isolation", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def create_evidence(company)
    TenantScope.with_company(company.id) do
      actor = create(:user, company:)
      period = create(:pay_period, :committed, company:)
      check = create(:non_employee_check, company:)
      activation = ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor:, expected_id: nil,
        checks: { "payer" => "Fixture" })
      settlement = RemittanceSettlement.create!(company:, module_switch: activation, recorded_by: actor,
        authority: "Example Agency", payer: "client", payer_name: "Example Client", amount: 100,
        settled_on: period.pay_date, method: "other", reference: "SYNTHETIC",
        evidence_kind: "reference_only", idempotency_key: "same-key",
        intended_allocation: [ { pay_period_id: period.id, category: "garnishment", amount: "100.00" } ])
      application = settlement.applications.create!(company:, non_employee_check: check, amount: 100)
      attestation = RemittanceSettlements::AttestWageDelivery.call(company:, actor:, pay_period_id: period.id,
        delivered_on: "2026-08-20", basis: "signed_receipts")
      [ settlement, application, attestation ]
    end
  end

  it "isolates unscoped reads and writes on every new table with the runtime role" do
    company = create(:company)
    another = create(:company)
    own = create_evidence(company)
    foreign = create_evidence(another)
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(company.id) do
      own.zip(foreign).each do |visible, hidden|
        expect(visible.class.pluck(:id)).to eq([ visible.id ])
        expect(hidden.class.where(id: hidden.id).update_all(updated_at: Time.current)).to eq(0)
      end
      foreign.each do |row|
        expect do
          row.class.transaction(requires_new: true) do
            attributes = row.attributes.except("id")
            attributes["idempotency_key"] = "new-key" if row.is_a?(RemittanceSettlement)
            row.class.insert_all!([ attributes ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      end
    end
  end

  it "rejects parent IDs from a different tenant even from a system transaction" do
    company = create(:company)
    other = create(:company)
    settlement, application, = create_evidence(company)
    foreign_settlement, foreign_application, = create_evidence(other)

    TenantScope.as_system(reason: "Verify remittance foreign keys") do
      [
        { settlement_id: foreign_settlement.id, non_employee_check_id: application.non_employee_check_id },
        { settlement_id: settlement.id, non_employee_check_id: foreign_application.non_employee_check_id }
      ].each do |links|
        expect do
          RemittanceSettlementApplication.transaction(requires_new: true) do
            RemittanceSettlementApplication.insert_all!([ links.merge(company_id: company.id, amount: 100) ])
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey)
      end
    end
  end
end
