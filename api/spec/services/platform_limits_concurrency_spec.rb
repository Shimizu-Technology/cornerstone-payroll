# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Platform staff seat limit and client limit Postgres concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @token = SecureRandom.hex(4)

    TenantScope.as_system(reason: "Create p1.08 concurrency fixtures") do
      @organization = create(:organization, name: "Concurrency Firm #{@token}", slug: "p108-conc-#{@token}", client_limit: 2)
      @primary_company = create(:company, organization: @organization, name: "Concurrency HQ #{@token}", active: true)
      @organization.update!(primary_company: @primary_company)

      @super_admin = create(
        :user,
        organization: @organization,
        company: @primary_company,
        role: "super_admin",
        email: "p108-conc-super-#{@token}@example.test",
        name: "Concurrency Super Admin"
      )
      @org_admin = create(
        :user,
        organization: @organization,
        company: @primary_company,
        role: "org_admin",
        email: "p108-conc-admin-#{@token}@example.test",
        name: "Concurrency Org Admin"
      )

      PlatformEntitlements::InitialAssigner.new(actor: @super_admin, reason: "Concurrency spec setup").assign_organization!(
        organization: @organization,
        enforcement_mode: "enforced",
        limits: { client_limit: 2, staff_seat_limit: 2 }
      )
    end

    allow_any_instance_of(Api::V1::Admin::UsersController)
      .to receive(:create_clerk_invitation)
      .and_return({ success: false, error: "Clerk API not configured" })
    allow_any_instance_of(Api::V1::Admin::OrganizationsController)
      .to receive(:invite_user)
      .and_return({ success: false, error: "Clerk API not configured" })
  end

  after do
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @organization
      TenantScope.as_system(reason: "Clean up p1.08 concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            org_id = @organization.id
            company_ids = Company.where(organization_id: org_id).pluck(:id)
            user_ids = User.where(organization_id: org_id).pluck(:id)

            CompanyAssignment.where(user_id: user_ids).delete_all
            CompanyAssignment.where(company_id: company_ids).delete_all
            CompanyEntitlement.where(organization_id: org_id).delete_all
            OrganizationEntitlement.where(organization_id: org_id).delete_all
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: org_id).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
            Organization.where(id: org_id).update_all(primary_company_id: nil)
            User.where(organization_id: org_id).delete_all
            FinanceBook.where(organization_id: org_id).delete_all
            Company.where(organization_id: org_id).delete_all
            Organization.where(id: org_id).delete_all
          end
        end
      end
    end
  end

  def stub_actor_by_header!(controller_class)
    allow_any_instance_of(controller_class).to receive(:current_user) do |controller|
      User.find(controller.request.headers["X-Test-Actor-Id"].to_i)
    end
    allow_any_instance_of(controller_class).to receive(:current_user_id) do |controller|
      controller.request.headers["X-Test-Actor-Id"].to_i
    end
  end

  def run_concurrently(&block_pair)
    ready = Queue.new
    go = Queue.new
    tasks = block_pair.call

    threads = tasks.map do |task|
      Thread.new do
        pool.with_connection do
          ready << true
          Timeout.timeout(10) { go.pop }
          task.call
        end
      end
    end
    @workers.concat(threads)

    tasks.size.times { Timeout.timeout(10) { ready.pop } }
    tasks.size.times { go << true }

    threads.map { |t| Timeout.timeout(15) { t.value } }
  end

  it "prevents concurrent POST /api/v1/admin/users requests from bypassing staff_seat_limit" do
    stub_actor_by_header!(Api::V1::Admin::UsersController)

    # 1 active billable seat is occupied (@org_admin); staff_seat_limit is 2 -> 1 seat left.
    results = run_concurrently do
      [
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/users",
            params: { user: { email: "race-user-a-#{@token}@example.test", name: "Race A", role: "accountant", company_ids: [ @primary_company.id ] } },
            headers: { "X-Company-Id" => @primary_company.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        },
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/users",
            params: { user: { email: "race-user-b-#{@token}@example.test", name: "Race B", role: "manager", company_ids: [ @primary_company.id ] } },
            headers: { "X-Company-Id" => @primary_company.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        }
      ]
    end

    statuses = results.map(&:first).sort
    expect(statuses).to eq([ 201, 422 ])
    rejected_body = results.find { |status, _| status == 422 }.last
    expect(rejected_body["code"]).to eq("staff_seat_limit_reached")

    billable_count = TenantScope.as_system(reason: "Verify final seat count") do
      PlatformEntitlements::Capacity.billable_staff_seat_count(@organization)
    end
    expect(billable_count).to eq(2)
  end

  it "prevents concurrent create_admin_user and user activate requests from bypassing staff_seat_limit or deadlocking" do
    stub_actor_by_header!(Api::V1::Admin::OrganizationsController)
    stub_actor_by_header!(Api::V1::Admin::UsersController)
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)

    inactive_staff = TenantScope.as_system(reason: "Create inactive staff") do
      create(
        :user,
        organization: @organization,
        company: @primary_company,
        role: "accountant",
        active: false,
        email: "race-inactive-#{@token}@example.test"
      )
    end

    results = run_concurrently do
      [
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/organizations/#{@organization.id}/admin_users",
            params: { user: { email: "race-org-admin-#{@token}@example.test", name: "Race Org Admin" } },
            headers: { "X-Test-Actor-Id" => @super_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        },
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/users/#{inactive_staff.id}/activate",
            headers: { "X-Company-Id" => @primary_company.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        }
      ]
    end

    succeeded = results.select { |status, _| status.in?([ 200, 201 ]) }
    rejected = results.select { |status, _| status == 422 }
    expect(succeeded.size).to eq(1), "Expected 1 success, got: #{results.inspect}"
    expect(rejected.size).to eq(1), "Expected 1 refusal, got: #{results.inspect}"
    expect(rejected.first.last["code"]).to eq("staff_seat_limit_reached")

    billable_count = TenantScope.as_system(reason: "Verify final seat count") do
      PlatformEntitlements::Capacity.billable_staff_seat_count(@organization)
    end
    expect(billable_count).to eq(2)
  end

  it "prevents concurrent POST /api/v1/admin/companies requests from bypassing client_limit" do
    stub_actor_by_header!(Api::V1::Admin::CompaniesController)

    # 1 active live client exists (@primary_company); client_limit is 2 -> 1 slot left.
    results = run_concurrently do
      [
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/companies",
            params: { company: { name: "Race Co A #{@token}", pay_frequency: "biweekly" } },
            headers: { "X-Company-Id" => @primary_company.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        },
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post(
            "/api/v1/admin/companies",
            params: { company: { name: "Race Co B #{@token}", pay_frequency: "biweekly" } },
            headers: { "X-Company-Id" => @primary_company.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        }
      ]
    end

    statuses = results.map(&:first).sort
    expect(statuses).to eq([ 201, 422 ])
    rejected_body = results.find { |status, _| status == 422 }.last
    expect(rejected_body["code"]).to eq("client_limit_reached")

    live_count = TenantScope.as_system(reason: "Verify final live client count") do
      PlatformEntitlements::Capacity.active_live_payroll_client_count(@organization)
    end
    expect(live_count).to eq(2)
  end

  it "prevents concurrent inactive-company reactivations from bypassing client_limit" do
    stub_actor_by_header!(Api::V1::Admin::CompaniesController)

    inactive_a, inactive_b = TenantScope.as_system(reason: "Create two inactive live companies") do
      [
        create(:company, organization: @organization, name: "Inactive A #{@token}", active: false),
        create(:company, organization: @organization, name: "Inactive B #{@token}", active: false)
      ]
    end

    # 1 active live client exists (@primary_company); client_limit is 2 -> 1 slot left.
    results = run_concurrently do
      [
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.patch(
            "/api/v1/admin/companies/#{inactive_a.id}",
            params: { company: { active: true } },
            headers: { "X-Company-Id" => inactive_a.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        },
        -> {
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.patch(
            "/api/v1/admin/companies/#{inactive_b.id}",
            params: { company: { active: true } },
            headers: { "X-Company-Id" => inactive_b.id.to_s, "X-Test-Actor-Id" => @org_admin.id.to_s },
            as: :json
          )
          [ session.response.status, session.response.parsed_body ]
        }
      ]
    end

    statuses = results.map(&:first).sort
    expect(statuses).to eq([ 200, 422 ])
    rejected_body = results.find { |status, _| status == 422 }.last
    expect(rejected_body["code"]).to eq("client_limit_reached")

    live_count = TenantScope.as_system(reason: "Verify final live client count") do
      PlatformEntitlements::Capacity.active_live_payroll_client_count(@organization)
    end
    expect(live_count).to eq(2)
  end
end
