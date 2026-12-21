# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221200000_add_release_confirmation_to_payroll_source_seals")

RSpec.describe AddReleaseConfirmationToPayrollSourceSeals do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
  end

  def in_savepoint(&block)
    ApplicationRecord.transaction(requires_new: true, &block)
  end

  def committed_period
    @committed_period ||= calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      TenantScope.with_company(company.id) do
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
    end
  end

  def seal_row(stage:, pay_period: committed_period, **extra)
    {
      company_id: company.id, pay_period_id: pay_period.id, stage: stage, payable_revision_digest: "a" * 64,
      source_digest: "b" * 64, spanning_started_on: Date.new(2026, 11, 1), spanning_ended_on: Date.new(2026, 11, 21),
      material_ended_on: Date.new(2026, 11, 17), evidence: {}, sealed_at: Time.current, created_at: Time.current
    }.merge(extra)
  end

  def confirmation(key: "migration-key-1", **extra)
    seal_row(stage: "release_confirmation", confirmation_reason: "Checked the timesheets against pay",
      idempotency_key: key, request_fingerprint: "c" * 64, **extra)
  end

  def insert!(row)
    TenantScope.with_company(company.id) { in_savepoint { PayrollSourceSeal.insert_all!([ row ]) } }
  end

  it "accepts one well-formed confirmation per pay period and refuses malformed ones" do
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    expect { insert!(confirmation(confirmation_reason: nil)) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(confirmation(idempotency_key: nil)) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(confirmation(confirmation_reason: "short")) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(confirmation(request_fingerprint: "not-hex")) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(confirmation(idempotency_key: "has space key")) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(confirmation(idempotency_key: "short")) }.to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)
    expect { insert!(seal_row(stage: "commit", idempotency_key: "commit-with-key")) }
      .to raise_error(ActiveRecord::CheckViolation, /confirmation_check/)

    insert!(confirmation)
    expect { insert!(confirmation(key: "migration-key-2")) }
      .to raise_error(ActiveRecord::RecordNotUnique, /idx_payroll_source_seals_one_confirmation/)
  end

  it "refuses a confirmation on a payroll that isn't committed" do
    draft = TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 2), end_date: Date.new(2026, 12, 15),
        pay_date: Date.new(2026, 12, 18), status: "draft")
    end
    expect { insert!(confirmation(pay_period_id: draft.id)) }
      .to raise_error(ActiveRecord::StatementInvalid, /needs a committed payroll/)
  end

  it "rolls back cleanly with no confirmations, migrates up again, and refuses to roll back once one exists" do
    committed_period
    in_savepoint do
      migration.suppress_messages { migration.down }
      expect(connection.column_exists?(:payroll_source_seals, :confirmation_reason)).to be(false)
      expect { insert!(confirmation) }.to raise_error(ActiveRecord::StatementInvalid)
      migration.suppress_messages { migration.up }
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end

    insert!(confirmation)
    expect do
      in_savepoint { migration.suppress_messages { migration.down } }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    expect(connection.column_exists?(:payroll_source_seals, :confirmation_reason)).to be(true)
  end
end
