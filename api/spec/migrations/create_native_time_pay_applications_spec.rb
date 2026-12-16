# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261213154435_create_native_time_pay_applications")

RSpec.describe CreateNativeTimePayApplications do
  include EnforcedRlsHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }

  def schema_intact?
    connection.table_exists?(:native_time_pay_applications) && connection.table_exists?(:native_time_pay_authorizations) &&
      connection.check_constraints(:payroll_time_allocations).any? { |row| row.name == "payroll_time_allocations_native_clock_pair_check" }
  end

  it "rolls back to the narrower checks on an empty database and keeps the guards installable" do
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      expect(connection.table_exists?(:native_time_pay_applications)).to be(false)
      ledger = connection.check_constraints(:payroll_time_allocations).find { |row| row.name == "payroll_time_allocations_ledger_check" }
      expect(ledger.expression).not_to include("native_clock")
      timekeeping = connection.check_constraints(:payroll_items).find { |row| row.name == "payroll_items_timekeeping_source_check" }
      expect(timekeeping.expression).not_to include("native_time")
      migration.suppress_messages { migration.up }
      expect(schema_intact?).to be(true)
      raise ActiveRecord::Rollback
    end
    expect(schema_intact?).to be(true)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "refuses to roll back while Payroll time pay evidence exists, including under a NOBYPASSRLS runtime role" do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    organization = create(:organization)
    company = native_pay_company!(organization: organization)
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    native_pay_setup!(company, admin)
    authorize_native_pay!(company, admin)

    expect {
      ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    expect(schema_intact?).to be(true)

    enforce_as_runtime_role!
    expect {
      ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
    }.to raise_error(ActiveRecord::ActiveRecordError)
    TenantScope.as_system(reason: "Verify Payroll time evidence survived a refused rollback") do
      expect(schema_intact?).to be(true)
      expect(NativeTimePayAuthorization.where(company_id: company.id).count).to eq(1)
    end
  end

  describe "installed guards" do
    let(:organization) { create(:organization) }
    let(:company) { native_pay_company!(organization: organization) }
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

    around do |example|
      travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
    end

    def in_savepoint(&block)
      ApplicationRecord.transaction(requires_new: true, &block)
    end

    it "refuses an authorization for an un-opted-in real company in the model, and refuses a practice copy in both the model and the database" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      real_authorization = NativeTimePayAuthorization.new(company: real, starts_on: Date.new(2026, 12, 6),
        reason: "Should be refused until opted into phone clock and cutoff notices", authorized_by: admin, authorized_at: Time.current)

      expect(real_authorization).not_to be_valid
      expect(real_authorization.errors[:company]).to include("must have the phone clock turned on")

      practice = create(:company, organization: organization, name: "Real Client Sandbox",
        payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_rehearsal_status: "ready", migration_source_company: real)
      practice_authorization = NativeTimePayAuthorization.new(company: practice, starts_on: Date.new(2026, 12, 6),
        reason: "Should never be allowed for a practice copy", authorized_by: admin, authorized_at: Time.current)

      expect(practice_authorization).not_to be_valid
      expect(practice_authorization.errors[:company]).to include("must be an active operating company running live payroll")
      expect { in_savepoint { practice_authorization.save!(validate: false) } }
        .to raise_error(ActiveRecord::CheckViolation, /active operating company/)
    end

    it "accepts an authorization for a legacy demo company that keeps demo false" do
      legacy = Company.create!(organization: organization, name: "Legacy Demo", payroll_environment: "migration_rehearsal",
        demo: false, test_workspace_purpose: "demo", migration_rehearsal_status: "ready",
        migration_rehearsal_created_by: admin, migration_rehearsal_created_at: 1.day.ago,
        migration_rehearsal_completed_at: 23.hours.ago,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "native-pay-legacy" })
      authorization = NativeTimePayAuthorization.new(company: legacy, starts_on: Date.new(2026, 12, 6),
        reason: "Rehearse Payroll time for the legacy demo", authorized_by: admin, authorized_at: Time.current)

      expect(legacy.demo?).to be(true)
      expect { in_savepoint { authorization.save!(validate: false) } }.not_to raise_error
      expect(authorization).to be_persisted
    end

    it "keeps a native clock day off an allocation labeled as another ledger" do
      setup = native_pay_setup!(company, admin)
      ana = native_pay_employee!(company, admin, setup[:group], first_name: "Ana")
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup,
        dates: (7..11).map { |day| Date.new(2026, 12, day) })
      authorize_native_pay!(company, admin)
      period = native_pay_period!(company)
      ensure_verified_test_tax_years(2026)
      apply_native_time!(period, admin)

      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: ana.id)
        native = item.payroll_time_allocations.native_clock.first
        earlier = create(:pay_period, company: company, start_date: Date.new(2026, 11, 22), end_date: Date.new(2026, 12, 5),
          pay_date: Date.new(2026, 12, 10), status: "draft", run_purpose: "regular")
        manual_item = earlier.payroll_items.create!(company: company, employee_id: ana.id, employment_type: "hourly",
          pay_rate: 20, hours_worked: 8, hours_source_key: "manual", payment_delivery_method: "paper_check")
        relabeled = PayrollTimeAllocation.new(native.attributes.except("id", "created_at", "updated_at")
          .merge("payroll_item_id" => manual_item.id, "ledger_key" => "authoritative", "source" => "manual"))
        expect { in_savepoint { relabeled.save!(validate: false) } }
          .to raise_error(ActiveRecord::CheckViolation, /applied Payroll time/)
      end
    end

    it "keeps a native clock day off an allocation labeled as another ledger even on an applied Payroll time item" do
      setup = native_pay_setup!(company, admin)
      ana = native_pay_employee!(company, admin, setup[:group], first_name: "Ana")
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup,
        dates: (7..11).map { |day| Date.new(2026, 12, day) })
      authorize_native_pay!(company, admin)
      period = native_pay_period!(company)
      ensure_verified_test_tax_years(2026)
      apply_native_time!(period, admin)

      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: ana.id)
        native = item.payroll_time_allocations.native_clock.order(:work_date).first
        other = item.payroll_time_allocations.native_clock.order(:work_date).second
        # Same applied item, same native day, labeled otherwise. Raw inserts skip
        # model validations, so each one meets the database guard directly.
        [ { "ledger_key" => "authoritative", "source" => "manual" },
          { "ledger_key" => "native_clock", "source" => "manual" },
          { "ledger_key" => "authoritative", "source" => "native_clock" } ].each do |labels|
          raw = other.attributes.except("id", "created_at", "updated_at")
            .merge("daily_time_record_id" => native.daily_time_record_id, "work_date" => native.work_date).merge(labels)
          expect { in_savepoint { PayrollTimeAllocation.insert_all!([ raw.symbolize_keys ]) } }
            .to raise_error(ActiveRecord::CheckViolation)
        end
      end
    end

    it "keeps native allocations on the matching item and worker, and holds an item on Payroll time while they exist" do
      setup = native_pay_setup!(company, admin)
      ana = native_pay_employee!(company, admin, setup[:group], first_name: "Ana")
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben")
      [ ana, ben ].each do |employee|
        approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup,
          dates: (7..11).map { |day| Date.new(2026, 12, day) })
      end
      authorize_native_pay!(company, admin)
      period = native_pay_period!(company)
      ensure_verified_test_tax_years(2026)
      apply_native_time!(period, admin)

      TenantScope.with_company(company.id) do
        ana_item = period.payroll_items.find_by!(employee_id: ana.id)
        ben_allocation = PayrollTimeAllocation.native_clock.where(payroll_item_id: period.payroll_items.find_by!(employee_id: ben.id).id).first
        crossed = PayrollTimeAllocation.new(ben_allocation.attributes.except("id", "created_at", "updated_at")
          .merge("payroll_item_id" => ana_item.id))
        expect { in_savepoint { crossed.save!(validate: false) } }
          .to raise_error(ActiveRecord::CheckViolation, /applied Payroll time/)

        expect { in_savepoint { ana_item.update_columns(hours_source_key: nil) } }
          .to raise_error(ActiveRecord::CheckViolation, /cannot change source/)
        expect { in_savepoint { ana_item.update_columns(timekeeping_source: "manual") } }
          .to raise_error(ActiveRecord::CheckViolation, /cannot change source/)
        ana_item.payroll_time_allocations.native_clock.delete_all
        expect { ana_item.update_columns(hours_source_key: nil, timekeeping_source: nil) }.not_to raise_error
      end
    end
  end
end
