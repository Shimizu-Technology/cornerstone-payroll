# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Fulfillment step tables RLS isolation, append-only history and proof retention", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: organization, name: "Fulfillment RLS Co A") }
  let!(:company_b) { create(:company, organization: organization, name: "Fulfillment RLS Co B") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def seed_company(company)
    TenantScope.with_company(company.id) do
      period = create(:pay_period, :committed, company: company, committed_at: Time.current)
      default = CompanyFulfillmentStepDefault.create!(company: company, step_key: "drop_tax_checks", enabled: true,
        due_offset_days_from_payday: 1, proof_required: true)
      proof = create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false,
        scan_status: "clean")
      step = PayPeriodFulfillmentStep.create!(company: company, pay_period: period, step_key: "prep_tax_checks", position: 1,
        status: "done", proof_document: proof, completed_at: Time.current, completed_by: admin)
      event = PayPeriodFulfillmentStepEvent.create!(company: company, pay_period_fulfillment_step: step, actor: admin,
        event_type: "proof_attached", client_document: proof, occurred_at: Time.current)
      { default: default.id, step: step.id, event: event.id, proof: proof.id, period: period.id }
    end
  end

  it "registers all three tables as direct company-protected in RlsTables" do
    %w[company_fulfillment_step_defaults pay_period_fulfillment_steps pay_period_fulfillment_step_events].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
      expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include(table)
    end
  end

  it "isolates every table by company under payroll_app and allows authorized system reads" do
    a = seed_company(company_a)
    b = seed_company(company_b)
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

    { a => company_a, b => company_b }.each do |ids, company|
      TenantScope.with_company(company.id) do
        expect(CompanyFulfillmentStepDefault.pluck(:id)).to eq([ ids[:default] ])
        expect(PayPeriodFulfillmentStep.pluck(:id)).to eq([ ids[:step] ])
        expect(PayPeriodFulfillmentStepEvent.pluck(:id)).to eq([ ids[:event] ])
      end
    end

    TenantScope.with_company(company_a.id) do
      expect(connection.select_value("SELECT count(*) FROM pay_period_fulfillment_steps WHERE id = #{b[:step]}")).to eq(0)
      # A row pointing at another company's pay run or proof cannot be written.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO pay_period_fulfillment_steps (company_id, pay_period_id, step_key, position, status, proof_required, created_at, updated_at)
            VALUES (#{company_b.id}, #{b[:period]}, 'drop_tax_checks', 2, 'not_started', false, now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO pay_period_fulfillment_steps (company_id, pay_period_id, step_key, position, status, proof_required, proof_document_id, created_at, updated_at)
            VALUES (#{company_a.id}, #{a[:period]}, 'drop_tax_checks', 2, 'not_started', false, #{b[:proof]}, now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid)
    end

    TenantScope.as_system(reason: "Verify authorized system-scope read across tenants") do
      expect(PayPeriodFulfillmentStep.where(id: [ a[:step], b[:step] ]).count).to eq(2)
      expect(PayPeriodFulfillmentStepEvent.where(id: [ a[:event], b[:event] ]).count).to eq(2)
      expect(CompanyFulfillmentStepDefault.where(id: [ a[:default], b[:default] ]).count).to eq(2)
    end
  end

  it "refuses UPDATE, DELETE and TRUNCATE on step events in SQL and in the model" do
    a = seed_company(company_a)

    TenantScope.with_company(company_a.id) do
      %W[
        UPDATE\ pay_period_fulfillment_step_events\ SET\ note\ =\ 'edited'\ WHERE\ id\ =\ #{a[:event]}
        DELETE\ FROM\ pay_period_fulfillment_step_events\ WHERE\ id\ =\ #{a[:event]}
      ].each do |sql|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) }
        end.to raise_error(ActiveRecord::StatementInvalid, /pay_period_fulfillment_step_events are append-only/)
      end

      # The runtime role is refused by privilege or by the trigger; the
      # migration spec covers the trigger as the table owner.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("TRUNCATE pay_period_fulfillment_step_events CASCADE") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only|permission denied/)
      expect(PayPeriodFulfillmentStepEvent.where(id: a[:event]).count).to eq(1)

      event = PayPeriodFulfillmentStepEvent.find(a[:event])
      expect { event.update!(note: "edited") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect { event.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end

  it "keeps step proof and every proof in step history from deletion or archival" do
    a = seed_company(company_a)

    TenantScope.with_company(company_a.id) do
      proof = ClientDocument.find(a[:proof])
      expect(proof.hard_retained_evidence?).to be(true)
      expect { proof.archive_or_destroy!(actor: admin) }.to raise_error(ClientDocument::RetainedEvidenceError)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM client_documents WHERE id = #{proof.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE client_documents SET archived_at = now() WHERE id = #{proof.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)

      # Replacing the proof on the step leaves the event's reference, which still protects the file.
      PayPeriodFulfillmentStep.find(a[:step]).update!(proof_document: nil, proof_note: "Receipt held in the office")
      expect(proof.reload.hard_retained_evidence?).to be(true)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM client_documents WHERE id = #{proof.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)

      unlinked = create(:client_document, company: company_a, uploaded_by: admin, visible_to_client: false, scan_status: "clean")
      expect(unlinked.hard_retained_evidence?).to be(false)
    end
  end
end
