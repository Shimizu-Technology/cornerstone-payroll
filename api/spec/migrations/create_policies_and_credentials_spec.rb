# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130140000_create_policies_and_credentials")

RSpec.describe CreatePoliciesAndCredentials do
  [ false, true ].each do |enforced|
    it "rolls back and reinstalls the policy and credential tables with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE company_module_switches ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE company_module_switches FORCE ROW LEVEL SECURITY")
        else
          connection.execute("ALTER TABLE company_module_switches DISABLE ROW LEVEL SECURITY")
        end

        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(described_class::TABLES).to all(satisfy { |table| !connection.table_exists?(table) })
        %w[
          protect_company_policy_retention()
          protect_company_policy_version_immutability()
          protect_policy_acknowledgment_append_only()
          protect_company_credential_type_retention()
          protect_employee_credential_history()
          validate_employee_credential_prior_termination_event()
        ].each do |fn|
          expect(connection.select_value("SELECT to_regprocedure('#{fn}')::text")).to be_nil
        end
        expect(connection.index_exists?(:employee_status_events, %i[id employee_id company_id],
          name: "idx_employee_status_events_id_employee_company")).to be(false)

        migration.suppress_messages { migration.up }
        expect(connection.index_exists?(:employee_status_events, %i[id employee_id company_id],
          unique: true, name: "idx_employee_status_events_id_employee_company")).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        statuses = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        described_class::TABLES.each do |table|
          expect(statuses.fetch(table.to_s)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end

  it "enforces retention and immutability guards at the database level" do
    company = create(:company)
    actor = create(:user, company: company)
    employee = create(:employee, company: company)
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.policies", actor: actor, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.credentials", actor: actor, expected_id: nil,
      checks: { "credential_type" => "Health certificate defined" })

    policy, version = CompanyPolicies::Manager.create_with_initial_version!(
      company: company, actor: actor,
      policy_attrs: { title: "Employee Handbook" },
      version_attrs: { version_label: "v1", effective_on: Date.new(2026, 11, 1), summary: "Initial edition", master_copy_location: "Office binder" }
    )
    ack = CompanyPolicies::Manager.record_acknowledgment!(
      employee: employee, actor: actor, version_id: version.id,
      acknowledged_on: PayrollBusinessClock.today, paper_location: "HR cabinet A"
    )
    doc = ClientDocument.create!(
      company: company, employee: employee, uploaded_by: actor, title: "Health Cert Scan",
      category: "misc", file_name: "scan.pdf", file_key: "uploads/test/mig-scan.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    other_doc = ClientDocument.create!(
      company: company, employee: employee, uploaded_by: actor, title: "Other Scan",
      category: "misc", file_name: "scan2.pdf", file_key: "uploads/test/mig-scan2.pdf",
      content_type: "application/pdf", file_size: 1024, scan_status: "clean", visible_to_client: true
    )
    cred_type = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "DPHSS Health Certificate" }
    )
    cred = EmployeeCredentials::Manager.record!(
      employee: employee, actor: actor,
      attrs: { company_credential_type_id: cred_type.id, issued_on: Date.new(2026, 1, 1), expires_on: Date.new(2027, 1, 1),
               client_document_id: doc.id }
    )
    renewed = EmployeeCredentials::Manager.record!(
      employee: employee, actor: actor,
      attrs: { company_credential_type_id: cred_type.id, issued_on: Date.new(2026, 11, 1), expires_on: Date.new(2027, 11, 1),
               replaces_credential_id: cred.id, client_document_id: doc.id }
    )

    statements = {
      "DELETE FROM company_policies WHERE id = #{policy.id}" => /archived instead of deleted/,
      "UPDATE company_policy_versions SET summary = 'Tampered' WHERE id = #{version.id}" => /Published policy versions are immutable/,
      "DELETE FROM company_policy_versions WHERE id = #{version.id}" => /Published policy versions are immutable/,
      "UPDATE policy_acknowledgments SET paper_location = 'Tampered' WHERE id = #{ack.id}" => /Policy acknowledgments are append-only/,
      "DELETE FROM policy_acknowledgments WHERE id = #{ack.id}" => /Policy acknowledgments are append-only/,
      "DELETE FROM company_credential_types WHERE id = #{cred_type.id}" => /archived instead of deleted/,
      "DELETE FROM employee_credentials WHERE id = #{renewed.id}" => /Credential history is retained/,
      "UPDATE employee_credentials SET expires_on = '2029-01-01' WHERE id = #{renewed.id}" => /printed facts and lineage are immutable/,
      "UPDATE employee_credentials SET client_document_id = NULL WHERE id = #{renewed.id}" => /Linked credential evidence document is immutable/,
      "UPDATE employee_credentials SET client_document_id = #{other_doc.id} WHERE id = #{renewed.id}" => /Linked credential evidence document is immutable/,
      "UPDATE employee_credentials SET client_document_id = NULL WHERE id = #{cred.id}" => /Linked credential evidence document is immutable/,
      "UPDATE employee_credentials SET state = 'active' WHERE id = #{cred.id}" => /Replaced or inactive credentials cannot change state/
    }

    statements.each do |sql, message|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.with_connection { |connection| connection.execute(sql) }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, message)
    end

    # Composite FK and trigger refuse invalid prior_termination_event_id at the DB level.
    cred_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
    other_employee = create(:employee, company: company)
    other_company = create(:company)
    other_company_actor = create(:user, company: other_company)
    other_company_employee = create(:employee, company: other_company)
    today = PayrollBusinessClock.today

    other_emp_term = EmployeeStatusTransitionService.terminate!(
      employee: other_employee, actor: actor,
      attributes: { effective_date: today - 3, reason_category: "voluntary" }
    )
    other_co_term = EmployeeStatusTransitionService.terminate!(
      employee: other_company_employee, actor: other_company_actor,
      attributes: { effective_date: today - 3, reason_category: "voluntary" }
    )
    own_term = EmployeeStatusTransitionService.terminate!(
      employee: employee, actor: actor,
      attributes: { effective_date: today - 3, reason_category: "voluntary" }
    )
    own_reactivate = EmployeeStatusTransitionService.reactivate!(
      employee: employee.reload, actor: actor,
      attributes: { effective_date: today - 2 }
    )
    own_deactivate = EmployeeStatusTransitionService.deactivate!(
      employee: employee.reload, actor: actor,
      attributes: { effective_date: today - 1, reason_category: "leave_of_absence" }
    )

    insert_with_event = lambda do |event_id|
      <<~SQL
        INSERT INTO employee_credentials (
          company_id, employee_id, company_credential_type_id, module_switch_id,
          issued_on, recorded_by_id, state, state_reason, prior_termination_event_id,
          created_at, updated_at
        ) VALUES (
          #{company.id}, #{employee.id}, #{cred_type.id}, #{cred_switch.id},
          '2026-11-15', #{actor.id}, 'inactive', 'Lineage DB check', #{event_id},
          NOW(), NOW()
        )
      SQL
    end

    [ other_emp_term.id, other_co_term.id ].each do |foreign_event_id|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.with_connection { |connection| connection.execute(insert_with_event.call(foreign_event_id)) }
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_employee_credentials_prior_termination_event/)
    end

    [ own_reactivate.id, own_deactivate.id ].each do |non_term_event_id|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.with_connection { |connection| connection.execute(insert_with_event.call(non_term_event_id)) }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Credential prior termination event must be a termination event/)
    end

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection { |connection| connection.execute(insert_with_event.call(own_term.id)) }
      end
    end.not_to raise_error
  end
end
