# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a (PR B): the retention lock on
# the shared tables. Frozen certified lines on a committed payroll can't be
# deleted before their retention date, and an employee on a retained report
# can't be deleted or have their basic record cleared. Employees and
# paychecks with no certified lines behave exactly as before.
RSpec.describe "Certified payroll retention on shared tables (CP-1.8a PR B)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:project) { j2.fetch(:project) }

  before { open_certified_switch!(company, admin) }

  def sql(statement)
    ApplicationRecord.connection.execute(statement)
  end

  def refused(pattern, error: ActiveRecord::StatementInvalid, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(error, pattern)
  end

  def queries
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end

  # A committed certified paycheck for the worker on the J2 project, and its weekly report.
  def reported!
    certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ], [ "2026-06-09", 8, nil, nil ] ])
    item = certified_calculate!(run, worker)
    certified_approve!(run, admin)
    run.update_columns(status: "committed", committed_at: Time.current)
    raw_certified_report!(company: company, project: project, actor: admin, week: run.start_date, pay_period: run)
    item
  end

  # The CP-1.3a freeze refuses any change on a committed run first; set it aside inside this example's transaction.
  def without_line_freeze
    sql("ALTER TABLE payroll_item_certified_lines DISABLE TRIGGER payroll_item_certified_lines_freeze")
    yield
  ensure
    sql("ALTER TABLE payroll_item_certified_lines ENABLE TRIGGER payroll_item_certified_lines_freeze")
  end

  # A raw import that skipped the employee fields guard; set aside inside this example's transaction.
  def without_employee_fields_guard
    sql("ALTER TABLE employees DISABLE TRIGGER employees_certified_retention_fields")
    yield
  ensure
    sql("ALTER TABLE employees ENABLE TRIGGER employees_certified_retention_fields")
  end

  describe "frozen certified lines" do
    it "refuses DELETE of a line on a committed payroll before its date, and every TRUNCATE" do
      line = reported!.certified_lines.in_line_order.first
      refused(/certified_lines_frozen/) { sql("DELETE FROM payroll_item_certified_lines WHERE id = #{line.id}") }
      without_line_freeze do
        refused(/certified_retention_locked: this certified payroll line .* no prime contract completion date/) do
          sql("DELETE FROM payroll_item_certified_lines WHERE id = #{line.id}")
        end
        project.update_columns(prime_contract_completed_on: Date.new(2027, 3, 1))
        refused(/certified payroll line is a certified payroll record kept until 2032-06-19/) do
          sql("DELETE FROM payroll_item_certified_lines WHERE id = #{line.id}")
        end
      end
      refused(/can't be truncated|certified_retention_truncate/) { sql("TRUNCATE payroll_item_certified_lines") }
    end

    it "leaves lines on an open payroll to the calculator, as before" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
      item = certified_calculate!(run, worker)
      sql("DELETE FROM payroll_item_certified_lines WHERE payroll_item_id = #{item.id}")
      expect(PayrollItemCertifiedLine.where(payroll_item_id: item.id)).to be_empty
    end

    it "lets a line go once its date has passed (the freeze still applies)" do
      line = reported!.certified_lines.in_line_order.first
      run.update_columns(pay_date: Date.new(2001, 1, 19))
      project.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
      without_line_freeze { sql("DELETE FROM payroll_item_certified_lines WHERE id = #{line.id}") }
      expect(PayrollItemCertifiedLine.exists?(line.id)).to be(false)
    end
  end

  describe "an employee on a retained report" do
    before { reported! }

    it "can't be deleted, through the model (a plain message) or in SQL" do
      expect(worker.destroy).to be(false)
      expect(worker.errors.full_messages.join).to match(/appears on a certified payroll report that must be kept until its project's completion date.*can't be deleted/)
      refused(/certified_retention_employee: this employee appears on a certified payroll report kept while its project has no prime contract completion date/) do
        sql("DELETE FROM employees WHERE id = #{worker.id}")
      end

      project.update_columns(prime_contract_completed_on: Date.new(2027, 3, 1))
      expect(worker.reload.destroy).to be(false)
      expect(worker.errors.full_messages.join).to include("must be kept until Jun 19, 2032")
      refused(/kept until 2032-06-19/) { sql("DELETE FROM employees WHERE id = #{worker.id}") }
      expect(Employee.exists?(worker.id)).to be(true)
    end

    it "can't have a basic field cleared (anonymized), but can still be edited" do
      worker.update_columns(email: "worker@example.test", phone: "(671) 555-0101", address_line1: "1 Sample Rd")
      %w[email phone address_line1].each do |field|
        worker.reload.assign_attributes(field => "")
        expect(worker.save).to be(false), field
        expect(worker.errors.full_messages.join).to match(/can't be cleared/)
        refused(/certified_retention_employee/) { sql("UPDATE employees SET #{field} = NULL WHERE id = #{worker.id}") }
      end

      worker.reload.update!(phone: "(671) 555-0102")
      sql("UPDATE employees SET email = 'moved@example.test', address_line1 = '2 Sample Rd' WHERE id = #{worker.id}")
      expect(worker.reload.email).to eq("moved@example.test")
    end

    it "treats Unicode whitespace as blank, in SQL and through the model, as Ruby's blank? does" do
      worker.update_columns(email: "worker@example.test", phone: "(671) 555-0101", city: "Hagatna")
      refused(/certified_retention_employee/) { worker.reload.update_columns(email: "\t") }
      refused(/certified_retention_employee/) { Employee.where(id: worker.id).update_all(email: "\n") }
      refused(/certified_retention_employee/) { Employee.where(id: worker.id).update_all(phone: "\r") }
      refused(/certified_retention_employee/) { worker.reload.update_columns(phone: "\t\n") }
      refused(/certified_retention_employee/) { sql("UPDATE employees SET email = E'\\t' WHERE id = #{worker.id}") }
      refused(/certified_retention_employee/) { sql("UPDATE employees SET phone = E'\\r\\n' WHERE id = #{worker.id}") }
      refused(/certified_retention_employee/) { sql("UPDATE employees SET city = E' \\u00A0\\u3000' WHERE id = #{worker.id}") }
      %w[email city].each do |field|
        worker.reload.assign_attributes(field => "\u00A0")
        expect(worker.save).to be(false), field
        expect(worker.errors.full_messages.join).to match(/can't be cleared/), field
      end
      expect(worker.reload).to have_attributes(email: "worker@example.test", phone: "(671) 555-0101", city: "Hagatna")
    end

    it "lets a middle name or second address line be cleared (a worker moves out of an apartment)" do
      worker.update_columns(middle_name: "Q", address_line2: "Apt 4")
      worker.reload.update!(middle_name: "", address_line2: "")
      expect(worker.reload).to have_attributes(middle_name: "", address_line2: "")
      worker.update_columns(middle_name: "Q", address_line2: "Apt 4")
      sql("UPDATE employees SET middle_name = NULL, address_line2 = NULL WHERE id = #{worker.id}")
      expect(worker.reload).to have_attributes(middle_name: nil, address_line2: nil)
    end

    it "keeps the SSN through every write that skips the model's checks, including the encryption of a blank" do
      worker.update_columns(ssn_encrypted: "123-45-6789")
      expect(worker.reload.ssn_encrypted).to eq("123-45-6789")

      refused(/certified_retention_employee/) { sql("UPDATE employees SET ssn_encrypted = NULL WHERE id = #{worker.id}") }
      refused(/certified_retention_employee/) { sql("UPDATE employees SET ssn_encrypted = '  ' WHERE id = #{worker.id}") }
      refused(/certified_retention_employee/) { sql(%(UPDATE employees SET ssn_encrypted = '{"p":"","h":{"iv":"x","at":"y"}}' WHERE id = #{worker.id})) }
      refused(/certified_retention_employee/) { sql("UPDATE employees SET ssn_encrypted = E'\\t' WHERE id = #{worker.id}") }
      # The envelope of '' in any key order or spacing, or after whitespace.
      [
        %({"h":{"iv":"x","at":"y"},"p":""}),
        %(  {"p" : "", "h":{"iv":"x","at":"y"}}),
        %(\t{\n  "h": {"iv": "x"},\n  "p":\t""\n}),
        # A JSON escape in the key name, and a duplicate key (JSON.parse keeps the last).
        %({"\\u0070":"","h":{"iv":"x","at":"y"}}),
        %({"p":"YWJj","h":{"iv":"x"},"p":""})
      ].each do |envelope|
        refused(/certified_retention_employee/) do
          Employee.where(id: worker.id).update_all(Employee.sanitize_sql_array([ "ssn_encrypted = ?", envelope ]))
        end
      end
      # An envelope with a payload is a value, not a blank, even when a header is empty.
      sql(%(UPDATE employees SET ssn_encrypted = '{"p":"YWJj","h":{"iv":"","at":""}}' WHERE id = #{worker.id}))
      # Text that only looks like an envelope, or isn't valid JSON, is a value too.
      sql(%(UPDATE employees SET ssn_encrypted = '{"p":"" broken' WHERE id = #{worker.id}))
      sql(%(UPDATE employees SET ssn_encrypted = '{"h":{"p":""},"p":"YWJj"}' WHERE id = #{worker.id}))
      worker.update_columns(ssn_encrypted: "123-45-6789")
      refused(/certified_retention_employee/) { Employee.where(id: worker.id).update_all(ssn_encrypted: "") }
      refused(/certified_retention_employee/) { worker.reload.update_columns(ssn_encrypted: "") }
      refused(/certified_retention_employee/) { worker.reload.update_column(:ssn_encrypted, " ") }
      refused(/certified_retention_employee/) do
        worker.reload.ssn_encrypted = ""
        worker.save(validate: false)
      end
      expect(worker.reload.ssn_encrypted).to eq("123-45-6789")
      worker.ssn_encrypted = " "
      expect(worker.save).to be(false)
      expect(worker.errors.full_messages.join).to match(/can't be cleared/)
    end

    it "is left out of a bulk clear of a shared placeholder email, which still clears the others" do
      shared = "front.desk@example.test"
      worker.update_columns(email: shared)
      other = create(:employee, company: company, email: shared, skip_initial_compensation_history: true)
      EmployeePlaceholderEmail.create!(organization: company.organization, email: shared, marked_by: admin)

      result = TenantScope.with_company(company.id) do
        EmployeeContactHygiene::ClearSharedEmailService.new(company: company, email: shared, actor: admin).call!
      end

      expect(result).to have_attributes(cleared_count: 1, employee_ids: [ other.id ], retained_employee_ids: [ worker.id ])
      expect([ worker.reload.email, other.reload.email ]).to eq([ shared, nil ])
      audit = AuditLog.find_by!(action: "employee_contact_hygiene#clear_shared_emails")
      expect(audit.metadata).to include("employee_ids" => [ other.id ], "retained_employee_ids" => [ worker.id ])
      expect(AuditLog.where(action: "employees#clear_shared_email").pluck(:record_id)).to eq([ other.id ])

      # With only the retained worker left, nothing is cleared and nothing is audited.
      expect do
        result = TenantScope.with_company(company.id) do
          EmployeeContactHygiene::ClearSharedEmailService.new(company: company, email: shared, actor: admin).call!
        end
      end.not_to change(AuditLog, :count)
      expect(result).to have_attributes(cleared_count: 0, retained_employee_ids: [ worker.id ])
      expect(worker.reload.email).to eq(shared)
    end

    it "is released once the report's date has passed" do
      run.update_columns(pay_date: Date.new(2001, 1, 19))
      # The completion date change recomputes the report from its pay period.
      project.update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
      expect(CertifiedPayroll::RetainedEmployee.hold(worker)).to be_nil
      worker.update_columns(email: "worker@example.test")
      sql("UPDATE employees SET email = NULL WHERE id = #{worker.id}")
      expect(worker.reload.email).to be_nil
    end
  end

  # Text that passes IS JSON OBJECT but raises on ::jsonb, left by a raw insert or import.
  {
    "a \\u0000 escape (22P05)" => %q({"p":"\u0000","h":{"iv":"x"}}),
    "an unpaired surrogate (22P02)" => %q({"p":"\uD800","h":{"iv":"x"}}),
    "an out-of-range number (22003)" => %q({"p":1e999999,"h":{"iv":"x"}})
  }.each do |label, bad|
    describe "an SSN with #{label}" do
      def set_ssn(employee, value)
        sql("UPDATE employees SET ssn_encrypted = #{ApplicationRecord.connection.quote(value)} WHERE id = #{employee.id}")
      end

      it "never crashes an employee who isn't held, as the new or the old value" do
        other = create(:employee, company: company, email: "other@example.test", skip_initial_compensation_history: true)
        expect(sql("SELECT #{ApplicationRecord.connection.quote(bad)} IS JSON OBJECT").values.flatten).to eq([ true ])
        expect { set_ssn(other, bad) }.not_to raise_error
        sql("UPDATE employees SET email = NULL, phone = '(671) 555-0103' WHERE id = #{other.id}")
        expect(Employee.where(id: other.id).pick(:email)).to be_nil
      end

      it "as the old value lets other fields and an SSN repair save on a held employee, and as the new value is refused" do
        worker.update_columns(email: "worker@example.test")
        reported!
        # The raw import that left it.
        without_employee_fields_guard { set_ssn(worker, bad) }

        sql("UPDATE employees SET email = 'moved@example.test', phone = '(671) 555-0101' WHERE id = #{worker.id}")
        expect(Employee.where(id: worker.id).pick(:email, :phone)).to eq([ "moved@example.test", "(671) 555-0101" ])
        refused(/certified_retention_employee/) { sql("UPDATE employees SET email = NULL WHERE id = #{worker.id}") }

        Employee.find(worker.id).update_columns(ssn_encrypted: "123-45-6789")
        expect(Employee.find(worker.id).ssn_encrypted).to eq("123-45-6789")
        refused(/certified_retention_employee/) { set_ssn(worker, bad) }
        expect(Employee.find(worker.id).ssn_encrypted).to eq("123-45-6789")
      end
    end
  end

  describe "an employee on certified payroll with no report yet" do
    it "is kept once the payroll is committed, before any report is built" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
      certified_calculate!(run, worker)
      expect(CertifiedPayroll::RetainedEmployee.hold(worker)).to be_nil
      certified_approve!(run, admin)
      run.update_columns(status: "committed", committed_at: Time.current)
      expect(CertifiedPayrollReport.where(project_id: project.id)).to be_empty

      expect(worker.destroy).to be(false)
      expect(worker.errors.full_messages.join).to match(/until its project's completion date is set/)
      refused(/certified_retention_employee: .* no prime contract completion date/) { sql("DELETE FROM employees WHERE id = #{worker.id}") }
      project.update_columns(prime_contract_completed_on: Date.new(2027, 3, 1))
      expect(CertifiedPayroll::RetainedEmployee.hold(worker)&.until_on).to eq(Date.new(2032, 6, 19))
    end

    it "is held by a report only for the report's own week, project and pay period" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
      certified_calculate!(run, worker)
      raw_certified_report!(company: company, project: project, actor: admin, week: run.start_date + 7, pay_period: run)
      expect(CertifiedPayroll::RetainedEmployee.hold(worker)).to be_nil
      sql("UPDATE employees SET email = NULL WHERE id = #{worker.id}")
    end

    it "is held by a report of the line's week" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
      certified_calculate!(run, worker)
      raw_certified_report!(company: company, project: project, actor: admin, week: run.start_date, pay_period: run)
      expect(CertifiedPayroll::RetainedEmployee.hold(worker)).to eq(CertifiedPayroll::RetainedEmployee::Hold.new(until_on: nil))
    end
  end

  describe "employees and paychecks with no certified lines (non-certified companies)" do
    let(:plain_company) { create(:company) }
    # No compensation history, so a delete isn't stopped by that table's own foreign key.
    let!(:plain_employees) { create_list(:employee, 3, company: plain_company, skip_initial_compensation_history: true) }

    it "bulk updates and deletes employees with the same statements as before" do
      expect(queries { Employee.where(id: plain_employees.map(&:id)).update_all(email: nil, phone: nil, address_line1: nil) }).to eq(1)
      expect(Employee.where(id: plain_employees.map(&:id)).pluck(:email).uniq).to eq([ nil ])
      expect(queries { Employee.where(id: plain_employees.map(&:id)).delete_all }).to eq(1)
      expect(Employee.where(id: plain_employees.map(&:id))).to be_empty
    end

    it "runs no retention query on an ordinary save, and exactly one on a destroy or a clearing save" do
      employee = plain_employees.first
      allow(CertifiedPayroll::RetainedEmployee).to receive(:hold).and_call_original
      employee.update!(phone: "(671) 555-0199", job_title: "Clerk")
      expect(CertifiedPayroll::RetainedEmployee).not_to have_received(:hold)

      baseline = queries { employee.reload.update!(job_title: "Lead clerk") }
      clearing = queries { employee.reload.update!(phone: nil, job_title: "Clerk") }
      expect(clearing).to eq(baseline + 1)
      expect(CertifiedPayroll::RetainedEmployee).to have_received(:hold).once

      other = plain_employees.second
      with_hold = queries { other.destroy! }
      expect(other).to be_destroyed
      third = plain_employees.third
      allow(CertifiedPayroll::RetainedEmployee).to receive(:hold).and_return(nil)
      without_hold = queries { third.destroy! }
      expect(with_hold).to eq(without_hold + 1)
    end

    it "bulk updates and deletes timekeeping time records with the same statements as before" do
      employee = plain_employees.first
      records = [ Date.new(2024, 1, 2), Date.new(2024, 1, 3) ].map { |day| create(:daily_time_record, employee: employee, work_date: day) }
      expect(queries { DailyTimeRecord.where(id: records.map(&:id)).update_all(scheduled_hours: 7) }).to eq(1)
      expect(queries { DailyTimeRecord.where(id: records.map(&:id)).delete_all }).to eq(1)
      expect(DailyTimeRecord.where(id: records.map(&:id))).to be_empty
    end

    it "deletes and edits certified hours on an open payroll exactly as before" do
      period = weekly_run!(plain_company)
      employee = plain_employees.first
      entries = Array.new(2) do |index|
        CertifiedPayrollTimeEntry.create!(company: plain_company, pay_period: period, employee: employee, work_date: Date.new(2026, 6, 8),
          workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: index + 1, hours_worked: 4, source_type: "manual_entry", entered_by: admin)
      end
      expect(queries { CertifiedPayrollTimeEntry.where(id: entries.map(&:id)).update_all(hours_worked: 5) }).to eq(1)
      expect(queries { CertifiedPayrollTimeEntry.where(id: entries.map(&:id)).delete_all }).to eq(1)
      expect(CertifiedPayrollTimeEntry.where(id: entries.map(&:id))).to be_empty
    end
  end

  it "is installed and verified by DatabaseIntegrity" do
    expect(DatabaseIntegrity.verify!).to be(true)
    snapshot = DatabaseIntegrity.snapshot_sql
    %w[payroll_item_certified_lines_retention_lock payroll_item_certified_lines_retention_no_truncate
      employees_certified_retention employees_certified_retention_fields].each { |name| expect(snapshot).to include("CREATE TRIGGER #{name}") }
    expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(CertifiedPayrollRetentionGuards::EMPLOYEE_HOLD_FUNCTION,
      CertifiedPayrollRetentionGuards::EMPLOYEE_SSN_BLANK_FUNCTION)
    expect(CertifiedPayrollRetentionGuards::EMPLOYEE_BASIC_FIELDS).not_to include("middle_name", "address_line2")
    expect(CertifiedPayroll::RetainedEmployee::BASIC_FIELDS).to eq(CertifiedPayrollRetentionGuards::EMPLOYEE_BASIC_FIELDS)
    expect(CertifiedPayroll::RetainedEmployee::HOLD_FUNCTION).to eq(CertifiedPayrollRetentionGuards::EMPLOYEE_HOLD_FUNCTION)
  end
end
