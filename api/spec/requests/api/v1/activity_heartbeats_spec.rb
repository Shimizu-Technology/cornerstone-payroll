# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Activity heartbeats", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Harbor Services") }
  let(:company) { create(:company, organization: organization, name: "Acme Bakery") }
  let(:other_company) { create(:company, organization: organization, name: "Pacific Cafe") }
  let(:staff) { create(:user, company: company, organization: organization, role: :manager, name: "Alex Rivera") }
  let(:client_user) do
    user = create(:user, company: company, organization: organization, role: :client, name: "Sam Chen")
    CompanyAssignment.create!(user: user, company: company)
    user
  end
  let(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4), status: "draft")
  end
  let(:other_pay_period) do
    create(:pay_period, company: other_company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4), status: "draft")
  end
  let(:actor) { staff }

  before do
    CompanyAssignment.create!(user: staff, company: company)
    allow_any_instance_of(Api::V1::ActivityHeartbeatsController).to receive(:current_user) { actor }
  end

  it "records privacy-safe presence and daily area rollups and throttles repeated writes" do
    travel_to Time.zone.parse("2026-11-30 09:00:00 +1000") do
      post "/api/v1/activity/heartbeat",
        params: { area: "pay_run_detail", company_id: company.id, pay_period_id: pay_period.id },
        as: :json

      expect(response).to have_http_status(:no_content)
      staff.reload
      expect(staff.last_active_area).to eq("pay_run_detail")
      expect(staff.last_active_company_id).to eq(company.id)
      expect(staff.last_active_pay_period_id).to eq(pay_period.id)
      expect(staff.last_active_at).to be_within(1.second).of(Time.current)
      expect(AuditLog.count).to eq(0)

      daily = UserDailyActivity.for_organization(organization.id).find_by!(user: staff, area: "pay_run_detail")
      expect(daily.role_group).to eq("staff")
      expect(daily.hit_count).to eq(1)
      expect(daily.activity_date).to eq(Date.new(2026, 11, 30))

      # Same context within 2 minutes is throttled (no DB write).
      travel 45.seconds
      post "/api/v1/activity/heartbeat",
        params: { area: "pay_run_detail", company_id: company.id, pay_period_id: pay_period.id },
        as: :json
      expect(response).to have_http_status(:no_content)
      expect(daily.reload.hit_count).to eq(1)

      # Context change after 15 seconds updates presence and records the new area.
      post "/api/v1/activity/heartbeat",
        params: { area: "employees", company_id: company.id },
        as: :json
      expect(response).to have_http_status(:no_content)
      staff.reload
      expect(staff.last_active_area).to eq("employees")
      expect(staff.last_active_pay_period_id).to be_nil
      expect(UserDailyActivity.for_organization(organization.id).find_by!(user: staff, area: "employees").hit_count).to eq(1)

      # Same context after 2 minutes refreshes timestamp and increments hit count.
      travel 3.minutes
      post "/api/v1/activity/heartbeat",
        params: { area: "employees", company_id: company.id },
        as: :json
      expect(response).to have_http_status(:no_content)
      expect(UserDailyActivity.for_organization(organization.id).find_by!(user: staff, area: "employees").hit_count).to eq(2)
    end
  end

  it "prevents concurrent tabs from racing the throttle and rolls back presence if rollup fails" do
    travel_to Time.zone.parse("2026-11-30 09:00:00 +1000") do
      # Load two stale copies simulating two concurrent browser tabs reading the same user row.
      tab_one_user = User.find(staff.id)
      tab_two_user = User.find(staff.id)

      expect(tab_one_user.record_presence_heartbeat!(area: "employees", company_id: company.id)).to be(true)
      expect(tab_two_user.record_presence_heartbeat!(area: "employees", company_id: company.id)).to be(false)

      daily = UserDailyActivity.for_organization(organization.id).find_by!(user: staff, area: "employees")
      expect(daily.hit_count).to eq(1)

      # Rollback atomicity: if the daily rollup write raises, users.last_active_* must roll back too.
      travel 3.minutes
      allow(UserDailyActivity).to receive(:record_hit!).and_raise(ActiveRecord::StatementInvalid, "simulated rollup failure")

      expect do
        staff.reload.record_presence_heartbeat!(area: "reports", company_id: company.id)
      end.to raise_error(ActiveRecord::StatementInvalid)

      staff.reload
      expect(staff.last_active_area).to eq("employees")
      expect(UserDailyActivity.for_organization(organization.id).where(user: staff, area: "reports")).to be_empty
    end
  end

  it "sanitizes unknown areas and refuses unauthorized company or pay period IDs" do
    allow_any_instance_of(Api::V1::ActivityHeartbeatsController).to receive(:current_user).and_return(client_user)

    post "/api/v1/activity/heartbeat",
      params: {
        area: "/employees?ssn=123-45-6789&gross=5000",
        company_id: other_company.id,
        pay_period_id: other_pay_period.id
      },
      as: :json

    expect(response).to have_http_status(:no_content)
    client_user.reload
    expect(client_user.last_active_area).to eq("other")
    expect(client_user.last_active_company_id).to be_nil
    expect(client_user.last_active_pay_period_id).to be_nil

    # Client user on dashboard maps to client_portal_home and cannot attach another company's pay period.
    travel 30.seconds do
      post "/api/v1/activity/heartbeat",
        params: { area: "dashboard", company_id: company.id, pay_period_id: other_pay_period.id },
        as: :json
      expect(response).to have_http_status(:no_content)
      client_user.reload
      expect(client_user.last_active_area).to eq("client_portal_home")
      expect(client_user.last_active_company_id).to eq(company.id)
      expect(client_user.last_active_pay_period_id).to be_nil
    end
  end

  it "ignores portal_employee heartbeats without writing" do
    portal_emp = create(:user, company: company, organization: organization, role: :portal_employee, name: "Worker Fixture")
    allow_any_instance_of(Api::V1::ActivityHeartbeatsController).to receive(:current_user).and_return(portal_emp)

    post "/api/v1/activity/heartbeat", params: { area: "dashboard", company_id: company.id }, as: :json
    expect(response).to have_http_status(:no_content)
    expect(portal_emp.reload.last_active_area).to be_nil
    expect(UserDailyActivity.for_organization(organization.id).where(user: portal_emp)).to be_empty
  end

  it "ignores time_supervisor heartbeats without writing" do
    supervisor = create(:user, company: company, organization: organization, role: :time_supervisor, name: "Supervisor Fixture")
    allow_any_instance_of(Api::V1::ActivityHeartbeatsController).to receive(:current_user).and_return(supervisor)

    post "/api/v1/activity/heartbeat", params: { area: "dashboard", company_id: company.id }, as: :json
    expect(response).to have_http_status(:no_content)
    expect(supervisor.reload.last_active_area).to be_nil
    expect(UserDailyActivity.for_organization(organization.id).where(user: supervisor)).to be_empty
  end
end
