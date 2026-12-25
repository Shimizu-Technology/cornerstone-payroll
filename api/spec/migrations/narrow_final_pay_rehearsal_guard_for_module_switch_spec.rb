# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261219110000_narrow_final_pay_rehearsal_guard_for_module_switch")

RSpec.describe NarrowFinalPayRehearsalGuardForModuleSwitch do
  include NativeTimePayFixture
  include FinalPayRealCompanyHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:key) { ModuleSwitch::FINAL_PAY_REHEARSAL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { real_final_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  def key_check
    connection.select_one(<<~SQL)
      SELECT pg_get_constraintdef(oid) AS definition, convalidated FROM pg_constraint
      WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
    SQL
  end

  def function_config(name)
    connection.select_value("SELECT array_to_string(proconfig, ';') FROM pg_proc WHERE proname = #{connection.quote(name)} AND pronamespace = current_schema()::regnamespace")
  end

  def function_body(name)
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = #{connection.quote(name)} AND pronamespace = current_schema()::regnamespace")
  end

  def down!
    ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
  end

  def raw_insert!(attributes)
    ApplicationRecord.transaction(requires_new: true) { TimekeepingFinalPayRehearsal.insert_all!([ attributes ]) }
  end

  # Switch rows are protected history; only a spec rewrites one, to stand in
  # for a row written outside ModuleSwitch.
  def bypassing_switch_history_guard
    connection.execute("SET LOCAL session_replication_role = replica")
    yield
  ensure
    connection.execute("SET LOCAL session_replication_role = origin")
  end

  def expect_refused(attributes)
    expect { raw_insert!(attributes) }.to raise_error(ActiveRecord::CheckViolation, /only for a demo company, or an active live company/)
  end

  it "adds the key and the narrowed guard, reruns idempotently, and rolls back to the demo-only guard, keeping sibling keys and evidence guards" do
    evidence_guards = %w[guard_final_pay_rehearsal_change prevent_final_pay_rehearsal_event_mutation].to_h { |name| [ name, function_body(name) ] }
    narrowed = function_body("guard_final_pay_rehearsal_insert")
    ApplicationRecord.transaction(requires_new: true) do
      2.times { down! }
      expect(key_check["definition"]).to include("timekeeping.clock_rules", "timekeeping.phone_clock", "payroll.certified_payroll")
      expect(key_check["definition"]).not_to include(key)
      expect(key_check["convalidated"]).to be(true)
      expect(function_body("guard_final_pay_rehearsal_insert")).to include("demo = true", "during Phase 3")
      expect(function_body("guard_final_pay_rehearsal_insert")).not_to include("company_module_switches")
      expect(function_config("guard_final_pay_rehearsal_insert")).to eq("search_path=pg_catalog, public, pg_temp")

      2.times { migration.suppress_messages { migration.up } }
      expect(key_check["definition"].scan(key).size).to eq(1)
      expect(key_check["convalidated"]).to be(true)
      expect(function_body("guard_final_pay_rehearsal_insert")).to eq(narrowed)
      expect(function_config("guard_final_pay_rehearsal_insert")).to eq("search_path=pg_catalog, public")
      expect(evidence_guards).to eq(evidence_guards.keys.to_h { |name| [ name, function_body(name) ] })
      # The same body a schema load installs.
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      raise ActiveRecord::Rollback
    end
  end

  it "adds no protected table" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end

  it "refuses to roll back while any switch history exists, even closed" do
    turn_real_phone_clock_on!(company, admin)
    turn_final_pay_on!(company, admin)
    turn_module_off!(company, admin)
    expect { down! }.to raise_error(ActiveRecord::IrreversibleMigration, /module history must be retained/)
    expect(key_check["definition"]).to include(key)
    expect(function_body("guard_final_pay_rehearsal_insert")).to include("company_module_switches")
  end

  it "refuses to roll back while a real company's rehearsal exists, but not for a demo company's" do
    demo = native_pay_company!(organization: organization)
    raw_insert!(raw_final_pay_rehearsal_attributes(demo, admin))
    ApplicationRecord.transaction(requires_new: true) do
      expect { down! }.not_to raise_error
      raise ActiveRecord::Rollback
    end

    turn_real_phone_clock_on!(company, admin)
    turn_final_pay_on!(company, admin)
    raw_insert!(raw_final_pay_rehearsal_attributes(company, admin))
    bypassing_switch_history_guard { CompanyModuleSwitch.where(key: key).delete_all }
    expect { down! }.to raise_error(ActiveRecord::IrreversibleMigration, /real companies must be retained/)
    expect(function_body("guard_final_pay_rehearsal_insert")).to include("company_module_switches")
  end

  describe "the narrowed insert guard" do
    it "lets a real company in only with both switches open and the company active" do
      attributes = raw_final_pay_rehearsal_attributes(company, admin)
      expect_refused(attributes)

      turn_real_phone_clock_on!(company, admin)
      [ ModuleSwitch::CUTOFF_CONTROLS_KEY, ModuleSwitch::CLOCK_RULES_KEY ].each { |sibling| turn_module_on!(company, admin, sibling) }
      expect_refused(attributes)

      turn_final_pay_on!(company, admin)
      company.update_columns(active: false)
      expect_refused(attributes)
      company.update_columns(active: true)

      ApplicationRecord.transaction(requires_new: true) do
        expect { raw_insert!(attributes) }.to change { TimekeepingFinalPayRehearsal.where(company_id: company.id).count }.by(1)
        raise ActiveRecord::Rollback
      end

      turn_module_off!(company, admin)
      expect_refused(attributes)
      turn_final_pay_on!(company, admin)
      turn_module_off!(company, admin, ModuleSwitch::PHONE_CLOCK_KEY)
      expect_refused(attributes)
    end

    # A session may create temporary tables, and Postgres looks there first for an unqualified name.
    it "can't be opened by temporary tables named companies and company_module_switches, before or after a rollback" do
      attributes = raw_final_pay_rehearsal_attributes(company, admin)
      checks = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).map { |name, _label| { "key" => name, "result" => "Verified" } }
      try_with_shadow_tables = lambda do |demo, message|
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            CREATE TEMP TABLE companies (id bigint, demo boolean, active boolean, payroll_environment text);
            INSERT INTO companies VALUES (#{company.id}, #{demo}, TRUE, 'live');
            CREATE TEMP TABLE company_module_switches (company_id bigint, key text, turned_off_at timestamptz, checks jsonb);
            INSERT INTO company_module_switches VALUES (#{company.id}, '#{key}', NULL, '[]'),
              (#{company.id}, '#{ModuleSwitch::PHONE_CLOCK_KEY}', NULL, #{connection.quote(checks.to_json)});
          SQL
          # The shadow is real: outside the guard these names now mean the temporary tables.
          expect(connection.select_value("SELECT relpersistence FROM pg_class WHERE oid = 'companies'::regclass")).to eq("t")
          expect(connection.select_value("SELECT count(*) FROM company_module_switches")).to eq(2)
          expect { raw_insert!(attributes) }.to raise_error(ActiveRecord::CheckViolation, message)
          raise ActiveRecord::Rollback
        end
      end

      [ true, false ].each { |demo| try_with_shadow_tables.call(demo, /or an active live company/) }
      ApplicationRecord.transaction(requires_new: true) do
        down!
        try_with_shadow_tables.call(true, /during Phase 3/)
        raise ActiveRecord::Rollback
      end
    end

    it "counts an open Phone clock row exactly when ModuleSwitch does" do
      turn_real_phone_clock_on!(company, admin)
      turn_final_pay_on!(company, admin)
      attributes = raw_final_pay_rehearsal_attributes(company, admin)
      phone_clock = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: ModuleSwitch::PHONE_CLOCK_KEY)
      ready = phone_clock.checks
      with_result = ->(value) { [ ready.first, ready.last.merge("result" => value) ] }
      cases = {
        [] => false, [ ready.first ] => false, [ ready.first, ready.first ] => false, with_result.call(nil) => false, with_result.call(5) => false,
        with_result.call(true) => false, with_result.call("") => false, with_result.call(" \t\n\r\f\v") => false, with_result.call("v") => true,
        with_result.call("\u00A0") => true, [ "walkthrough", *ready.first(1) ] => false, ready => true
      }
      cases.each do |checks, open|
        bypassing_switch_history_guard { phone_clock.update_columns(checks: checks) }
        expect(ModuleSwitch.on?(company, ModuleSwitch::PHONE_CLOCK_KEY)).to be(open), checks.inspect
        expect(Timekeeping::FinalPayRehearsal.enabled_for?(company)).to be(open), checks.inspect
        if open
          ApplicationRecord.transaction(requires_new: true) do
            expect { raw_insert!(attributes) }.not_to raise_error
            raise ActiveRecord::Rollback
          end
        else
          expect_refused(attributes)
        end
      end
    end

    it "refuses a practice copy and a legacy demo whatever switch rows exist, and lets a demo company in with none" do
      practice_copy = create(:company, organization: organization, name: "Practice Copy", payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company_id: company.id, migration_rehearsal_status: "ready")
      legacy_demo = create(:company, organization: organization, name: "Legacy Demo", payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "demo", migration_rehearsal_status: "ready",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "legacy-final-pay" })
      ready = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).map { |name, label| { "key" => name, "label" => label, "result" => "Verified" } }
      [ practice_copy, legacy_demo ].each do |blocked|
        TenantScope.with_company(blocked.id) do
          CompanyModuleSwitch.create!(company: blocked, key: ModuleSwitch::PHONE_CLOCK_KEY, turned_on_at: Time.current, turned_on_by: admin, checks: ready)
          CompanyModuleSwitch.create!(company: blocked, key: key, turned_on_at: Time.current, turned_on_by: admin)
        end
        expect(Timekeeping::FinalPayRehearsal.enabled_for?(blocked)).to be(false)
        expect_refused(raw_final_pay_rehearsal_attributes(blocked, admin))
      end

      demo = native_pay_company!(organization: organization)
      expect { raw_insert!(raw_final_pay_rehearsal_attributes(demo, admin)) }.not_to raise_error
    end

    it "keeps a real company's rehearsal as evidence" do
      turn_real_phone_clock_on!(company, admin)
      turn_final_pay_on!(company, admin)
      raw_insert!(raw_final_pay_rehearsal_attributes(company, admin))
      [ "DELETE FROM timekeeping_final_pay_rehearsals WHERE company_id = #{company.id}",
        "UPDATE timekeeping_final_pay_rehearsals SET earned_gross_cents = 1 WHERE company_id = #{company.id}" ].each do |sql|
        expect { ApplicationRecord.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, /kept as evidence/)
      end
    end
  end
end
