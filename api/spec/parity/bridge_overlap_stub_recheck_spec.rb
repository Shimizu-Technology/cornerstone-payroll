# frozen_string_literal: true

require_relative "parity_helper"

# Regression from the Claude Opus re-check of PR #796 round 3: a re-decision after an
# edit retires the active decision must still mark stubs printed under it due.
RSpec.describe "Bridge overlap decisions and posted stub rechecks", type: :request do
  include Parity::ParityContext

  let(:fixture_scenarios) { [ :prior_provider_ytd ] }

  def recheck!(key, days: 1)
    TenantScope.as_system(reason: "Parity stub recheck") do
      EmployeeDocuments::PostPayStub.new(fixture.items.fetch(key).reload, now: Parity::FixtureBuilder::POSTING_NOW + days.days).call
    end
  end

  def printed_gross(item)
    PayStubGenerator.new(item.reload, employee_copy: true).statement.dig(:ytd, :gross).to_d.round(2)
  end

  def overlap_run!
    employee = fixture.employees.fetch(:prior_provider_ytd)
    period = PayPeriod.new(company: fixture.company, status: "approved", start_date: Date.new(2025, 12, 25),
      end_date: Date.new(2026, 1, 7), pay_date: Date.new(2026, 1, 9))
    period.save!(validate: false)
    item = period.payroll_items.build(company: fixture.company, employee: employee, employment_type: "hourly",
      pay_rate: BigDecimal("22.00"), hours_worked: BigDecimal("40.00"), payment_delivery_method: "direct_deposit")
    PayrollCalculator.for(employee, item).calculate
    item.save!
    allow_any_instance_of(PayPeriod).to receive(:starts_after_historical_ytd_boundary)
    TenantScope.with_company(fixture.company.id) { PayPeriodLifecycleService.new(pay_period: period, actor: fixture.staff_user).commit! }
    item.reload
  end

  def overlap = PayrollBridgeOverlap.new(company_id: fixture.company.id, year: 2026).call.sole

  def resolve!(disposition)
    o = overlap
    input = {
      payroll_item_id: o.payroll_item.id, historical_import_batch_id: o.batch_id,
      historical_ytd_bridge_id: o.bridge.id, bridge_revision: o.bridge.revision,
      evidence_digest: o.decision_digest, supersedes_id: o.latest_decision&.id,
      disposition: disposition, reason: "Reviewed synthetic bank records.",
      reviewed_paycheck_ids: disposition == "distinct" ? o.reviewed_paycheck_ids : [],
      historical_paycheck_id: disposition == "duplicate" ? fixture.qb_records.fetch(:paycheck).id : nil
    }
    PayrollBridgeOverlapRecorder.new(company: fixture.company, year: 2026, input: input).call { fixture.staff_user }
  end

  it "rechecks a stub posted under a decision that an edit later retired" do
    item = overlap_run!
    key = :prior_provider_ytd_p2
    document = fixture.ensure_stub_posted!(key)
    document.update_columns(payroll_facts_checked_at: Time.current)

    resolve!("distinct")
    revised = recheck!(key)
    expect(revised.revision).to eq(2)
    included = printed_gross(fixture.items.fetch(key))

    # An edit that retires the head without refreshing stubs (e.g. check number correction)
    item.update_columns(check_date: item.pay_period.pay_date)
    expect(overlap).to be_pending

    resolve!("duplicate")
    expect(overlap.active_decision.disposition).to eq("duplicate")
    live = printed_gross(fixture.items.fetch(key))
    expect(live).not_to eq(included)
    expect(revised.reload.payroll_facts_checked_at).to be_nil, "posted stub prints #{included}, live is #{live}, but stub is not due"
  end
end
