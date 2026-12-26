# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a PR B. Runs inside one
# transaction that is rolled back.
RSpec.describe AddCertifiedPayrollRetentionSharedGuards, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:triggers) do
    %w[payroll_item_certified_lines_retention_lock payroll_item_certified_lines_retention_no_truncate
      employees_certified_retention employees_certified_retention_fields]
  end

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{described_class::ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
  end

  def installed
    connection.select_values("SELECT tgname FROM pg_trigger WHERE NOT tgisinternal AND tgname IN (#{triggers.map { |name| connection.quote(name) }.join(', ')})")
  end

  it "rolls back to PR A's lock and comes back with the line and employee guards" do
    rolled_back do
      migration.down
      expect(installed).to be_empty
      expect(connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'enforce_certified_payroll_retention'")).not_to include("WHEN 'payroll_item_certified_lines'")
      expect(connection.select_value("SELECT to_regproc('protect_certified_retained_employees')")).to be_nil
      expect(connection.select_value("SELECT to_regproc('certified_payroll_employee_hold')")).to be_nil
      expect(connection.select_value("SELECT to_regproc('certified_payroll_ssn_blank')")).to be_nil

      migration.up
      expect(installed).to match_array(triggers)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "touches only the line table and employees on the way up, and locks pay_periods on the way down" do
    up_sql = CertifiedPayrollRetentionGuards.line_schema_sql("public") + CertifiedPayrollRetentionGuards.employee_schema_sql("public")
    expect(up_sql.scan(/CREATE TRIGGER \w+\s.*?\bON\s+(\w+)/m).flatten.uniq).to match_array(%w[payroll_item_certified_lines employees])
    expect(up_sql.scan(/DROP TRIGGER IF EXISTS \w+ ON (\w+)/).flatten.uniq).to match_array(%w[payroll_item_certified_lines employees])
    expect(described_class::ROLLBACK_LOCK_ORDER).to include(:pay_periods)
  end

  it "refuses to roll back while frozen lines on a committed payroll exist, even with no report" do
    rolled_back do
      setup = certified_setup!
      company, admin = setup.fetch(:company), setup.fetch(:admin)
      open_certified_switch!(company, admin)
      j2 = j2_setup!(company, admin)
      worker = joaquin!(company)
      run = weekly_run!(company)
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      certified_calculate!(run, worker)
      run.update_columns(status: "committed", committed_at: Time.current)
      expect(CertifiedPayrollReport.where(company_id: company.id)).to be_empty

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /frozen certified lines under the retention lock exist.*roll forward/m)
    end
  end

  it "refuses to roll back while a report under the lock exists" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      raw_certified_report!(company: company, project: project, actor: actor)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /under the retention lock exist.*roll forward/m)
    end
  end
end
