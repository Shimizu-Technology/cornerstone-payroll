# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215030000_allow_manual_recovery_work_choice_records")

RSpec.describe AllowManualRecoveryWorkChoiceRecords, type: :migration do
  include NativeTimePayFixture

  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new.tap { |instance| instance.verbose = false } }

  before { connection.clear_cache! }

  after do
    connection.clear_cache!
    migration.up unless constraints.key?(described_class::MANUAL_CHECK)
    connection.clear_cache!
  end

  # name => [expression, validated]
  def constraints
    connection.select_rows(<<~SQL.squish).to_h { |name, definition, valid| [ name, [ definition, valid ] ] }
      SELECT conname, pg_get_constraintdef(oid), convalidated FROM pg_constraint
      WHERE conrelid = 'timekeeping_work_choice_records'::regclass
        AND conname IN ('#{described_class::CHANNEL_CHECK}', '#{described_class::MANUAL_CHECK}', '#{described_class::NARROW_TMP}')
    SQL
  end

  it "widens the channel check and adds the manual recovery check, both validated, and reruns cleanly" do
    expect(constraints.keys).to contain_exactly(described_class::CHANNEL_CHECK, described_class::MANUAL_CHECK)
    expect(constraints.values.map(&:last)).to all(be(true))
    expect(constraints.fetch(described_class::CHANNEL_CHECK).first).to include("manual_recovery")

    expect { migration.up }.not_to raise_error
    expect(constraints.values.map(&:last)).to all(be(true))
  end

  it "rolls back to the phone and kiosk channels when no recovered shift records a choice" do
    migration.down
    connection.clear_cache!

    expect(constraints.keys).to eq([ described_class::CHANNEL_CHECK ])
    definition, valid = constraints.fetch(described_class::CHANNEL_CHECK)
    expect(valid).to be(true)
    expect(definition).not_to include("manual_recovery")

    migration.up
    expect(constraints.keys).to contain_exactly(described_class::CHANNEL_CHECK, described_class::MANUAL_CHECK)
  end

  it "refuses to roll back while a recovered shift records a manual recovery choice, leaving the checks intact" do
    ActiveRecord::Base.transaction do
      organization = create(:organization)
      company = native_pay_company!(organization: organization)
      admin = create(:user, role: :org_admin, organization: organization, company: company)
      setup = native_pay_setup!(company, admin)
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Ana")
      TenantScope.with_company(company.id) do
        site = TimekeepingSite.create!(company: company, name: "Hangar", timezone: "Pacific/Guam", status: "active", created_by_user: admin)
        category = TimekeepingWorkCategory.create!(company: company, name: "Flight Hours", status: "active", created_by_user: admin)
        assignment = TimekeepingWorkerAssignment.find_by!(company_id: company.id, employee_id: employee.id)
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site, is_primary: true)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: category)
        shift = native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: Date.new(2026, 12, 7))
        punch = TimekeepingPunch.create!(company: company, clock_subject: shift.clock_subject, employee: employee, shift: shift,
          module_switch: setup[:activation], actor_user: admin, punch_type: "clock_in", capture_channel: "manual_recovery",
          occurred_at: shift.clocked_in_at, work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on,
          timezone: "Pacific/Guam", client_action_key: "migration-spec-in")
        selection = Timekeeping::Assignments.validate_selection!(company: company, clock_subject: shift.clock_subject,
          site_id: site.id, work_category_id: category.id)
        Timekeeping::Assignments.record_recovered_choice!(selection: selection, shift: shift, punch: punch, activation: setup[:activation])
      end

      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /manual_recovery/)
      expect(constraints.keys).to contain_exactly(described_class::CHANNEL_CHECK, described_class::MANUAL_CHECK)
      raise ActiveRecord::Rollback
    end
  end

  it "heals a narrowed check left by an interrupted rollback" do
    connection.execute("ALTER TABLE timekeeping_work_choice_records ADD CONSTRAINT #{described_class::NARROW_TMP} " \
      "CHECK (#{described_class::NARROW_EXPR}) NOT VALID")

    migration.up
    expect(constraints.keys).to contain_exactly(described_class::CHANNEL_CHECK, described_class::MANUAL_CHECK)
  end

  it "drops the narrowed check when the final swap fails, leaving the widened checks" do
    allow(migration).to receive(:execute).and_call_original
    allow(migration).to receive(:execute).with(/RENAME CONSTRAINT/).and_raise(ActiveRecord::LockWaitTimeout)

    expect { migration.down }.to raise_error(ActiveRecord::LockWaitTimeout)
    expect(constraints.keys).to contain_exactly(described_class::CHANNEL_CHECK, described_class::MANUAL_CHECK)
  end

  it "adds no table, so the RLS table count is unchanged" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end
end
