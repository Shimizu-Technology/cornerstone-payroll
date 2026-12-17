# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261218090000_create_certified_payroll_ot_agreements")

RSpec.describe CreateCertifiedPayrollOtAgreements do
  let(:table) { "certified_payroll_ot_agreements" }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the table and its tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        expect(connection.table_exists?(table)).to be(false)
        expect(connection.column_exists?(:payroll_item_certified_lines, :ot_agreement_id)).to be(false)
        migrate(:up)
        expect(connection.column_exists?(:payroll_item_certified_lines, :ot_agreement_id)).to be(true)
        expect(connection.column_exists?(:payroll_item_certified_lines, :ot_agreement_facts)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  describe "what the database refuses" do
    let(:company) { create(:company) }
    let(:employee) { create(:employee, company: company) }
    let(:user) { create(:user, company: company) }

    def agreement(**overrides)
      { company_id: company.id, employee_id: employee.id, agreed_on: Date.new(2026, 1, 1), effective_on: Date.new(2026, 1, 4),
        document_storage_key: "synthetic/agreement.pdf", recorded_by_user_id: user.id, created_at: Time.current, updated_at: Time.current }.merge(overrides)
    end

    def refused(error, **overrides)
      expect { ApplicationRecord.transaction(requires_new: true) { CertifiedPayrollOtAgreement.insert!(agreement(**overrides)) } }.to raise_error(error)
    end

    it "accepts an advance agreement and refuses late, backwards, undocumented or cross-company rows" do
      expect { CertifiedPayrollOtAgreement.insert!(agreement) }.to change(CertifiedPayrollOtAgreement, :count).by(1)
      refused(ActiveRecord::StatementInvalid, agreed_on: Date.new(2026, 1, 5))
      refused(ActiveRecord::StatementInvalid, agreed_on: Date.new(2026, 1, 4))
      refused(ActiveRecord::StatementInvalid, ends_on: Date.new(2026, 1, 3))
      refused(ActiveRecord::StatementInvalid, document_storage_key: "  ")
      refused(ActiveRecord::InvalidForeignKey, company_id: create(:company).id)
    end

    it "refuses to roll back while agreements exist" do
      CertifiedPayrollOtAgreement.insert!(agreement)
      expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration)
    end
  end
end
