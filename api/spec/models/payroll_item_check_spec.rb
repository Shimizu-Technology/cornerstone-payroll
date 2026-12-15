# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollItem, type: :model do
  let(:company) { create(:company, next_check_number: 5001) }
  let(:pay_period) { create(:pay_period, :committed, company: company) }
  let(:employee) { create(:employee, company: company) }
  let!(:tax_table) { create(:tax_table) }

  let(:admin_user) do
    User.create!(
      company: company,
      email: "admin-check-test@example.com",
      name: "Check Admin",
      role: "admin",
      active: true
    )
  end

  let(:item) do
    create(:payroll_item, :with_check,
      pay_period: pay_period,
      employee: employee,
      check_number: "5001",
      net_pay: 960.00)
  end

  # ---------------------------------------------------------------------------
  # Check status helper
  # ---------------------------------------------------------------------------
  describe "#check_status" do
    it "returns nil when no check number" do
      item_no_check = create(:payroll_item, pay_period: pay_period, employee: create(:employee, company: company))
      expect(item_no_check.check_status).to be_nil
    end

    it "returns 'unprinted' when check number assigned but not printed" do
      expect(item.check_status).to eq("unprinted")
    end

    it "returns 'printed' when check_printed_at is set" do
      item.update!(check_printed_at: Time.current)
      expect(item.check_status).to eq("printed")
    end

    it "returns 'voided' when voided" do
      item.update!(voided: true)
      expect(item.check_status).to eq("voided")
    end
  end

  # ---------------------------------------------------------------------------
  # mark_printed!
  # ---------------------------------------------------------------------------
  describe "#mark_printed!" do
    it "sets check_printed_at on first call" do
      expect { item.mark_printed!(user: admin_user) }
        .to change { item.reload.check_printed_at }.from(nil)
    end

    it "increments check_print_count" do
      expect { item.mark_printed!(user: admin_user) }
        .to change { item.reload.check_print_count }.by(1)
    end

    it "creates a check_event with type 'printed'" do
      expect { item.mark_printed!(user: admin_user, ip_address: "10.0.0.1") }
        .to change { CheckEvent.where(event_type: "printed").count }.by(1)
    end

    it "records the check number on the event" do
      item.mark_printed!(user: admin_user)
      event = item.check_events.last
      expect(event.check_number).to eq("5001")
    end

    it "does NOT reset check_printed_at on second call (preserves first print timestamp)" do
      item.mark_printed!(user: admin_user)
      first_ts = item.reload.check_printed_at
      item.mark_printed!(user: admin_user)
      expect(item.reload.check_printed_at).to eq(first_ts)
    end

    it "still increments print count on second call" do
      item.mark_printed!(user: admin_user)
      expect { item.mark_printed!(user: admin_user) }
        .to change { item.reload.check_print_count }.by(1)
    end

    it "raises if voided" do
      item.update!(voided: true)
      expect { item.mark_printed!(user: admin_user) }
        .to raise_error(ArgumentError, /voided/)
    end

    it "raises if no check number" do
      item.update_column(:check_number, nil)
      expect { item.mark_printed!(user: admin_user) }
        .to raise_error(ArgumentError, /check number/)
    end
  end

  describe "AIRE entry payment lifecycle" do
    let!(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
    let!(:time_tracking_import) do
      create(
        :time_tracking_import,
        :finalized_aire_batch,
        pay_period: pay_period,
        time_tracking_source: source,
        status: "applied",
        applied_at: Time.current
      )
    end
    let!(:allocation) do
      TimeTrackingEntryAllocation.create!(
        company: company,
        time_tracking_source: source,
        time_tracking_import: time_tracking_import,
        pay_period: pay_period,
        payroll_item: item,
        employee: employee,
        source_user_id: "aire-user-1",
        source_user_uuid: SecureRandom.uuid,
        source_time_entry_id: "1508",
        line_key: "flight:3000",
        source_kind: "current",
        original_work_date: pay_period.start_date,
        category_snapshot: { "name" => "Flight Hours" },
        total_hours: 8,
        regular_hours: 8,
        overtime_hours: 0
      )
    end

    before do
      allocation
      allow(AirePayrollEntryStatusSyncJob).to receive(:perform_later).and_return(true)
    end

    it "distinguishes a prepared check from an issued payment" do
      item.mark_printed!(user: admin_user)

      expect(item.reload.check_status).to eq("printed")
      expect(item.aire_payroll_entry_acknowledgements.pluck(:status, :source_time_entry_id)).to contain_exactly(
        [ "payment_prepared", "1508" ]
      )

      delivery = { delivered_on: item.pay_period.pay_date.iso8601, delivery_method: "hand_delivery", attestation: true }
      first_delivery = item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay, user: admin_user, **delivery)
      repeated_delivery = item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay, user: admin_user, **delivery)

      expect(first_delivery.fetch(:already_delivered)).to be(false)
      expect(repeated_delivery.fetch(:already_delivered)).to be(true)
      expect(item.reload.check_status).to eq("delivered")
      expect(item.check_events.deliveries.count).to eq(1)
      expect(item.aire_payroll_entry_acknowledgements.where(status: "payment_issued").count).to eq(1)
      expect(item.aire_payroll_entry_acknowledgements.find_by!(status: "payment_issued")).to have_attributes(
        payment_method: "paper_check",
        payment_reference: "5001"
      )
    end

    it "records one durable receipt for each exact payable line" do
      TimeTrackingEntryAllocation.create!(
        company: company,
        time_tracking_source: source,
        time_tracking_import: time_tracking_import,
        pay_period: pay_period,
        payroll_item: item,
        employee: employee,
        source_user_id: allocation.source_user_id,
        source_user_uuid: allocation.source_user_uuid,
        source_time_entry_id: allocation.source_time_entry_id,
        line_key: "training:3010",
        source_kind: "correction",
        original_work_date: pay_period.start_date,
        category_snapshot: { "name" => "Training" },
        total_hours: -2,
        regular_hours: -2,
        overtime_hours: 0
      )

      item.mark_printed!(user: admin_user)

      receipts = item.aire_payroll_entry_acknowledgements.where(status: "payment_prepared").order(:source_line_key)
      expect(receipts.pluck(:source_line_key, :source_kind, :total_hours)).to eq([
        [ "flight:3000", "current", 8.to_d ],
        [ "training:3010", "correction", -2.to_d ]
      ])
      expect(receipts.pluck(:source_event_key).uniq.length).to eq(2)
      expect(receipts).to all(have_attributes(contract_version: "2.0"))
    end

    it "records instrument cancellation after delivery without erasing earned payroll" do
      source.update!(expected_source_instance_id: SecureRandom.uuid, source_protocol: "shimizu_time_payroll",
        source_protocol_version: "1.0", identity_verified_at: Time.current,
        source_capabilities: TimeTracking::Connector::AIRE_CAPABILITIES + [ "payment_cancellation_v1" ])
      item.mark_printed!(user: admin_user)
      item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
        user: admin_user,
        delivered_on: item.pay_period.pay_date.iso8601,
        delivery_method: "hand_delivery",
        attestation: true
      )
      item.void!(user: admin_user, reason: "Payment was returned and check was voided")

      expect(item.reload.check_status).to eq("voided")
      expect(item.aire_payroll_entry_acknowledgements.pluck(:status)).to contain_exactly(
        "payment_prepared",
        "payment_issued",
        "payment_cancelled"
      )
    end

    it "acknowledges cancellation of an original check when delivery changes, while payroll remains committed and payable" do
      source = time_tracking_import.time_tracking_source
      source.update!(expected_source_instance_id: SecureRandom.uuid, source_protocol: "shimizu_time_payroll",
        source_protocol_version: "1.0", identity_verified_at: Time.current,
        source_capabilities: TimeTracking::Connector::AIRE_CAPABILITIES + [ "payment_cancellation_v1" ])
      item.time_tracking_entry_allocations.update_all(source_user_uuid: SecureRandom.uuid)
      committed_acks = AirePayrollEntryAcknowledgement.record_for_import!(
        time_tracking_import: time_tracking_import, status: "committed", occurred_at: Time.current,
        payroll_item_id: item.id
      )
      item.mark_printed!(user: admin_user)
      item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay, user: admin_user, delivered_on: item.pay_period.pay_date.iso8601,
        delivery_method: "hand_delivery", attestation: true)
      money = item.attributes.slice("gross_pay", "net_pay", "withholding_tax", "social_security_tax", "medicare_tax", "loan_payment")
      expect(PayrollCalculator).not_to receive(:for)
      PayrollPaymentMethodService.new(payroll_item: item, method: "direct_deposit", actor: admin_user,
        reason: "Returned check destroyed before payment", confirm_not_paid: true,
        retire_existing_check: true, confirm_check_cancelled: true,
        cancellation_evidence_reference: "Signed cancellation log 54", expected_check_number: "5001").call

      expect(item.reload).to have_attributes(payment_delivery_method: "direct_deposit", check_number: nil, voided: false)
      expect(item.attributes.slice(*money.keys)).to eq(money)
      expect(pay_period.reload).to be_committed
      expect(committed_acks.map { |ack| ack.reload.status }).to eq([ "committed" ])
      cancellation = item.aire_payroll_entry_acknowledgements.find_by!(status: "payment_cancelled")
      expect(cancellation).to have_attributes(payment_method: "paper_check", payment_reference: "5001")
      expect(cancellation.check_event.details).to include("original_check_cancelled" => true)
      expect(item.aire_payroll_entry_acknowledgements.pluck(:status)).to contain_exactly(
        "committed", "payment_prepared", "payment_issued", "payment_cancelled"
      )
      expect(item.aire_payroll_entry_acknowledgements.where(payment_method: "direct_deposit", status: "payment_issued")).to be_empty
    end

    it "does not treat ordinary physical-check retirement as cancellation of the payroll obligation" do
      item.check_events.create!(user: admin_user, event_type: "voided", check_number: "5001",
        reason: "Unissued check retired for another delivery method", details: { "payment_delivery_change" => true, "original_check_cancelled" => false })
      expect(item.aire_payroll_entry_acknowledgements.where(status: "payment_voided")).to be_empty
      expect(item.reload).not_to be_voided
    end

    it "rolls back the check action if its durable AIRE outbox record cannot be created" do
      allow(AirePayrollEntryAcknowledgement).to receive(:record_for_check_event!).and_raise(ActiveRecord::RecordInvalid.new)

      expect do
        item.mark_printed!(user: admin_user)
      end.to raise_error(ActiveRecord::RecordInvalid)

      expect(item.reload.check_printed_at).to be_nil
      expect(item.check_events.prints).to be_empty
    end
  end

  # ---------------------------------------------------------------------------
  # void!
  # ---------------------------------------------------------------------------
  describe "#void!" do
    let(:reason) { "Paper jam — physical check destroyed in printer" }

    it "sets voided to true" do
      expect { item.void!(user: admin_user, reason: reason) }
        .to change { item.reload.voided }.from(false).to(true)
    end

    it "sets voided_at" do
      expect { item.void!(user: admin_user, reason: reason) }
        .to change { item.reload.voided_at }.from(nil)
    end

    it "records the voided_by_user_id" do
      item.void!(user: admin_user, reason: reason)
      expect(item.reload.voided_by_user_id).to eq(admin_user.id)
    end

    it "stores the void reason" do
      item.void!(user: admin_user, reason: reason)
      expect(item.reload.void_reason).to eq(reason)
    end

    it "creates a check_event with type 'voided'" do
      expect { item.void!(user: admin_user, reason: reason) }
        .to change { CheckEvent.where(event_type: "voided").count }.by(1)
    end

    it "raises if already voided" do
      item.update!(voided: true)
      expect { item.void!(user: admin_user, reason: reason) }
        .to raise_error(ArgumentError, /Already voided/)
    end

    it "raises if reason is blank" do
      expect { item.void!(user: admin_user, reason: "") }
        .to raise_error(ArgumentError, /Void reason/)
    end

    it "raises if reason is too short (< 10 chars)" do
      expect { item.void!(user: admin_user, reason: "Short") }
        .to raise_error(ArgumentError, /Void reason/)
    end
  end

  # ---------------------------------------------------------------------------
  # Scopes
  # ---------------------------------------------------------------------------
  describe "scopes" do
    let!(:emp2) { create(:employee, company: company) }
    let!(:item_no_check) { create(:payroll_item, pay_period: pay_period, employee: emp2) }

    it "checks_only returns only non-voided items with check numbers" do
      expect(PayrollItem.checks_only).to include(item)
      expect(PayrollItem.checks_only).not_to include(item_no_check)
    end

    it "voided_checks returns only voided items" do
      item.update!(voided: true)
      expect(PayrollItem.voided_checks).to include(item)
      expect(PayrollItem.voided_checks).not_to include(item_no_check)
    end

    it "unprinted returns non-voided items without a print timestamp" do
      expect(PayrollItem.unprinted).to include(item)
    end

    it "printed returns items with a print timestamp" do
      item.update!(check_printed_at: Time.current)
      expect(PayrollItem.printed).to include(item)
    end
  end

  describe "#calculate!" do
    let(:department) { create(:department, company: company) }
    let(:calc_employee) do
      create(:employee,
        company: company,
        department: department,
        employment_type: "hourly",
        pay_rate: 20.00,
        filing_status: "single"
      )
    end
    let(:calc_pay_period) { create(:pay_period, company: company) }
    let(:calc_item) do
      create(:payroll_item,
        pay_period: calc_pay_period,
        employee: calc_employee,
        employment_type: "hourly",
        pay_rate: 20.00,
        hours_worked: 40
      )
    end

    it "calculates an item built through a valid pay period association" do
      built_item = calc_pay_period.payroll_items.build(
        company: company,
        employee: calc_employee,
        employment_type: "hourly",
        pay_rate: 20.00,
        hours_worked: 40
      )

      expect { built_item.calculate! }.not_to raise_error
      expect(built_item).to be_persisted
    end

    it "calculates with the persisted pay period instead of dirty association state" do
      persisted_start_date = calc_pay_period.start_date
      built_item = calc_pay_period.payroll_items.build(
        company: company,
        employee: calc_employee,
        employment_type: "hourly",
        pay_rate: 20.00,
        hours_worked: 40
      )
      calc_pay_period.start_date = calc_pay_period.end_date + 1.day

      built_item.calculate!

      expect(built_item.pay_period.start_date).to eq(persisted_start_date)
    end

    it "rejects an invalid persisted pay period before invoking the calculator" do
      invalid_period = create(:pay_period, company: company)
      invalid_period.update_columns(start_date: invalid_period.end_date + 1.day)
      built_item = invalid_period.payroll_items.build(
        company: company,
        employee: calc_employee,
        employment_type: "hourly",
        pay_rate: 20.00,
        hours_worked: 40
      )

      expect(PayrollCalculator).not_to receive(:for)
      expect { built_item.calculate! }.to raise_error(ActiveRecord::RecordInvalid)
      expect(built_item).not_to be_persisted
    end

    it "rolls back deduction and earning clears if save fails" do
      deduction_type = DeductionType.create!(
        company: company,
        name: "Medical Insurance",
        category: "post_tax",
        sub_category: "insurance",
        active: true
      )
      calc_item.payroll_item_deductions.create!(
        deduction_type: deduction_type,
        amount: 15.00,
        category: "post_tax",
        label: "Medical Insurance"
      )
      calc_item.payroll_item_earnings.create!(
        category: "regular",
        label: "Existing Regular Pay",
        hours: 40,
        rate: 20,
        amount: 800
      )

      allow(calc_item).to receive(:save!).and_raise(ActiveRecord::RecordInvalid.new(calc_item))

      expect { calc_item.calculate! }.to raise_error(ActiveRecord::RecordInvalid)

      calc_item.reload
      expect(calc_item.payroll_item_deductions.pluck(:label)).to include("Medical Insurance")
      expect(calc_item.payroll_item_earnings.pluck(:label)).to include("Existing Regular Pay")
    end
  end
end
