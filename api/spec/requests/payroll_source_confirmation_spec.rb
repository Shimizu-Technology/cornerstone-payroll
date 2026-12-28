# frozen_string_literal: true

require "rails_helper"

# W-F PR 2: "Confirm time for this payroll" (design section 3). A committed run
# held with payroll_source_unconfirmed is confirmed worker by worker as already
# paid or still owed; owed time goes through the existing late-correction plan.
RSpec.describe "Payroll time confirmation", type: :request do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:org_admin) { create(:user, company: company, organization: organization, role: "org_admin", name: "Olive Orgadmin") }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:second) { native_employee!(company, first_name: "Lani", last_name: "Second") }
  let(:former) { native_employee!(company, first_name: "Former", last_name: "Worker") }
  let(:activation) { native_activation!(company, admin) }
  let(:actor) { org_admin }
  let(:url) { "/api/v1/admin/pay_periods/#{period.id}/source_freshness/confirmation" }

  # Two workers paid, committed before anyone had a clock subject; then clock
  # time appears on its dates for one of them and for a former worker left off.
  let(:period) do
    employee
    second
    former
    calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      TenantScope.with_company(company.id) do
        run.payroll_items.create!(company: company, employee: second, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, payment_delivery_method: "paper_check").calculate!
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
    end
  end

  around do |example|
    previous = ENV.fetch("PAYROLL_SOURCE_HOLD_RULE", nil)
    ENV["PAYROLL_SOURCE_HOLD_RULE"] = "on"
    example.run
  ensure
    previous.nil? ? ENV.delete("PAYROLL_SOURCE_HOLD_RULE") : ENV["PAYROLL_SOURCE_HOLD_RULE"] = previous
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { actor }
    allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(company.id)
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
    period
  end

  def shift!(person, date)
    native_shift!(company: company, subject: clock_subject!(company, person), activation: activation, work_date: date)
  end

  def time_on_dates!
    shift!(employee, Date.new(2026, 11, 10))
    shift!(former, Date.new(2026, 11, 12))
    TenantScope.as_system(reason: "spec") { former.update_columns(status: "terminated") }
  end

  def status
    TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
  end

  def confirm!(decisions, key: "confirm-#{SecureRandom.hex(6)}", digest: status.fetch("expected_source_digest"),
    reason: "Checked the timesheets against the paid hours")
    post url, params: { expected_source_digest: digest, reason: reason, idempotency_key: key,
      decisions: decisions.map { |person, decision| { employee_id: person.id, decision: decision } } }, as: :json
  end

  def committed_run!(start_date, end_date, pay_date, person: employee)
    TenantScope.with_company(company.id) do
      run = create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date, status: "draft")
      run.payroll_items.create!(company: company, employee: person, employment_type: "hourly", pay_rate: 20,
        hours_worked: 40, payment_delivery_method: "paper_check").calculate!
      run.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
      lifecycle(run, admin).approve!
      lifecycle(run.reload, admin).commit!
      run.reload
    end
  end

  def queue_eligible
    get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
    response.parsed_body.fetch("items").select { |row| row["source_type"] == "payroll_item" }.map { |row| row["eligible"] }
  end

  def record_plan!(deliver_by)
    TenantScope.with_company(company.id) do
      service = PayrollSourceFreshness.new(period.reload)
      service.record_disposition!(actor: admin, expected_source_digest: service.status_payload.fetch("expected_source_digest"),
        paying_path: "next_regular_payroll", deliver_by: deliver_by, reason: "Pay the owed hours on the next regular payroll")
    end
  end

  describe "before confirming" do
    it "lists every worker with time on the run's dates, including a former worker left off the run" do
      time_on_dates!

      expect(status).to include("state" => "unsealed", "code" => "payroll_source_unconfirmed", "confirm_allowed" => true)
      workers = status.fetch("confirmation_workers")
      expect(workers.map { |row| row["employee_id"] }).to contain_exactly(employee.id, former.id)
      expect(workers.find { |row| row["employee_id"] == former.id })
        .to include("employee_name" => former.full_name, "on_this_payroll" => false, "paid_hours" => "0.0",
          "clocked_hours" => "8.0", "work_dates" => [ "2026-11-12" ])
      expect(workers.find { |row| row["employee_id"] == employee.id }).to include("on_this_payroll" => true)
      expect(queue_eligible).to all(be(false))
    end
  end

  describe "the worker list (3.2)" do
    it "refuses the same reviewed hours when a payable paycheck changes before confirmation" do
      time_on_dates!
      reviewed = status.fetch("expected_source_digest")
      TenantScope.with_company(company.id) do
        period.payroll_items.find_by!(employee_id: employee.id).update_columns(hours_worked: 24)
      end

      confirm!({ employee => "already_paid", former => "already_paid" }, digest: reviewed)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "payroll_source_changed_again", "error" => include("paycheck"))
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    end

    it "omits a reversed paycheck from the worker's paid hours" do
      time_on_dates!
      TenantScope.with_company(company.id) do
        period.payroll_items.find_by!(employee_id: employee.id).update_columns(
          payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Payroll correction")
      end

      worker = status.fetch("confirmation_workers").find { |row| row["employee_id"] == employee.id }
      expect(worker).to include("on_this_payroll" => false, "paid_hours" => "0.0")
    end

    it "shows corrected counted hours, review status, and paid hours from rate buckets" do
      shift = shift!(employee, Date.new(2026, 11, 10))
      former_shift = shift!(former, Date.new(2026, 11, 12))
      undone = native_shift!(company: company, subject: clock_subject!(company, employee), activation: activation,
        work_date: Date.new(2026, 11, 11), status: "working")
      correction = apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: 6)
      TenantScope.with_company(company.id) do
        undone.update_columns(status: "undone", undone_at: undone.clocked_in_at + 10.seconds, undone_action_key: "spec-undo",
          clocked_out_at: undone.clocked_in_at, clock_out_work_date: undone.clock_in_work_date, worked_seconds: 0)
        TimekeepingShiftReviewDecision.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: employee.id, shift: shift,
          module_switch: activation, review_group: correction.review_group, actor_user: admin, decision_number: 1,
          target_source_revision: 1, review_status: "approved", overtime_authorization_status: "not_applicable",
          compensable_worked_seconds: 6 * 3600, reason: "Checked against the schedule", action_key: "spec-approve-1",
          request_fingerprint: "a" * 64, decided_at: Time.current, shift_correction: correction
        )
        # Approved, then corrected: the review is older than the correction.
        TimekeepingShiftReviewDecision.create!(
          company: company, clock_subject: former_shift.clock_subject, employee_id: former.id, shift: former_shift,
          module_switch: activation, review_group: correction.review_group, actor_user: admin, decision_number: 1,
          target_source_revision: 0, review_status: "approved", overtime_authorization_status: "not_applicable",
          compensable_worked_seconds: 8 * 3600, reason: "Checked against the schedule", action_key: "spec-approve-2",
          request_fingerprint: "b" * 64, decided_at: Time.current
        )
        apply_shift_correction!(company: company, shift: former_shift, activation: activation, actor: admin, worked_hours: 7)
        period.payroll_items.find_by!(employee_id: employee.id).update_columns(
          custom_columns_data: { "wage_rate_hours" => [ { "label" => "Base", "regular_hours" => "38", "overtime_hours" => "3.5" } ] }
        )
      end

      workers = status.fetch("confirmation_workers").index_by { |row| row["employee_id"] }
      expect(workers.fetch(employee.id)).to include("clocked_hours" => "6.0", "shift_statuses" => { "approved" => 1 },
        "paid_hours" => "41.5")
      expect(workers.fetch(former.id)).to include("clocked_hours" => "7.0", "shift_statuses" => { "pending" => 1 },
        "paid_hours" => "0.0")
    end
  end

  describe "the setting" do
    it "answers 404 unless PAYROLL_SOURCE_HOLD_RULE is on" do
      time_on_dates!
      digest = status.fetch("expected_source_digest")
      %w[off shadow nonsense].each do |mode|
        ENV["PAYROLL_SOURCE_HOLD_RULE"] = mode
        confirm!({ employee => "already_paid", former => "already_paid" }, digest: digest)
        expect(response).to have_http_status(:not_found)
      end
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    end
  end

  describe "who may confirm" do
    before { time_on_dates! }

    %w[super_admin org_admin].each do |role|
      context "as #{role}" do
        let(:actor) { create(:user, company: company, organization: organization, role: role, name: "Allowed #{role}") }

        it "is allowed" do
          confirm!({ employee => "already_paid", former => "already_paid" })
          expect(response).to have_http_status(:ok)
        end
      end
    end

    %w[admin manager accountant].each do |role|
      context "as #{role}" do
        let(:actor) { create(:user, company: company, organization: organization, role: role, name: "Refused #{role}") }

        it "is refused before any step-up" do
          expect(MfaPolicy).not_to receive(:recently_verified_second_factor?)
          confirm!({ employee => "already_paid", former => "already_paid" })
          expect(response).to have_http_status(:forbidden)
          expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
        end
      end
    end

    context "as an organization admin of another organization" do
      let(:actor) do
        other = create(:organization)
        create(:user, company: create(:company, organization: other), organization: other, role: "org_admin", name: "Other Org")
      end

      it "is refused" do
        confirm!({ employee => "already_paid", former => "already_paid" })
        expect(response).to have_http_status(:forbidden)
        expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
      end
    end

    it "refuses a stale second factor" do
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(false)
      allow(MfaPolicy).to receive(:second_factor_enrolled?).and_return(true)
      confirm!({ employee => "already_paid", former => "already_paid" })
      expect(response).to have_http_status(:forbidden)
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    end

    it "refuses View As and Sign in as" do
      allow_any_instance_of(Api::V1::Admin::PayrollSourceFreshnessController).to receive(:impersonated_session?).and_return(true)
      confirm!({ employee => "already_paid", former => "already_paid" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonated")
    end
  end

  describe "confirming" do
    before { time_on_dates! }

    it "releases printing at once when every worker was already paid, and records an audit row with no names" do
      confirm!({ employee => "already_paid", former => "already_paid" })

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("replayed" => false)
      expect(response.parsed_body["source_freshness"]).to include("state" => "confirmed", "release_allowed" => true,
        "stage" => "release_confirmation")
      seal = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "release_confirmation")
      expect(seal).to have_attributes(sealed_by_id: org_admin.id, confirmation_reason: "Checked the timesheets against the paid hours")
      expect(seal.evidence).to include("scope" => "release", "reviewed_source_digest" => seal.source_digest)
      expect(seal.evidence["worker_decisions"].map { |row| row.slice("employee_id", "decision") })
        .to contain_exactly({ "employee_id" => employee.id, "decision" => "already_paid" },
          { "employee_id" => former.id, "decision" => "already_paid" })
      expect(status.fetch("confirmation")).to include("confirmed_by_name" => org_admin.name)
      expect(queue_eligible).to all(be(true))

      audit = AuditLog.find_by!(action: "payroll_source.release_confirmed", record_id: seal.id)
      expect(audit.metadata).to include("pay_period_id" => period.id, "worker_count" => 2, "already_paid_count" => 2,
        "still_owed_count" => 0, "reason" => "Checked the timesheets against the paid hours")
      expect(audit.metadata.to_json).not_to include(former.last_name)
      expect(audit.metadata.to_json).not_to include(employee.last_name)

      post "/api/v1/admin/pay_periods/#{period.id}/checks/mark_all_printed"
      expect(response).to have_http_status(:ok)
    end

    it "holds owed time until a late-correction plan assigns a payer, then prints" do
      confirm!({ employee => "already_paid", former => "still_owed" })

      expect(response).to have_http_status(:ok)
      current = status
      expect(current).to include("state" => "stale", "code" => "payroll_source_changed", "disposition_allowed" => true)
      expect(current["changes"]).to contain_exactly(include("employee_id" => former.id, "employee_name" => former.full_name,
        "change" => "added"))
      expect(queue_eligible).to all(be(false))

      record_plan!(current.fetch("latest_deliver_by"))
      expect(status).to include("state" => "covered", "release_allowed" => true)
      expect(queue_eligible).to all(be(true))
    end

    it "holds again when time changes after the confirmation" do
      confirm!({ employee => "already_paid", former => "already_paid" })
      expect(queue_eligible).to all(be(true))

      shift!(second, Date.new(2026, 11, 13))
      expect(status).to include("state" => "stale", "code" => "payroll_source_changed")
      expect(queue_eligible).to all(be(false))
    end

    it "keeps the confirmation, the wide scope and the fence after the setting goes back to off" do
      confirm!({ employee => "already_paid", former => "already_paid" })
      ENV["PAYROLL_SOURCE_HOLD_RULE"] = "off"
      expect(queue_eligible).to all(be(true))

      # The former worker is outside subjects_scope, but the confirmation compares the wide scope.
      shift!(former, Date.new(2026, 11, 14))
      expect(queue_eligible).to all(be(false))
      TenantScope.with_company(company.id) do
        expect { ApplicationRecord.transaction { PayrollSourceFreshness.fence_release!(PayPeriod.find(period.id)) } }
          .to raise_error(PayrollSourceFreshness::StaleError) { |e| expect(e.code).to eq("payroll_source_changed") }
      end
    end
  end

  describe "requests that are refused" do
    before { time_on_dates! }

    it "replays the same request, and refuses a reused key with a different request" do
      reviewed = status.fetch("expected_source_digest")
      confirm!({ employee => "already_paid", former => "already_paid" }, key: "same-key-123", digest: reviewed)
      first_id = response.parsed_body["confirmation_id"]
      audit_rows = AuditLog.where("action LIKE ?", "%confirm%").count
      confirm!({ employee => "already_paid", former => "already_paid" }, key: "same-key-123", digest: reviewed)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("confirmation_id" => first_id, "replayed" => true)
      # A replay writes no audit row of its own.
      expect(AuditLog.where("action LIKE ?", "%confirm%").count).to eq(audit_rows)

      confirm!({ employee => "already_paid", former => "still_owed" }, key: "same-key-123", digest: reviewed)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("idempotency_key_reused")
    end

    it "refuses a second confirmation" do
      digest = status.fetch("expected_source_digest")
      confirm!({ employee => "already_paid", former => "already_paid" }, digest: digest)
      confirm!({ employee => "already_paid", former => "already_paid" }, digest: digest)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("payroll_time_already_confirmed")
      expect(PayrollSourceSeal.where(pay_period_id: period.id).count).to eq(1)
    end

    it "refuses when time changed since the list was loaded" do
      digest = status.fetch("expected_source_digest")
      shift!(second, Date.new(2026, 11, 13))
      confirm!({ employee => "already_paid", former => "already_paid" }, digest: digest)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("payroll_source_changed_again")
    end

    it "refuses a missing worker, an unknown worker, a bad decision and a short reason" do
      confirm!({ employee => "already_paid" })
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "decisions_mismatch" ])
      confirm!({ employee => "already_paid", former => "already_paid", second => "already_paid" })
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "decisions_mismatch" ])
      confirm!({ employee => "maybe", former => "already_paid" })
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "invalid_decisions" ])
      confirm!({ employee => "already_paid", former => "already_paid" }, reason: "too short")
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "invalid_reason" ])
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    end

    it "refuses malformed decisions with invalid_decisions, not a server error" do
      base = { expected_source_digest: status.fetch("expected_source_digest"), reason: "Checked the timesheets against the paid hours" }
      [
        [ 1, "already_paid" ],
        [ [ employee.id, "already_paid" ] ],
        { employee_id: employee.id, decision: "already_paid" },
        "already_paid",
        [ { employee_id: { "nested" => 1 }, decision: "already_paid" } ]
      ].each_with_index do |decisions, index|
        post url, params: base.merge(idempotency_key: "malformed-#{index}-key", decisions: decisions), as: :json
        expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "invalid_decisions" ]), decisions.inspect
      end
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    end

    it "refuses a run paid from native time (3.5)" do
      TenantScope.with_company(company.id) do
        period.payroll_items.first.update_columns(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)
      end
      confirm!({ employee => "already_paid", former => "already_paid" })
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "payroll_source_missing_seal" ])
    end
  end

  it "refuses a run with nothing to confirm" do
    shift!(employee, Date.new(2026, 11, 25))
    confirm!({ employee => "already_paid" }, digest: "0" * 64)
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "nothing_to_confirm" ])
  end

  it "refuses a commit-sealed run, and the database refuses a confirmation beside a commit seal" do
    shift!(employee, Date.new(2026, 12, 3))
    sealed = committed_run!(Date.new(2026, 12, 2), Date.new(2026, 12, 15), Date.new(2026, 12, 18))
    post "/api/v1/admin/pay_periods/#{sealed.id}/source_freshness/confirmation", as: :json, params: {
      expected_source_digest: "0" * 64, reason: "Checked the timesheets against the paid hours", idempotency_key: "sealed-run-1",
      decisions: [ { employee_id: employee.id, decision: "already_paid" } ]
    }
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 422, "confirmation_not_allowed" ])

    commit = PayrollSourceSeal.find_by!(pay_period_id: sealed.id, stage: "commit")
    expect do
      TenantScope.with_company(company.id) do
        PayrollSourceSeal.create!(commit.attributes.except("id", "created_at").merge("stage" => "release_confirmation",
          "confirmation_reason" => "Checked the timesheets against the paid hours", "idempotency_key" => "db-guard-1",
          "request_fingerprint" => "a" * 64))
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /commit time record/)
  end

  it "lets an owed decision on a run several periods old be planned and printed (late deadline)" do
    old = committed_run!(Date.new(2026, 9, 30), Date.new(2026, 10, 13), Date.new(2026, 10, 16))
    shift!(employee, Date.new(2026, 10, 5))
    current = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(old.reload).status_payload }
    # Its original payday is the next regular run's (Nov 20, already committed), so
    # before confirmation the deadline is that date (row 3).
    expect(current).to include("code" => "payroll_source_unconfirmed", "latest_deliver_by" => "2026-11-20")

    post "/api/v1/admin/pay_periods/#{old.id}/source_freshness/confirmation", as: :json, params: {
      expected_source_digest: current.fetch("expected_source_digest"), reason: "These hours were never paid on that run",
      idempotency_key: "old-run-owed-1", decisions: [ { employee_id: employee.id, decision: "still_owed" } ]
    }
    expect(response).to have_http_status(:ok)

    planned = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(old.reload).status_payload }
    # Confirmed, and the payroll that set the original payday is committed, so no
    # regular payroll can meet Nov 20 (row 2): Nov 20 stepped to at least Nov 25.
    expect(planned.fetch("latest_deliver_by")).to eq("2026-12-04")
    TenantScope.with_company(company.id) do
      service = PayrollSourceFreshness.new(old.reload)
      service.record_disposition!(actor: admin, expected_source_digest: planned.fetch("expected_source_digest"),
        paying_path: "next_regular_payroll", deliver_by: planned.fetch("latest_deliver_by"),
        reason: "Pay the owed October hours on the next regular payroll")
    end
    final = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(old.reload).status_payload }
    expect(final).to include("state" => "covered", "release_allowed" => true)
  end

  it "is refused in a test workspace and allowed in a demo" do
    blocked = TestWorkspaceSafetyPolicy::BLOCKED_ACTIONS.fetch("api/v1/admin/payroll_source_freshness")
    demo = TestWorkspaceSafetyPolicy::DEMO_ALLOWED_ACTIONS.fetch("api/v1/admin/payroll_source_freshness")
    expect(blocked).to include("create_confirmation")
    expect(demo).to include("create_confirmation")
  end
end
