# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261218150000_create_check_payees_and_payment_templates")

RSpec.describe CreateCheckPayeesAndPaymentTemplates do
  let(:tables) { %w[check_payees check_payment_templates] }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls both tables and their tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        migrate(:up)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each { |table| expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced) }
      end
    end
  end

  it "registers both tables as direct company-protected (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES)" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(*tables)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end

  describe "what the database refuses" do
    let(:company) { create(:company) }
    let(:other_company) { create(:company) }
    let!(:payee) { CheckPayee.create!(company: company, name: "Treasurer of Guam", default_check_type: "grt") }

    def refused(error)
      expect { ApplicationRecord.transaction(requires_new: true) { yield } }.to raise_error(error)
    end

    def insert_payee(**overrides)
      now = Time.current
      CheckPayee.insert_all!([ { company_id: company.id, name: "Sample Payee", active: true, created_at: now, updated_at: now }.merge(overrides) ])
    end

    def insert_template(**overrides)
      now = Time.current
      CheckPaymentTemplate.insert_all!([ { company_id: company.id, check_payee_id: payee.id, name: "GRT monthly", check_type: "grt",
        payment_period_type: "month", active: true, created_at: now, updated_at: now }.merge(overrides) ])
    end

    it "keeps one saved payee per name per company, ignoring case" do
      payee
      refused(ActiveRecord::RecordNotUnique) { insert_payee(name: "TREASURER OF GUAM") }
      insert_payee(name: "Treasurer of Guam", company_id: other_company.id)
    end

    it "refuses blank or untrimmed names, unknown types and an active flag that disagrees with deactivated_at" do
      refused(ActiveRecord::StatementInvalid) { insert_payee(name: " ") }
      # insert_all applies the model's normalization, so the untrimmed name goes in as SQL.
      refused(ActiveRecord::StatementInvalid) do
        ApplicationRecord.connection.execute("INSERT INTO check_payees (company_id, name, created_at, updated_at) " \
          "VALUES (#{company.id}, ' Padded ', now(), now())")
      end
      refused(ActiveRecord::StatementInvalid) { insert_payee(default_check_type: "payroll") }
      refused(ActiveRecord::StatementInvalid) { insert_payee(active: false) }
      refused(ActiveRecord::StatementInvalid) { insert_payee(deactivated_at: Time.current) }
      refused(ActiveRecord::StatementInvalid) { insert_template(payment_period_type: "pay_period") }
      refused(ActiveRecord::StatementInvalid) { insert_template(check_type: "paycheck") }
      refused(ActiveRecord::StatementInvalid) { insert_template(memo_pattern: "x" * 201) }
    end

    it "refuses a template that names another company's payee" do
      foreign = CheckPayee.create!(company: other_company, name: "Treasurer of Guam")
      refused(ActiveRecord::InvalidForeignKey) { insert_template(check_payee_id: foreign.id) }
      refused(ActiveRecord::InvalidForeignKey) { insert_template(company_id: other_company.id) }
      insert_template(company_id: other_company.id, check_payee_id: foreign.id)
    end

    it "refuses deleting a payee a template uses" do
      insert_template
      refused(ActiveRecord::InvalidForeignKey) { CheckPayee.where(id: payee.id).delete_all }
    end
  end
end
