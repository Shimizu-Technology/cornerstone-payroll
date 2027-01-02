# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin Payroll time apply (p2.11 / #852)", type: :request do
  include EmployeeLinkHelpers
  include NativeTimePayFixture
  include OwnershipFenceStub
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p211_admin")
  end
  let(:setup) { native_pay_setup!(company, admin) }
  let(:employee) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana") }
  let(:period) { native_pay_period!(company) }
  let(:path) { "/api/v1/admin/pay_periods/#{period.id}/native_time_pay" }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup,
      dates: (7..11).map { |day| Date.new(2026, 12, day) })
  end

  def headers(user, target_company: company)
    { "X-Company-Id" => target_company.id.to_s, "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json" }.merge(bearer(user.clerk_id))
  end

  def reviewed_digest
    post "/api/v1/admin/pay_periods/#{period.id}/native_hours_preview", headers: headers(admin)
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("manifest", "manifest_digest")
  end

  def apply!(digest, key: "apply-#{SecureRandom.hex(6)}", user: admin)
    post path, params: { idempotency_key: key, expected_manifest_digest: digest }.to_json, headers: headers(user)
  end

  it "keeps a preview-only company preview-only and every other path unchanged" do
    get path, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["native_time_pay"]).to eq("enabled" => false, "reason" => "not_authorized_for_period")

    get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
    expect(response.parsed_body.dig("pay_period", "native_hours_preview_available")).to be(true)
    expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(false)

    apply!(reviewed_digest)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("not_authorized_for_period")
    expect(PayrollItem.unscoped.where(pay_period_id: period.id)).to be_empty
  end

  it "applies, replays and refuses a stale review for an authorized dated company" do
    authorize_native_pay!(company, admin)
    get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
    expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(true)

    digest = reviewed_digest
    apply!(digest, key: "apply-request-0001")
    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to include("no-store")
    body = response.parsed_body
    expect(body["replayed"]).to be(false)
    expect(body.dig("application", "manifest_digest")).to eq(digest)
    expect(body.dig("application", "lines")).to contain_exactly(include("employee_id" => employee.id, "outcome" => "applied",
      "regular_hours" => "40.0", "overtime_hours" => "0.0", "day_count" => 5))
    expect(body.dig("native_time_pay", "latest_application", "id")).to eq(body.dig("application", "id"))

    apply!(digest, key: "apply-request-0001")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replayed"]).to be(true)

    apply!("0" * 64)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "stale_manifest")
    expect(response.parsed_body.dig("details", "current_manifest_digest")).to eq(digest)

    item = TenantScope.with_company(company.id) { PayrollItem.find_by!(pay_period_id: period.id, employee_id: employee.id) }
    put "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}",
      params: { payroll_item: { hours_worked: 12 } }.to_json, headers: headers(admin)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("hours_source_conflict")
    expect(response.parsed_body.dig("hours_source_conflict", "can_replace")).to be(false)
    expect(item.reload.hours_worked.to_d).to eq(40)
  end

  it "shows the pay period's Payroll time flag only while a recorded ownership fence says native_active" do
    authorize_native_pay!(company, admin)
    period

    %w[legacy_only activating_native rolling_back_to_legacy].each do |state|
      stub_ownership_fence!(state)
      get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(false), state
      get path, headers: headers(admin)
      expect(response.parsed_body.dig("native_time_pay", "reason")).to eq("ownership_fence_not_native")
    end

    # No fence row: allowed without an active external source, refused with one.
    stub_ownership_fence!(nil)
    get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
    expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(true)
    # Stubbed: a demo company can't hold a source row.
    allow(Timekeeping::NativePayApply).to receive(:external_source_active?).and_return(true)
    get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
    expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(false)
    allow(Timekeeping::NativePayApply).to receive(:external_source_active?).and_call_original

    # Native active before the effective date (legacy / boundary-spanning) stays unavailable.
    [ period.end_date + 1.day, period.start_date + 7.days ].each do |future_effective_on|
      stub_ownership_fence!("native_active", effective_on: future_effective_on)
      get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
      expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(false)
      get path, headers: headers(admin)
      expect(response.parsed_body.dig("native_time_pay", "reason")).to eq("period_not_native_owned")
    end

    stub_ownership_fence!("native_active", effective_on: period.start_date)
    get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(admin)
    expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(true)
    get path, headers: headers(admin)
    expect(response.parsed_body.dig("native_time_pay", "enabled")).to be(true)
  end

  it "returns the hours source choice when the run already has other hours" do
    authorize_native_pay!(company, admin)
    TenantScope.with_company(company.id) do
      period.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: 20,
        hours_worked: 30, hours_source_key: "manual", payment_delivery_method: "paper_check")
    end

    apply!(reviewed_digest)

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("hours_source_conflict")
    expect(response.parsed_body["hours_source_conflict"]).to include("saved_source" => "Manual entry",
      "incoming_source" => "Payroll time", "can_replace" => true)
  end

  it "refuses support sessions" do
    authorize_native_pay!(company, admin)
    digest = reviewed_digest

    allow_any_instance_of(Api::V1::Admin::NativeTimePayApplicationsController)
      .to receive(:impersonated_session?).and_return(true)
    apply!(digest)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["error"]).to include("Exit Sign in as")
    allow_any_instance_of(Api::V1::Admin::NativeTimePayApplicationsController)
      .to receive(:impersonated_session?).and_call_original

    expect(PayrollItem.unscoped.where(pay_period_id: period.id)).to be_empty
  end

  # Whoever may run this client's payroll applies its hours, every group's.
  # Nobody else gets in, and no time is approved, denied or edited this way.
  describe "who may check and apply hours" do
    let(:home) { create(:company, organization: organization, name: "Other Client", payroll_environment: "live") }

    def staff!(role, companies: [ company ], firm: organization, base: home, granted_by: admin, **attrs)
      user = create(:user, role: role, organization: firm, company: base, explicit_company_assignments: true,
        clerk_id: "user_p412_#{role}_#{SecureRandom.hex(4)}", **attrs)
      companies.each { |target| CompanyAssignment.create!(user: user, company: target, granted_by: granted_by) }
      user
    end

    def preview!(user)
      post "/api/v1/admin/pay_periods/#{period.id}/native_hours_preview", headers: headers(user)
    end

    def expect_refused(user)
      digest = reviewed_digest
      preview!(user)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/pay_periods/#{period.id}/native_hours_preview", headers: headers(user)
      expect(response).to have_http_status(:forbidden)
      get path, headers: headers(user)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("native_time_pay")
      apply!(digest, user: user)
      expect(response).to have_http_status(:forbidden)
      expect(PayrollItem.unscoped.where(pay_period_id: period.id)).to be_empty
    end

    before do
      authorize_native_pay!(company, admin)
      allow(DemoOutbound).to receive(:listed?).and_return(true)
      allow(DemoOutbound).to receive(:allowed?).and_return(true)
    end

    %i[manager accountant].each do |role|
      it "lets a firm #{role} assigned to the client apply every group's hours without reviewing any" do
        other_group = TenantScope.with_company(company.id) do
          TimekeepingReviewGroup.create!(company: company, name: "Ramp", code: "RAMP", status: "active", created_by_user: admin)
        end
        ben = native_pay_employee!(company, admin, other_group, first_name: "Ben")
        approved_native_shifts!(company: company, employee: ben, admin: admin, setup: setup.merge(group: other_group),
          dates: [ Date.new(2026, 12, 8) ])
        user = staff!(role)

        preview!(user)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["employees"].map { |row| row["employee_id"] }).to contain_exactly(employee.id, ben.id)
        digest = response.parsed_body.dig("manifest", "manifest_digest")
        get "/api/v1/admin/pay_periods/#{period.id}", headers: headers(user)
        expect(response.parsed_body.dig("pay_period", "native_time_pay_available")).to be(true)
        get path, headers: headers(user)
        expect(response.parsed_body.dig("native_time_pay", "enabled")).to be(true)
        apply!(digest, user: user)
        expect(response).to have_http_status(:created)
        expect(response.parsed_body.dig("application", "lines").map { |line| line["employee_id"] }).to contain_exactly(employee.id, ben.id)
      end

      it "gives that #{role} no power over a shift" do
        user = staff!(role)
        shift = native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: Date.new(2026, 12, 15))
        reviews = "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}"
        token = { expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: "x" }

        get reviews, headers: headers(user)
        expect(response).to have_http_status(:forbidden)
        %w[approved denied].each do |status|
          post "#{reviews}/decisions", headers: headers(user),
            params: token.merge(review_status: status, reason: "Not mine to decide", action_key: "p412-#{status}").to_json
          expect(response).to have_http_status(:forbidden)
        end
        post "#{reviews}/corrections", headers: headers(user), params: token.merge(reason: "Not mine to edit", action_key: "p412-edit",
          corrected_clocked_in_at: shift.clocked_in_at.iso8601(6), corrected_clocked_out_at: (shift.clocked_out_at - 1.hour).iso8601(6),
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0).to_json
        expect(response).to have_http_status(:forbidden)
        TenantScope.with_company(company.id) do
          expect(TimekeepingShiftReviewDecision.where(shift_id: shift.id)).to be_empty
          expect(TimekeepingShiftCorrection.where(shift_id: shift.id)).to be_empty
        end
      end
    end

    it "refuses another firm's staff" do
      firm = create(:organization)
      client = create(:company, organization: firm, name: "Their Client", payroll_environment: "live")
      theirs = staff!(:org_admin, firm: firm, base: client, companies: [])
      [ theirs, *%i[manager accountant].map { |role| staff!(role, firm: firm, base: client, companies: [ client ], granted_by: theirs) } ]
        .each { |user| expect_refused(user) }
    end

    it "refuses this firm's staff who aren't assigned to the client" do
      [ :manager, :accountant ].each { |role| expect_refused(staff!(role, companies: [ home ])) }
    end

    it "never answers for another company's pay period" do
      elsewhere = TenantScope.with_company(home.id) do
        create(:pay_period, company: home, start_date: NativeTimePayFixture::PERIOD_START, end_date: NativeTimePayFixture::PERIOD_END,
          pay_date: NativeTimePayFixture::PAY_DATE, status: "draft")
      end
      user = staff!(:manager)
      get "/api/v1/admin/pay_periods/#{elsewhere.id}/native_hours_preview", headers: headers(user)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/admin/pay_periods/#{elsewhere.id}/native_time_pay", headers: headers(user)
      expect(response).to have_http_status(:not_found)
    end

    it "refuses a supervisor who reviews a group here" do
      supervisor = create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_p412_supervisor")
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: setup[:group], user: supervisor,
          assigned_by_user: admin, assigned_at: Time.current, status: "active")
      end
      expect_refused(supervisor)
    end

    it "refuses the client's own manager and view-only logins, and an employee" do
      manager = staff!(:client, base: company)
      viewer = staff!(:client, base: company, client_access_level: "viewer")
      worker = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_p412_worker")
      [ manager, viewer, worker ].each { |user| expect_refused(user) }
    end
  end

  it "answers 404 when the phone clock is off or the company is not a demo company" do
    authorize_native_pay!(company, admin)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin,
        expected_id: setup[:activation].id, reason: "Switch off the rehearsal")
    end

    get path, headers: headers(admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")
    apply!("a" * 64)
    expect(response).to have_http_status(:not_found)

    real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
    real_period = TenantScope.with_company(real.id) do
      create(:pay_period, company: real, start_date: NativeTimePayFixture::PERIOD_START,
        end_date: NativeTimePayFixture::PERIOD_END, pay_date: NativeTimePayFixture::PAY_DATE, status: "draft")
    end
    post "/api/v1/admin/pay_periods/#{real_period.id}/native_time_pay",
      params: { idempotency_key: "apply-real-0001", expected_manifest_digest: "a" * 64 }.to_json,
      headers: headers(admin, target_company: real)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  it "answers the availability check with the same refusals as applying, and never caches a refusal" do
    authorize_native_pay!(company, admin)
    apply!(reviewed_digest)
    expect(response).to have_http_status(:created)

    allow_any_instance_of(Api::V1::Admin::NativeTimePayApplicationsController)
      .to receive(:impersonated_session?).and_return(true)
    get path, headers: headers(admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["error"]).to include("Exit Sign in as")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  describe "calculating payroll after Payroll time was applied" do
    def run_payroll!
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: {}.to_json, headers: headers(admin)
    end

    def item_for(worker)
      TenantScope.with_company(company.id) { PayrollItem.find_by!(pay_period_id: period.id, employee_id: worker.id) }
    end

    before { ensure_verified_test_tax_years(2026) }

    it "keeps the applied manifest evidence on the paycheck" do
      authorize_native_pay!(company, admin)
      apply!(reviewed_digest)
      expect(response).to have_http_status(:created)
      before_snapshot = item_for(employee).timekeeping_context_snapshot
      expect(before_snapshot).to include("hours_source" => "payroll_time", "manifest_digest" => be_present,
        "native_time_pay_authorization_id" => be_present, "applied_at" => be_present)

      run_payroll!

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_blank
      item = item_for(employee)
      expect(item.timekeeping_context_snapshot).to eq(before_snapshot)
      expect(item).to have_attributes(hours_source_key: "payroll_time", timekeeping_source: "native_time")
      expect(item.hours_worked.to_d).to eq(40)
      expect(item.gross_pay.to_d).to eq(800)
    end

    it "calculates a worker whose Payroll time was removed as an ordinary empty paycheck" do
      authorize_native_pay!(company, admin)
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben")
      approved_native_shifts!(company: company, employee: ben, admin: admin, setup: setup,
        dates: (7..11).map { |day| Date.new(2026, 12, day) })
      apply!(reviewed_digest)
      expect(response).to have_http_status(:created)
      exclusion = TenantScope.with_company(company.id) do
        PayPeriodExcludedEmployee.create!(pay_period: period, employee: ben, reason: "Paid separately", excluded_by: admin)
      end
      apply!(reviewed_digest)
      expect(response).to have_http_status(:created)
      expect(item_for(ben)).to have_attributes(hours_source_key: nil, timekeeping_source: nil, hours_worked: 0)
      TenantScope.with_company(company.id) { exclusion.destroy! }

      run_payroll!

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_blank
      expect(response.parsed_body.dig("results", "skipped")).to contain_exactly(
        include("employee_id" => ben.id, "reason" => "No payroll activity")
      )
      expect(item_for(employee).hours_source_key).to eq("payroll_time")
    end
  end
end
