# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckWriteLock, :check_write_guard do
  before { ensure_verified_test_tax_years(2026) }

  let(:company) { create(:company, next_check_number: 4000, check_stock_type: "bottom_check") }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end
  let(:later_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 15), end_date: Date.new(2026, 3, 28), pay_date: Date.new(2026, 4, 2))
  end
  let(:employee) { create(:employee, company: company) }
  let(:item) do
    create(:payroll_item, :with_check, pay_period: pay_period, employee: employee, check_number: "4000",
      net_pay: 500, gross_pay: 600, total_deductions: 100)
  end

  describe ".lock!" do
    it "needs a transaction" do
      # Each example already runs inside a test transaction.
      allow(ApplicationRecord.connection).to receive(:transaction_open?).and_return(false)
      expect { described_class.lock!(company_id: company.id) }
        .to raise_error(CheckWriteLock::Error, "Check writes must run inside a transaction")
    end

    it "records what it holds for the transaction, including savepoints inside it" do
      ApplicationRecord.transaction(requires_new: true) do
        described_class.lock!(company_id: company.id, pay_period_ids: [ pay_period.id ])
        expect(described_class.held?(company_id: company.id, pay_period_id: pay_period.id)).to be(true)
        ApplicationRecord.transaction(requires_new: true) do
          expect(described_class.held?(company_id: company.id, pay_period_id: pay_period.id)).to be(true)
        end
      end
      ApplicationRecord.transaction(requires_new: true) do
        expect(described_class.held?(company_id: company.id)).to be(false)
      end
    end

    it "keeps counting a lock taken in a savepoint that was released, as PostgreSQL keeps it until the transaction ends" do
      pay_period
      later_period
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.lock!(company_id: company.id, pay_period_ids: [ pay_period.id ])
        end
        expect(described_class.held?(company_id: company.id, pay_period_id: pay_period.id)).to be(true)
        expect { described_class.require_held!(company_id: company.id, pay_period_id: pay_period.id) }.not_to raise_error

        ApplicationRecord.transaction(requires_new: true) do
          described_class.lock!(company_id: company.id, pay_period_ids: [ later_period.id ])
          raise ActiveRecord::Rollback
        end
        # A rolled-back savepoint released its locks.
        expect(described_class.held?(company_id: company.id, pay_period_id: later_period.id)).to be(false)
        raise ActiveRecord::Rollback
      end
    end

    it "refuses when the client moved to another organization between reading it and locking it" do
      other_organization = create(:organization)
      allow(OrganizationLock).to receive(:acquire!).and_wrap_original do |original, *args, **kwargs|
        original.call(*args, **kwargs).tap { Company.where(id: company.id).update_all(organization_id: other_organization.id) }
      end
      ApplicationRecord.transaction(requires_new: true) do
        expect { described_class.lock!(company_id: company.id) }
          .to raise_error(CheckWriteLock::OrganizationChanged, "This client moved to another organization while its checks were being changed. Try again.")
        raise ActiveRecord::Rollback
      end
    end

    it "refuses a company below one it already holds, before taking it" do
      other = create(:company)
      lower, higher = [ company.id, other.id ].sort
      ApplicationRecord.transaction(requires_new: true) do
        described_class.lock!(company_id: higher)
        expect { described_class.lock!(company_id: lower) }.to raise_error(CheckWriteLock::OutOfOrder)
        raise ActiveRecord::Rollback
      end
    end

    it "lets one transaction commit two companies' payrolls in ascending company id, and refuses the reverse" do
      other = create(:company, organization: company.organization, next_check_number: 9000, check_stock_type: "bottom_check")
      lower, higher = [ company, other ].sort_by(&:id)
      approved = lambda do |owner|
        create(:pay_period, :approved, company: owner,
          start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 19)).tap do |period|
          create(:payroll_item, pay_period: period, employee: create(:employee, company: owner), gross_pay: 800, net_pay: 660,
            withholding_tax: 80, social_security_tax: 49.60, medicare_tax: 11.60, total_deductions: 141.20, check_number: nil)
        end
      end
      commit = ->(period) { PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit! }

      ApplicationRecord.transaction(requires_new: true) do
        commit.call(approved.call(lower))
        commit.call(approved.call(higher))
        expect(PayPeriod.where(company_id: [ lower.id, higher.id ], status: "committed").count).to eq(2)
        raise ActiveRecord::Rollback
      end

      ApplicationRecord.transaction(requires_new: true) do
        commit.call(approved.call(higher))
        lower_period = approved.call(lower)
        expect { commit.call(lower_period) }.to raise_error(CheckWriteLock::OutOfOrder, "Lock company #{lower.id} before companies [#{higher.id}]")
        raise ActiveRecord::Rollback
      end
    end

    it "takes a later pay period of a company it already holds, in any order" do
      lower, higher = [ pay_period.id, later_period.id ].sort
      ApplicationRecord.transaction(requires_new: true) do
        described_class.lock!(company_id: company.id, pay_period_ids: [ higher ])
        described_class.lock!(company_id: company.id, pay_period_ids: [ lower ])
        expect(described_class.held?(company_id: company.id, pay_period_id: lower)).to be(true)
        raise ActiveRecord::Rollback
      end
    end

    it "takes the organization, then the company, then pay periods by id, once" do
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
      ids = [ later_period.id, pay_period.id ]
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        ApplicationRecord.transaction(requires_new: true) do
          described_class.lock!(company_id: company.id, pay_period_ids: ids)
          described_class.lock!(company_id: company.id, pay_period_ids: ids)
        end
      end
      locks = statements.grep(/FOR (KEY SHARE|UPDATE)/)
      expect(locks.map { |sql| sql[/FROM "(\w+)"/, 1] }).to eq(%w[organizations companies pay_periods])
      expect(locks.last).to include("ORDER BY \"pay_periods\".\"id\" ASC")
    end
  end

  describe ".require_held!" do
    it "refuses a check write made without the lock" do
      ApplicationRecord.transaction(requires_new: true) do
        expect { described_class.require_held!(company_id: company.id, pay_period_id: pay_period.id) }
          .to raise_error(CheckWriteLock::Error, "Check writes must take CheckWriteLock first")
      end
    end
  end

  # Each writer takes the lock before any check row: the organization and the
  # company appear locked before the first paycheck or standalone check lock.
  describe "lock order of the check writers" do
    # Row locks by table, in order, with check event inserts as
    # "insert check_events".
    def lock_sequence
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      statements.filter_map do |sql|
        next "insert check_events" if sql.match?(/\AINSERT INTO "check_events"/)
        next unless sql.match?(/FOR (KEY SHARE|SHARE|NO KEY UPDATE|UPDATE)/)

        sql[/FROM "(\w+)"/, 1]
      end
    end

    # The whole prefix, organization -> company -> pay period (when the check
    # has one), before the first check row lock or check event.
    def expect_protocol_first(sequence, check_table, period: true)
      first_check = [ sequence.index(check_table), sequence.index("insert check_events") ].compact.min
      expect(first_check).not_to be_nil, "no #{check_table} row lock or check event in #{sequence.inspect}"
      prefix = sequence.first(first_check)
      expected = period ? %w[organizations companies pay_periods] : %w[organizations companies]
      expect(prefix.uniq & %w[organizations companies pay_periods]).to eq(expected), "prefix #{prefix.inspect}"
    end

    let(:fingerprint) { item.issue_fingerprint }
    let(:handoff) { { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true } }

    it "covers printing, delivery, a batch, a download, voiding and package preparation" do
      item
      expect_protocol_first(lock_sequence { item.mark_printed!(user: actor) }, "payroll_items")
      expect_protocol_first(lock_sequence do
        item.reload.mark_delivered!(user: actor, expected_check_number: "4000", expected_net_pay: "500",
          expected_fingerprint: item.issue_fingerprint, **handoff)
      end, "payroll_items")

      other = create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
        check_number: "4001", net_pay: 300, gross_pay: 360, total_deductions: 60)
      expect_protocol_first(lock_sequence { PayrollItem.mark_all_printed!(pay_period, user: actor) }, "payroll_items")
      expect_protocol_first(lock_sequence do
        CheckDeliveryBatch.new(pay_period: pay_period, user: actor, **handoff,
          checks: [ { payroll_item_id: other.id, check_number: "4001", net_pay: "300", fingerprint: other.reload.issue_fingerprint } ]).call
      end, "payroll_items")

      third = create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
        check_number: "4002", net_pay: 200, gross_pay: 240, total_deductions: 40)
      expect_protocol_first(lock_sequence { PayrollItem.record_batch_download!(pay_period, [ third ], user: actor) }, "payroll_items")
      expect_protocol_first(lock_sequence { third.void!(user: actor, reason: "Damaged in the printer tray") }, "payroll_items")
    end

    it "covers both number corrections" do
      item
      expect_protocol_first(lock_sequence do
        CheckNumberCorrectionService.new(payroll_item: item, new_check_number: "3990", actor: actor).call
      end, "payroll_items")
      expect_protocol_first(lock_sequence do
        CheckNumberBatchCorrectionService.new(pay_period: pay_period, actor: actor,
          changes: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => "3991" } ]).call
      end, "payroll_items")
    end

    it "covers standalone checks: printing, paying and voiding" do
      check = create(:non_employee_check, :with_check_number, company: company, pay_period: pay_period, payment_method: "check")
      expect_protocol_first(lock_sequence { check.mark_printed! }, "non_employee_checks")
      expect_protocol_first(lock_sequence { check.reload.mark_paid!(actor: actor, payment_date: "2026-03-20") }, "non_employee_checks")
      other = create(:non_employee_check, :with_check_number, company: company, pay_period: pay_period, payment_method: "check")
      expect_protocol_first(lock_sequence { other.void!(reason: "Written to the wrong payee") }, "non_employee_checks")
      standalone = create(:non_employee_check, :with_check_number, :standalone, company: company, payment_method: "check")
      expect_protocol_first(lock_sequence { standalone.void!(reason: "Written to the wrong payee") }, "non_employee_checks", period: false)
    end
  end
end
