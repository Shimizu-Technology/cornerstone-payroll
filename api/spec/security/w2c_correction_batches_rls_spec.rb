# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W-2c correction batches RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: organization, name: "W2c RLS Co A") }
  let!(:company_b) { create(:company, organization: organization, name: "W2c RLS Co B") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company_a) }
  let!(:employee_a) { TenantScope.with_company(company_a.id) { create(:employee, company: company_a) } }
  let!(:employee_b) { TenantScope.with_company(company_b.id) { create(:employee, company: company_b) } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def seed_batch(company, employee)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: nil)
      service = W2c::BatchService.new(actor: admin)
      batch = service.create!(company: company, attributes: { tax_year: 2025, target_agencies: %w[ssa drt], reason_summary: "RLS check" })
      item = service.upsert_item!(batch: batch, attributes: {
        employee_id: employee.id, before_ssn: "123456789", before_values: w2c_values,
        after_values: w2c_values("social_security_wages" => "50100.00"), lock_version: batch.reload.lock_version
      })
      { batch_id: batch.id, item_id: item.id }
    end
  end

  it "registers both tables as direct-protected RLS tables" do
    %w[w2c_correction_batches w2c_correction_items].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates batches and items across tenants under payroll_app and allows authorized system reads" do
    records_a = seed_batch(company_a, employee_a)
    records_b = seed_batch(company_b, employee_b)

    TenantScope.with_company(company_a.id) do
      expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
      expect(connection.select_value("SELECT rolbypassrls FROM pg_roles WHERE rolname = current_user")).to be(false)
      expect(W2cCorrectionBatch.where(id: [ records_a[:batch_id], records_b[:batch_id] ]).pluck(:id)).to eq([ records_a[:batch_id] ])
      expect(W2cCorrectionItem.where(id: [ records_a[:item_id], records_b[:item_id] ]).pluck(:id)).to eq([ records_a[:item_id] ])
      expect(W2cCorrectionItem.find(records_a[:item_id]).before_ssn).to eq("123456789")

      # Composite tenant FKs refuse a cross-company employee even through raw SQL.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            "INSERT INTO w2c_correction_items (company_id, w2c_correction_batch_id, employee_id, created_at, updated_at) VALUES (?, ?, ?, NOW(), NOW())",
            company_a.id, records_a[:batch_id], employee_b.id
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w2c_items_employee_tenant/)

      # RLS refuses writing a row for another tenant.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            "INSERT INTO w2c_correction_batches (company_id, tax_year, sequence_number, created_at, updated_at) VALUES (?, 2025, 9, NOW(), NOW())",
            company_b.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.with_company(company_b.id) do
      expect(W2cCorrectionBatch.where(id: records_a[:batch_id])).to be_empty
      expect(W2cCorrectionItem.where(id: records_a[:item_id])).to be_empty
    end

    expect { W2cCorrectionBatch.limit(1).load }.to raise_error(TenantScope::MissingContextError, /w2c_correction_batches/)
    expect { W2cCorrectionItem.limit(1).load }.to raise_error(TenantScope::MissingContextError, /w2c_correction_items/)

    TenantScope.as_system(reason: "Authorized W-2c encryption readiness read") do
      expect(connection.select_value("SELECT current_setting('app.rls_mode', true)")).to eq("system")
      ids = W2cCorrectionBatch.where(id: [ records_a[:batch_id], records_b[:batch_id] ]).pluck(:id)
      expect(ids).to contain_exactly(records_a[:batch_id], records_b[:batch_id])
      expect(W2cCorrectionItem.where(id: [ records_a[:item_id], records_b[:item_id] ]).count).to eq(2)
    end
    expect(EncryptedDataReadiness.verify!).to be(true)
  end
end
