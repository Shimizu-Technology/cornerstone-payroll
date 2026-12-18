# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Saved payees and payment templates RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company, name: "Payee RLS A") }
  let!(:company_b) { create(:company, name: "Payee RLS B") }
  let!(:payee_a) { TenantScope.with_company(company_a.id) { CheckPayee.create!(company: company_a, name: "Treasurer of Guam") } }
  let!(:template_a) do
    TenantScope.with_company(company_a.id) do
      CheckPaymentTemplate.create!(company: company_a, check_payee: payee_a, name: "GRT monthly", check_type: "grt",
        payment_period_type: "month", memo_pattern: "{Month} {Year} GRT")
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def refused_by_rls
    expect { ActiveRecord::Base.transaction(requires_new: true) { yield } }
      .to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end

  it "registers both tables as direct-protected and enforces them" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("check_payees", "check_payment_templates")
    status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
    %w[check_payees check_payment_templates].each do |table|
      expect(status.fetch(table)).to include("policy" => true, "enabled" => true, "forced" => true)
    end
  end

  it "lets the owning company read and write its own rows as the runtime role" do
    TenantScope.with_company(company_a.id) do
      expect(CheckPayee.where(id: payee_a.id).pluck(:name)).to eq([ "Treasurer of Guam" ])
      expect(CheckPaymentTemplate.find(template_a.id).prefill(tax_year: 2026, tax_month: 11)).to include(memo: "November 2026 GRT")
      payee = CheckPayee.create!(company: company_a, name: "Guam Department of Labor")
      CheckPaymentTemplate.create!(company: company_a, check_payee: payee, name: "SWICA", check_type: "swica", payment_period_type: "quarter")
      expect(CheckPayee.where(id: payee_a.id).update_all(name: "Treasurer of Guam (DRT)")).to eq(1)
    end
  end

  it "hides company A's saved payees and templates from company B and refuses writes into company A" do
    TenantScope.with_company(company_b.id) do
      expect(CheckPayee.where(id: payee_a.id)).to be_empty
      expect(CheckPaymentTemplate.where(id: template_a.id)).to be_empty
      expect(CheckPayee.count).to eq(0)
      expect(CheckPaymentTemplate.count).to eq(0)

      expect(CheckPayee.where(id: payee_a.id).update_all(name: "Taken over")).to eq(0)
      expect(CheckPaymentTemplate.where(id: template_a.id).update_all(memo_pattern: "{Year}")).to eq(0)
      expect(CheckPaymentTemplate.where(id: template_a.id).delete_all).to eq(0)
      expect(CheckPayee.where(id: payee_a.id).delete_all).to eq(0)

      refused_by_rls { CheckPayee.insert_all!([ { company_id: company_a.id, name: "Injected", active: true, created_at: Time.current, updated_at: Time.current } ]) }
      refused_by_rls do
        CheckPaymentTemplate.insert_all!([ { company_id: company_a.id, check_payee_id: payee_a.id, name: "Injected", check_type: "grt",
          payment_period_type: "none", active: true, created_at: Time.current, updated_at: Time.current } ])
      end
      # Moving its own row into company A is refused too.
      own = CheckPayee.create!(company: company_b, name: "Own payee")
      refused_by_rls { CheckPayee.where(id: own.id).update_all(company_id: company_a.id) }
      # So is moving its own template there with a matching company A payee:
      # the composite foreign key would accept the pair, so RLS must refuse.
      own_template = CheckPaymentTemplate.create!(company: company_b, check_payee: own, name: "Own template", check_type: "vendor")
      refused_by_rls do
        CheckPaymentTemplate.where(id: own_template.id).update_all(company_id: company_a.id, check_payee_id: payee_a.id)
      end
      expect(CheckPaymentTemplate.find(own_template.id)).to have_attributes(company_id: company_b.id, check_payee_id: own.id)
    end

    TenantScope.with_company(company_a.id) do
      expect(CheckPayee.find(payee_a.id).name).to eq("Treasurer of Guam")
      expect(CheckPaymentTemplate.find(template_a.id).memo_pattern).to eq("{Month} {Year} GRT")
    end
  end

  it "refuses unscoped reads" do
    expect { CheckPayee.limit(1).load }.to raise_error(TenantScope::MissingContextError, /check_payees/)
    expect { CheckPaymentTemplate.limit(1).load }.to raise_error(TenantScope::MissingContextError, /check_payment_templates/)
  end

  it "seeds saved payees for one company only" do
    TenantScope.with_company(company_b.id) do
      2.times { NonEmployeeCheck.create!(company: company_b, payable_to: "Guam Power Authority", amount: 10, check_type: "vendor") }
    end
    TenantScope.with_company(company_a.id) do
      2.times { NonEmployeeCheck.create!(company: company_a, payable_to: "Island Supply", amount: 10, check_type: "vendor") }
      expect(CheckPayees::Seeder.new(company: company_a).call(apply: true).except(:candidates)).to eq(created: [ "Island Supply" ], existing: [], invalid: [])
      expect(CheckPayee.pluck(:name)).to contain_exactly("Treasurer of Guam", "Island Supply")
    end
    TenantScope.with_company(company_b.id) do
      expect(CheckPayee.pluck(:name)).to be_empty
    end
  end
end
