# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Remittance due-date reason", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company:, role: "org_admin") }
  let(:employee) { create(:employee, company:) }
  let(:period) do
    create(:pay_period, :committed, company:, start_date: "2026-12-01", end_date: "2026-12-15", pay_date: "2026-12-20")
  end
  let(:authority) { PayrollLiabilityPostingService::RETIREMENT_ADMINISTRATOR }
  let(:audit_scope) { AuditLog.where(company: company, action: "payroll_liability_obligation_due_dates#updated") }
  let(:path) { "/api/v1/admin/payroll_liability_center" }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }

  around { |example| travel_to(Time.utc(2026, 12, 30, 2)) { example.run } }

  before do
    schedule = create(:company_pay_schedule, company:, confirmed_by: actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    create(:payroll_item, company:, pay_period: period, employee:, retirement_payment: 100)
    PayrollLiabilityPostingService.post!(pay_period: period, actor:)
    ModuleSwitch.turn_on!(company, RemittanceEstimateReadiness::KEY, actor:, expected_id: nil,
      checks: { "pay_schedule" => schedule.id, "counting_rule" => "Synthetic approval",
                "earlier_terms" => { authority => "no_earlier_term" } })
  end

  def update_due_date(date, **extras)
    post "#{path}/due_date", headers:, as: :json, params: {
      payroll_liability_obligation: { pay_period_id: period.id, authority:, due_date: date, **extras }
    }
    expect(response).to have_http_status(:ok), response.body
  end

  it "preserves the legacy response bytes, saved row and exact audit metadata with the queue off" do
    record = PayrollLiabilityObligationDueDate.create!(company:, pay_period: period, updated_by: actor,
      authority:, due_date: "2026-12-24")
    baseline = nil
    PayrollLiabilityObligationDueDate.transaction(requires_new: true) do
      update_due_date("2026-12-27")
      baseline = [ response.body, record.reload.attributes, audit_scope.sole.metadata.except("record_changes") ]
      raise ActiveRecord::Rollback
    end
    expect(baseline.last).to eq(
      "changed_fields" => [ "due_date" ],
      "before_values" => { "due_date" => "2026-12-24" },
      "after_values" => { "due_date" => "2026-12-27" },
      "pay_period_id" => period.id
    )

    get "#{path}/due_date_context", headers:, params: { pay_period_id: period.id, authority: }
    expect(response).to have_http_status(:not_found)
    update_due_date("2026-12-27", reason: "Synthetic explanation")
    expect([ response.body, record.reload.attributes, audit_scope.sole.metadata.except("record_changes") ]).to eq(baseline)
  end

  it "adds the optional reason, displayed estimate and switch row ID only for a later date" do
    activation = ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor:, expected_id: nil)
    get "#{path}/due_date_context", headers:, params: { pay_period_id: period.id, authority: }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("estimated_latest_on" => "2026-12-25")

    update_due_date("2026-12-25", reason: "Ignore at the estimate")
    expect(audit_scope.sole.metadata.except("record_changes").keys).to contain_exactly("changed_fields", "before_values", "after_values", "pay_period_id")
    update_due_date("2026-12-27")
    expect(audit_scope.last.metadata).to include("estimated_latest_on" => "2026-12-25", "module_switch_id" => activation.id)
    expect(audit_scope.last.metadata).not_to have_key("reason")
    update_due_date("2026-12-28", reason: "Confirmed recipient instructions")
    expect(audit_scope.last.metadata).to include("estimated_latest_on" => "2026-12-25",
      "module_switch_id" => activation.id, "reason" => "Confirmed recipient instructions")
    expect(PayrollLiabilityObligationDueDate.sole.attributes).not_to have_key("reason")

    expect { update_due_date("2026-12-28", reason: "No change to audit") }.not_to change(audit_scope, :count)
  end

  it "records the estimate the user was shown next to the one computed at save" do
    ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor:, expected_id: nil)
    update_due_date("2026-12-27", reason: "Synthetic explanation", estimate_shown_on: "2026-12-24")
    expect(audit_scope.last.metadata).to include("estimated_latest_on" => "2026-12-25", "estimate_shown_on" => "2026-12-24")

    update_due_date("2026-12-28", estimate_shown_on: "not-a-date")
    expect(audit_scope.last.metadata).not_to have_key("estimate_shown_on")
  end

  it "rejects an over-long reason with the queue on and ignores it with the queue off" do
    long_reason = "x" * 501
    update_due_date("2026-12-27", reason: long_reason)
    expect(audit_scope.sole.metadata).not_to have_key("reason")

    ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor:, expected_id: nil)
    post "#{path}/due_date", headers:, as: :json, params: {
      payroll_liability_obligation: { pay_period_id: period.id, authority:, due_date: "2026-12-28", reason: long_reason }
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(PayrollLiabilityObligationDueDate.sole.due_date).to eq(Date.new(2026, 12, 27))
    expect(audit_scope.count).to eq(1)
  end

  it "still saves the due date when the estimate fails, and says the estimate was unavailable" do
    activation = ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor:, expected_id: nil)
    allow_any_instance_of(RemittanceEstimateProjection).to receive(:rows).and_raise(ActiveRecord::QueryCanceled, "synthetic timeout")

    update_due_date("2026-12-27", reason: "Synthetic explanation")
    expect(PayrollLiabilityObligationDueDate.sole.due_date).to eq(Date.new(2026, 12, 27))
    expect(audit_scope.sole.metadata).to include("estimate_unavailable" => true, "module_switch_id" => activation.id)
    expect(audit_scope.sole.metadata).not_to have_key("reason")
  end
end
