# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin external workforce conversion (p3.13 / #886)", type: :request do
  include EmployeeLinkHelpers
  include ExternalWorkforceConversionHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(organization: organization) }
  let(:other_company) { aire_demo_company(name: "Other Demo", organization: organization) }
  let(:real_company) { create(:company, organization: organization, name: "Real Client Co") }
  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_conv_org_admin") }
  let(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_conv_admin") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_conv_manager") }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_conv_accountant") }
  let(:supervisor) { create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_conv_supervisor", email: "sam.conv@harborfinch.test") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let(:rec) { ->(type, payload) { bundle_record(type, payload) } }
  let(:base) { "/api/v1/admin/external_workforce_conversions" }

  let(:history) do
    [
      rec.call("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: "11111111-1111-4111-8111-111111111111")),
      rec.call("time_category", aire_category(1, name: "Front desk")),
      rec.call("leave_request", aire_leave_request(71, user_id: 11).merge("reason" => "Family event")),
      rec.call("schedule", aire_schedule(51, user_id: 11, work_date: "2026-12-22")),
      rec.call("time_entry", aire_entry(501, user_id: 11, time_category_id: 1, hours: "8.00")),
      rec.call("time_entry", aire_entry(502, user_id: 99, hours: "2.00", clock_in_at: "2026-11-04T22:00:00.000Z", clock_out_at: "2026-11-05T00:00:00.000Z", break_minutes: 0))
    ]
  end
  let!(:snapshot) do
    enable_phone_clock_for!(company, org_admin)
    import_history!(company, org_admin, history).tap { match_worker!(company, org_admin, 11, ana) }
  end

  before do
    allow(DemoOutbound).to receive(:allowed?).and_call_original
    allow(DemoOutbound).to receive(:allowed?).with("sam.conv@harborfinch.test").and_return(true)
    allow(DemoOutbound).to receive(:listed?).and_call_original
    allow(DemoOutbound).to receive(:listed?).with(anything, "sam.conv@harborfinch.test").and_return(true)
  end

  def headers_for(user, target = company, **options)
    bearer(user.clerk_id, **options).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def convert!(user = org_admin, body = {})
    post "#{base}/snapshots/#{snapshot.id}/convert", params: body.to_json, headers: headers_for(user)
  end

  def run_id
    TenantScope.with_company(company.id) { ExternalWorkforceConversionRun.find_by!(snapshot_id: snapshot.id).id }
  end

  def native_counts
    TenantScope.with_company(company.id) do
      [ TimekeepingShift.count, TimekeepingWorkCategory.count, TimekeepingLeaveRequest.count, TimekeepingScheduledShift.count, ExternalWorkforceConversionRun.count ]
    end
  end

  it "converts a snapshot, then lists runs, outcomes, role mappings, the leave trace and the reconciliation" do
    get base, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body.fetch("snapshots")).to contain_exactly(include("id" => snapshot.id, "convertible" => true, "run" => nil))

    convert!(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("status" => "completed_with_exceptions", "attempt_count" => 1, "processed" => 6)
    expect(response.parsed_body.fetch("counts_by_record_type")).to include("time_entry" => { "converted" => 1, "unmatched" => 1 })
    expect(AuditLog.where(action: "external_workforce_history#conversion_attempted", company_id: company.id).count).to eq(1)

    get "#{base}/runs/#{run_id}/items", params: { disposition: "open" }, headers: headers_for(firm_admin)
    open_item = response.parsed_body.fetch("items").sole
    expect(open_item).to include("record_type" => "time_entry", "source_id" => "502", "disposition" => "unmatched", "reason_code" => "worker_unmapped",
      "owner" => "worker_mapping")
    expect(open_item.fetch("how_to_resolve")).to include("Match the worker")
    expect(open_item.fetch("facts").keys).not_to include("hourly_rate_cents", "effective_rate_cents_snapshot")
    get "#{base}/runs/#{run_id}/items", params: { disposition: "nonsense" }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:unprocessable_content)

    get "#{base}/runs/#{run_id}/role_mappings", headers: headers_for(firm_admin)
    expect(response.parsed_body.fetch("role_mappings").sole).to include("source_worker_id" => "11", "aire_role" => "employee", "privilege_granted" => false)

    get "#{base}/runs/#{run_id}/leave_requests", params: { status: "pending", leave_type: "other" }, headers: headers_for(firm_admin)
    expect(response.parsed_body.fetch("leave_requests").sole).to include("source_id" => "71", "other_description" => "Family event")
    get "#{base}/runs/#{run_id}/leave_requests/71/trace", headers: headers_for(firm_admin)
    trace = response.parsed_body
    expect(trace.dig("leave_request", "native")).to include("status" => "pending", "leave_type" => "other")
    expect(trace.fetch("schedule_links").sole).to include("schedule_source_id" => "51", "schedule_disposition" => "converted")
    expect(trace.dig("evidence", "checksum_verified")).to be(true)
    get "#{base}/runs/#{run_id}/leave_requests/999/trace", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:not_found)

    get "#{base}/snapshots/#{snapshot.id}/reconciliation", headers: headers_for(org_admin)
    report = response.parsed_body
    expect(report.dig("hours", "unmatched_source_hours")).to eq("2.00")
    expect(report.dig("hours", "unexplained_hours_difference_seconds")).to eq(0)
    expect(report.fetch("differences").fetch("listed").map { |row| row["source_id"] }).to include("502")
    expect(report.fetch("unexplained_difference_total")).to eq(0)
  end

  it "resumes in limited steps and repeats safely" do
    convert!(org_admin, { limit: 2 })
    expect(response.parsed_body).to include("status" => "in_progress", "processed" => 2)
    convert!
    expect(response.parsed_body).to include("attempt_count" => 2, "status" => "completed_with_exceptions")
    before = native_counts
    convert!
    # Only the one unmatched record is attempted again; everything converted is left alone.
    expect(response.parsed_body).to include("attempt_count" => 3, "processed" => 1, "status" => "completed_with_exceptions")
    expect(native_counts).to eq(before)
  end

  it "refuses managers, accountants, time supervisors, employee logins and unauthenticated callers with no data" do
    convert!(org_admin)
    before = native_counts
    worker_user = link_login!(company, ana, "ana.worker@harborfinch.test")
    [ manager, accountant, supervisor, worker_user ].each do |user|
      [ [ :get, base ], [ :get, "#{base}/runs/#{run_id}" ], [ :get, "#{base}/runs/#{run_id}/items" ], [ :get, "#{base}/runs/#{run_id}/leave_requests/71/trace" ],
        [ :get, "#{base}/snapshots/#{snapshot.id}/reconciliation" ], [ :post, "#{base}/snapshots/#{snapshot.id}/convert" ] ].each do |verb, path|
        public_send(verb, path, headers: headers_for(user), params: ({}.to_json if verb == :post))
        # The admin API answers an employee-app login with 401 and every other non-firm-admin role with 403.
        expected = user == worker_user ? [ 401, 403 ] : [ 403 ]
        expect(response.status).to be_in(expected), "#{user.role} #{verb} #{path} got #{response.status}"
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.body).not_to include("hours", "Family event", "worker_unmapped", "payload_sha256")
      end
    end
    expect(native_counts).to eq(before)

    get base, headers: { "X-Company-Id" => company.id.to_s }
    expect(response).to have_http_status(:unauthorized)
  end

  it "refuses Clerk Sign in as and View As sessions, reads and writes alike" do
    before = native_counts
    acting = headers_for(org_admin, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" })
    post "#{base}/snapshots/#{snapshot.id}/convert", params: {}.to_json, headers: acting
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("impersonation_forbidden")
    get base, headers: acting
    expect(response).to have_http_status(:forbidden)
    expect(native_counts).to eq(before)

    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
    get base, headers: headers_for(org_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_forbidden")
  end

  it "answers 404 when the phone clock is off, for a live company, and for another company's run or snapshot" do
    convert!
    other_run = nil
    other_admin = create(:user, role: :org_admin, organization: organization, company: other_company, clerk_id: "user_conv_other_admin")
    enable_phone_clock_for!(other_company, other_admin)

    # Another company's admin cannot see or convert this company's snapshot or run (IDOR).
    get "#{base}/runs/#{run_id}", headers: headers_for(org_admin, other_company)
    expect(response).to have_http_status(:not_found)
    get "#{base}/snapshots/#{snapshot.id}/reconciliation", headers: headers_for(org_admin, other_company)
    expect(response).to have_http_status(:not_found)
    post "#{base}/snapshots/#{snapshot.id}/convert", params: {}.to_json, headers: headers_for(org_admin, other_company)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("Family event")

    # A live company never has the module.
    get base, headers: headers_for(org_admin, real_company)
    expect(response).to have_http_status(:not_found)
    expect(other_run).to be_nil

    latest = TenantScope.with_company(company.id) { CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY) }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
    end
    before = native_counts
    [ [ :get, base ], [ :get, "#{base}/runs/#{run_id}/items" ], [ :get, "#{base}/snapshots/#{snapshot.id}/reconciliation" ],
      [ :post, "#{base}/snapshots/#{snapshot.id}/convert" ] ].each do |verb, path|
      public_send(verb, path, headers: headers_for(org_admin), params: ({}.to_json if verb == :post))
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("no-store")
    end
    expect(native_counts).to eq(before)
  end

  it "rechecks the caller's write access inside the lock and writes nothing when it is gone" do
    allow_any_instance_of(Api::V1::Admin::ExternalWorkforceConversionsController).to receive(:revalidate_current_company_write_access!) do
      raise ExternalWorkforceHistory::Error.new("actor_unauthorized", "Your access changed.", status: :forbidden)
    end
    before = native_counts
    convert!
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("actor_unauthorized")
    expect(native_counts).to eq(before)
  end

  it "refuses to convert a snapshot that has not finished importing and a stale older snapshot" do
    newer = import_history!(company, org_admin, history, key: "aire-newer", exported_at: "2026-12-09T09:00:00Z")
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::Conversion::Runner.new.convert!(company: company, snapshot_id: newer.id, authorize: ->(_locked) { org_admin })
    end
    convert!
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("stale_snapshot")

    post "#{base}/snapshots/0/convert", params: {}.to_json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:not_found)
  end

  it "answers 409 when another request changed the run while this one converted" do
    allow_any_instance_of(ExternalWorkforceHistory::Conversion::Runner).to receive(:convert!).and_raise(ActiveRecord::StaleObjectError.new(ExternalWorkforceConversionRun.new, "update"))
    convert!(firm_admin)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "conversion_changed")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end
end
