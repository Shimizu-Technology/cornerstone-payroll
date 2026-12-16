require "rails_helper"

RSpec.describe NonEmployeeCheckSupersessionService do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:approver) { create(:user, company: company, role: "org_admin") }
  let(:employee) { create(:employee, company: company) }
  let(:period) do
    create(:pay_period, :committed, company: company,
           start_date: Date.new(2026, 5, 1), end_date: Date.new(2026, 5, 15), pay_date: Date.new(2026, 5, 19))
  end
  let(:item) do
    create(:payroll_item, :printed, company: company, pay_period: period, employee: employee,
           check_number: "01045", net_pay: 183, payment_delivery_method: "paper_check")
  end
  let(:check) do
    create(:non_employee_check, :standalone, company: company, check_type: "other",
           payment_period_type: "none", tax_year: nil, tax_month: nil,
           payable_to: employee.full_name, amount: 183, check_number: "1045",
           printed_at: Time.current, payment_method: "check")
  end
  let(:delivery) do
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
  end
  let(:verified_facts) do
    {
      "standalone_payee" => check.payable_to,
      "payroll_employee_id" => employee.id,
      "payroll_employee_name" => employee.full_name,
      "standalone_check_number" => check.check_number,
      "payroll_check_number" => item.check_number,
      "normalized_check_number" => "1045",
      "standalone_amount" => check.amount.to_s,
      "payroll_net_amount" => item.net_pay.to_s,
      "delivery_event_id" => delivery.id,
      "delivered_on" => delivery.effective_on.iso8601,
      "delivery_evidence_type" => delivery.evidence_type,
      "delivery_evidence_reference" => delivery.evidence_reference,
      "recipient_verified" => true
    }
  end
  let(:raw_record) do
    { non_employee_check_id: check.id, payroll_item_id: item.id, company_id: company.id,
      user_id: actor.id, reason: "One physical check verified against payroll item",
      verified_facts: verified_facts, created_at: Time.current }
  end

  def assert_valid_raw_record!
    record = raw_record
    ApplicationRecord.transaction(requires_new: true) do
      NonEmployeeCheckSupersession.insert_all!([ record ])
      expect(NonEmployeeCheckSupersession.exists?(non_employee_check_id: check.id)).to be(true)
      raise ActiveRecord::Rollback
    end
    expect(NonEmployeeCheckSupersession.exists?(non_employee_check_id: check.id)).to be(false)
  end

  before do
    unless RSpec.current_example.metadata[:unapproved]
      CheckSupersessionRolloutApproval.create!(company: company, approved_by: approver,
                                               reason: "Approved for isolated reconciliation test only",
                                               approved_at: Time.current)
    end
  end

  it "links matching printed records without deleting the standalone evidence" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    service = described_class.new(check: check, actor: actor)
    expect(service.candidates).to contain_exactly(item)
    evidence = service.supersede!(payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true)

    expect(evidence.payroll_item).to eq(item)
    expect(evidence.verified_facts).to include("standalone_payee" => employee.full_name,
                                               "payroll_employee_name" => employee.full_name,
                                               "normalized_check_number" => "1045",
                                               "recipient_verified" => true)
    expect(evidence.verified_facts.fetch("delivery_event_id")).to be_present
    expect(check.reload.check_status).to eq("superseded")
    expect(NonEmployeeCheck.active).not_to include(check)
    expect(check).to be_persisted
    register = CheckRegisterService.new(company: company, from: "2026-05-01", to: "2026-05-31").call
    expect(register.fetch(:rows).map { |row| row.fetch(:source_type) }).to eq([ "payroll_item" ])
    expect(register.dig(:summary, :amount)).to eq(183.to_d)
    expect(evidence.update(reason: "Changed reason")).to eq(false)
    expect { NonEmployeeCheckSupersession.where(id: evidence.id).update_all(reason: "Changed reason") }
      .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "keeps exactly one active payment when someone tries to void the linked payroll check" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true)

    expect { item.void!(user: actor, reason: "This check should not be voided") }
      .to raise_error(ArgumentError, /linked to a duplicate/)
    expect {
      ApplicationRecord.transaction(requires_new: true) do
        PayrollItem.where(id: item.id).update_all(voided: true)
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /linked to a duplicate/)

    expect(item.reload.voided?).to eq(false)
    expect(NonEmployeeCheck.active).not_to include(check)
    register = CheckRegisterService.new(company: company, from: "2026-05-01", to: "2026-05-31").call
    expect(register.fetch(:rows).map { |row| row.fetch(:source_type) }).to eq([ "payroll_item" ])
    expect(register.dig(:summary, :amount)).to eq(183.to_d)
  end

  it "keeps the payment active when someone tries to void its whole pay period" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true)

    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "This period should not be voided") }
      .to raise_error(PayPeriodCorrectionService::InvalidStateError, /linked to a duplicate/)
    expect {
      ApplicationRecord.transaction(requires_new: true) do
        PayPeriod.where(id: period.id).update_all(correction_status: "voided")
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /linked to a duplicate/)

    expect(period.reload.correction_status).not_to eq("voided")
    expect(NonEmployeeCheck.active).not_to include(check)
    register = CheckRegisterService.new(company: company, from: "2026-05-01", to: "2026-05-31").call
    expect(register.fetch(:rows).map { |row| row.fetch(:source_type) }).to eq([ "payroll_item" ])
    expect(register.dig(:summary, :amount)).to eq(183.to_d)
  end

  it "preserves verified check facts against renumbering, replacement, and direct updates" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true)

    expect { CheckNumberCorrectionService.new(payroll_item: item, new_check_number: "01046", actor: actor).call }
      .to raise_error(CheckNumberCorrectionService::Error, /linked to a duplicate/)
    expect {
      CheckNumberBatchCorrectionService.new(pay_period: period, actor: actor,
                                            changes: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => "01046" } ]).call
    }.to raise_error(CheckNumberBatchCorrectionService::Error, /linked to a duplicate/)
    expect { ReplaceCheckService.preview(payroll_item: item, corrected_inputs: { hours_worked: 1 }) }
      .to raise_error(ReplaceCheckService::InvalidStateError, /linked to a duplicate/)
    expect {
      ApplicationRecord.transaction(requires_new: true) do
        PayrollItem.where(id: item.id).update_all(check_number: "01046")
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /linked to a duplicate/)

    expect(item.reload.check_number).to eq("01045")
    register = CheckRegisterService.new(company: company, from: "2026-05-01", to: "2026-05-31").call
    expect(register.fetch(:rows).map { |row| row.fetch(:source_type) }).to eq([ "payroll_item" ])
    expect(register.dig(:summary, :amount)).to eq(183.to_d)
  end

  it "rejects mismatched numbers and does not double count" do
    item.update!(check_number: "1046")
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    service = described_class.new(check: check, actor: actor)
    expect(service.candidates).to be_empty
    expect { service.supersede!(payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true) }
      .to raise_error(described_class::Error)
    expect(NonEmployeeCheckSupersession.count).to eq(0)
  end

  it "does not allow the same duplicate to be linked twice" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    service = described_class.new(check: check, actor: actor)
    service.supersede!(payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true)
    expect { service.supersede!(payroll_item_id: item.id, reason: "Repeated duplicate link must be rejected", recipient_verified: true) }
      .to raise_error(described_class::Error)
  end

  it "does not hide a prepared payroll check that has no delivery evidence" do
    item
    expect(described_class.new(check: check, actor: actor).candidates).to be_empty
  end

  it "rechecks the payroll item after locking when it changes during review" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    # The change lands just before the paycheck's row lock, which reloads it.
    allow_any_instance_of(PayrollItem).to receive(:lock!).and_wrap_original do |original, *args|
      original.receiver.update_columns(voided: true, voided_at: Time.current)
      original.call(*args)
    end

    expect { described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true) }
      .to raise_error(described_class::Error, /matching issued payroll check/)
    expect(NonEmployeeCheckSupersession.count).to eq(0)
  end

  it "requires an explicit recipient attestation even when check number and amount match" do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    expect { described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: false) }
      .to raise_error(described_class::Error, /recipient/)
    expect(NonEmployeeCheckSupersession.count).to eq(0)
  end

  it "blocks live-company reconciliation until that company is explicitly enabled", :unapproved do
    item
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                         effective_on: PayrollBusinessClock.today)
    expect { described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Same issued physical check verified against payroll item", recipient_verified: true) }
      .to raise_error(described_class::Error, /disabled/)
    expect(NonEmployeeCheckSupersession.count).to eq(0)
  end

  it "accepts exact raw supersession facts as a positive control" do
    assert_valid_raw_record!
  end

  it "preserves whitespace in nonblank employee name parts as display evidence" do
    employee.update!(first_name: "  Example ", middle_name: " \t ", last_name: " Worker  ")
    assert_valid_raw_record!
    evidence = described_class.new(check: check, actor: actor).supersede!(
      payroll_item_id: item.id, reason: "Exact physical check verified against the same employee", recipient_verified: true)
    expect(evidence.verified_facts.fetch("payroll_employee_name")).to eq(employee.full_name)
  end

  it "rejects cross-company evidence at the database boundary" do
    item
    other_company = create(:company, organization: company.organization)
    other_item = create(:payroll_item, company: other_company, employee: create(:employee, company: other_company),
                       pay_period: create(:pay_period, :committed, company: other_company))
    expect { NonEmployeeCheckSupersession.insert_all!([ {
      non_employee_check_id: check.id, payroll_item_id: other_item.id, company_id: company.id,
      user_id: actor.id, reason: "This would incorrectly hide another company's check",
      verified_facts: { recipient_verified: true }, created_at: Time.current
    } ]) }.to raise_error(ActiveRecord::StatementInvalid, /matching company/)
  end

  it "rejects a direct insert with missing verified facts" do
    assert_valid_raw_record!
    expect { NonEmployeeCheckSupersession.insert_all!([ raw_record.merge(verified_facts: {}) ]) }
      .to raise_error(ActiveRecord::StatementInvalid, /recipient attestation/)
  end

  it "rejects a direct insert with a mismatched amount snapshot" do
    assert_valid_raw_record!
    expect { NonEmployeeCheckSupersession.insert_all!([ raw_record.merge(
      verified_facts: verified_facts.merge("standalone_amount" => "999.00")
    ) ]) }.to raise_error(ActiveRecord::StatementInvalid, /amount/)
  end

  it "rejects a direct insert without the matching delivery event" do
    assert_valid_raw_record!
    expect { NonEmployeeCheckSupersession.insert_all!([ raw_record.merge(
      verified_facts: verified_facts.merge("delivery_event_id" => 0)
    ) ]) }.to raise_error(ActiveRecord::StatementInvalid, /delivery evidence/)
  end

  it "rejects a direct insert for an unapproved live company", :unapproved do
    expect { NonEmployeeCheckSupersession.insert_all!([ raw_record ]) }
      .to raise_error(ActiveRecord::StatementInvalid, /rollout approval/)
  end

  it "rejects a direct insert from an unauthorized reviewer" do
    accountant = create(:user, company: company, role: "accountant")
    assert_valid_raw_record!
    expect { NonEmployeeCheckSupersession.insert_all!([ raw_record.merge(user_id: accountant.id) ]) }
      .to raise_error(ActiveRecord::StatementInvalid, /manager or administrator/)
  end

  it "rejects a direct rollout approval from a non-administrator", :unapproved do
    accountant = create(:user, company: company, role: "accountant")
    expect { CheckSupersessionRolloutApproval.insert_all!([ {
      company_id: company.id, approved_by_id: accountant.id,
      reason: "Unauthorized approval must never enable a live company",
      approved_at: Time.current, created_at: Time.current
    } ]) }.to raise_error(ActiveRecord::StatementInvalid, /administrator/)
  end

  describe "demo company supersession without live rollout approval" do
    let(:demo_company) { create_live_demo_company(organization: company.organization) }
    let(:demo_employee) { create(:employee, company: demo_company) }
    let(:demo_period) do
      create(:pay_period, :committed, company: demo_company,
             start_date: Date.new(2026, 5, 1), end_date: Date.new(2026, 5, 15), pay_date: Date.new(2026, 5, 19))
    end
    let(:demo_item) do
      create(:payroll_item, :printed, company: demo_company, pay_period: demo_period, employee: demo_employee,
             check_number: "02045", net_pay: 215, payment_delivery_method: "paper_check")
    end
    let(:demo_check) do
      create(:non_employee_check, :standalone, company: demo_company, check_type: "other",
             payment_period_type: "none", tax_year: nil, tax_month: nil,
             payable_to: demo_employee.full_name, amount: 215, check_number: "2045",
             printed_at: Time.current, payment_method: "check")
    end

    it "completes a full supersession for a flagged demo without rollout approval while still gating real live companies", :unapproved do
      create(:check_event, payroll_item: demo_item, user: actor, event_type: "delivered",
                           effective_on: PayrollBusinessClock.today)

      # Demo companies cannot receive live rollout approvals at model or DB trigger level.
      demo_approval = CheckSupersessionRolloutApproval.new(
        company: demo_company, approved_by: approver,
        reason: "Demo companies must never carry a live rollout approval", approved_at: Time.current
      )
      expect(demo_approval).not_to be_valid
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          CheckSupersessionRolloutApproval.insert_all!([ {
            company_id: demo_company.id, approved_by_id: approver.id,
            reason: "Demo companies must never carry a live rollout approval",
            approved_at: Time.current, created_at: Time.current
          } ])
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /rollout approval requires/)

      # Yet supersession runs end-to-end for a flagged demo without rollout approval.
      evidence = described_class.new(check: demo_check, actor: actor).supersede!(
        payroll_item_id: demo_item.id,
        reason: "Same physical demo check verified against payroll item",
        recipient_verified: true
      )
      expect(evidence).to be_persisted
      expect(demo_check.reload.check_status).to eq("superseded")

      # Paired real live company still refuses supersession without rollout approval.
      create(:check_event, payroll_item: item, user: actor, event_type: "delivered",
                           effective_on: PayrollBusinessClock.today)
      expect {
        described_class.new(check: check, actor: actor).supersede!(
          payroll_item_id: item.id,
          reason: "Same physical live check verified against payroll item",
          recipient_verified: true
        )
      }.to raise_error(NonEmployeeCheckSupersessionService::Error, /approved for rollout/)
    end
  end
end
