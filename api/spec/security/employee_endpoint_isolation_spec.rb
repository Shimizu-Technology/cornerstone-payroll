# frozen_string_literal: true

require "rails_helper"

# M4-11: Route-generated isolation matrix covering EVERY mounted employee
# endpoint under RLS guard `raise` with real signed Clerk JWT verification
# (no auth stubs).
#
# A route-completeness check fails automatically whenever a new employee route
# is added without isolation coverage here.
RSpec.describe "Employee endpoint isolation matrix", type: :request do
  # Every employee response is no-store. The cutoff notice (#879) and the emailed pay stub link (#880) are also private, so no shared cache keeps them either.
  PRIVATE_NO_STORE_ROUTES = %r{/employee/(?:clock/cutoff_notice|statement_email)}

  def expected_cache_control(route_text)
    route_text.match?(PRIVATE_NO_STORE_ROUTES) ? "private, no-store" : "no-store"
  end
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  # Every mounted route under /api/v1/employee (or api/v1/employee_portal/*)
  # must appear here with its scope, feature gate, and write classification.
  # Adding a route without classifying it fails the completeness check below.
  ENDPOINT_MANIFEST = {
    [ "GET",    "/api/v1/employee/context" ] =>
      { kind: :link, access: :read, feature: :portal },
    [ "GET",    "/api/v1/employee/help" ] =>
      { kind: :link, access: :read, feature: :portal },
    [ "GET",    "/api/v1/employee/job" ] =>
      { kind: :link, access: :read, feature: :portal },
    [ "GET",    "/api/v1/employee/profile" ] =>
      { kind: :link, access: :read, feature: :profile_requests, profile_window: true },
    [ "PATCH",  "/api/v1/employee/profile/phone" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true },
    [ "POST",   "/api/v1/employee/profile/email" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true },
    [ "POST",   "/api/v1/employee/profile/email/confirm" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true },
    [ "POST",   "/api/v1/employee/emergency_contacts" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true },
    [ "PATCH",  "/api/v1/employee/emergency_contacts/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :emergency_contact },
    [ "PUT",    "/api/v1/employee/emergency_contacts/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :emergency_contact },
    [ "DELETE", "/api/v1/employee/emergency_contacts/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :emergency_contact },
    [ "POST",   "/api/v1/employee/address_requests" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true },
    [ "PATCH",  "/api/v1/employee/address_requests/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :address_request },
    [ "PUT",    "/api/v1/employee/address_requests/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :address_request },
    [ "DELETE", "/api/v1/employee/address_requests/:id" ] =>
      { kind: :link, access: :write, feature: :profile_requests, profile_window: true, resource: :address_request },
    [ "GET",    "/api/v1/employee/delivery_consents" ] =>
      { kind: :link, access: :read, feature: :delivery_consent },
    [ "POST",   "/api/v1/employee/delivery_consents" ] =>
      { kind: :link, access: :write, feature: :delivery_consent },
    [ "POST",   "/api/v1/employee/delivery_consents/withdraw" ] =>
      { kind: :link, access: :write, feature: :delivery_consent, former_writable: true },
    [ "POST",   "/api/v1/employee/delivery_consents/w2gu_access_proof/pdf" ] =>
      { kind: :link, access: :write, feature: :delivery_consent },
    [ "POST",   "/api/v1/employee/delivery_consents/keep_paper" ] =>
      { kind: :link, access: :write, feature: :delivery_consent, former_writable: true },
    [ "POST",   "/api/v1/employee/terms_acceptance" ] =>
      { kind: :link, access: :write, feature: :portal, former_writable: true },
    [ "GET",    "/api/v1/employee/statements" ] =>
      { kind: :link, access: :read, feature: :stubs },
    [ "GET",    "/api/v1/employee/statements/:id" ] =>
      { kind: :link, access: :read, feature: :stubs, resource: :statement },
    [ "GET",    "/api/v1/employee/statements/:id/pdf" ] =>
      { kind: :link, access: :read, feature: :stubs, resource: :statement },
    [ "GET",    "/api/v1/employee/tax_forms" ] =>
      { kind: :link, access: :read, feature: :tax_forms },
    [ "GET",    "/api/v1/employee/tax_forms/:id" ] =>
      { kind: :link, access: :read, feature: :tax_forms, resource: :tax_form },
    [ "GET",    "/api/v1/employee/tax_forms/:id/pdf" ] =>
      { kind: :link, access: :read, feature: :tax_forms, resource: :tax_form },
    [ "GET",    "/api/v1/employee/w4" ] =>
      { kind: :link, access: :read, feature: :tax_forms },
    [ "GET",    "/api/v1/employee/w4/:id/pdf" ] =>
      { kind: :link, access: :read, feature: :tax_forms, resource: :w4_signature },
    [ "GET",    "/api/v1/employee/w4/draft" ] =>
      { kind: :link, access: :read, feature: :tax_forms, signing_locked: true, view_as_denied: true },
    [ "PATCH",  "/api/v1/employee/w4/draft" ] =>
      { kind: :link, access: :write, feature: :tax_forms, signing_locked: true },
    [ "DELETE", "/api/v1/employee/w4/draft" ] =>
      { kind: :link, access: :write, feature: :tax_forms, signing_locked: true },
    [ "POST",   "/api/v1/employee/w4/confirm" ] =>
      { kind: :link, access: :write, feature: :tax_forms, signing_locked: true },
    [ "POST",   "/api/v1/employee/w4/sign" ] =>
      { kind: :link, access: :write, feature: :tax_forms, signing_locked: true },
    [ "GET",    "/api/v1/employee/w4_uploads" ] =>
      { kind: :link, access: :read, feature: :tax_forms },
    [ "GET",    "/api/v1/employee/w4_uploads/:id/download" ] =>
      { kind: :link, access: :read, feature: :tax_forms, resource: :w4_upload },
    [ "GET",    "/api/v1/employee/w9" ] =>
      { kind: :link, access: :read, feature: :tax_forms, contractor_only: true },
    # Writes nothing, but answers only the contractor who could sign, like preview.
    [ "POST",   "/api/v1/employee/w9/check_tin" ] =>
      { kind: :link, access: :write, feature: :tax_forms, contractor_only: true },
    [ "POST",   "/api/v1/employee/w9/preview" ] =>
      { kind: :link, access: :write, feature: :tax_forms, contractor_only: true },
    [ "POST",   "/api/v1/employee/w9/sign" ] =>
      { kind: :link, access: :write, feature: :tax_forms, contractor_only: true },
    [ "GET",    "/api/v1/employee/clock" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/in" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/category_switches" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/out" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/breaks/start" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/breaks/end" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/breaks/worked_lunch_reports" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/exceptions" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/recoveries" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/clock/entry_changes" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/entry_changes/withdrawals" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/entry_changes/change_requests" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/clock/cutoff_notice" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/clock/cutoff_notice/acknowledge" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/work_lines" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/work_lines/day_logs" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/work_lines/splits" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/work_summary" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/work_summary/csv" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/work_summary/pdf" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/schedule" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/leave_requests" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/leave_requests" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/leave_requests/cancel" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/leave_requests/undo_cancel" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/kiosk_pin" ] =>
      { kind: :link, access: :read, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "PATCH",  "/api/v1/employee/kiosk_pin" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/kiosk_pin/generate" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "POST",   "/api/v1/employee/statement_email" ] =>
      { kind: :link, access: :write, feature: :phone_clock, demo_only: true, view_as_denied: true },
    [ "GET",    "/api/v1/employee/links" ] =>
      { kind: :account, access: :read, feature: :portal },
    [ "POST",   "/api/v1/employee/links/claim" ] =>
      { kind: :account, access: :write, feature: :portal },
    [ "POST",   "/api/v1/employee/links/reactivate" ] =>
      { kind: :account, access: :write, feature: :portal },
    [ "GET",    "/api/v1/employee/workspaces" ] =>
      { kind: :account, access: :read, feature: :portal },
    [ "GET",    "/api/v1/employee/time_only" ] =>
      { kind: :account, access: :read, feature: :phone_clock, demo_only: true },
    [ "POST",   "/api/v1/employee/time_only/entries" ] =>
      { kind: :account, access: :write, feature: :phone_clock, demo_only: true },
    [ "GET",    "/api/v1/employee/time_only/summary" ] =>
      { kind: :account, access: :read, feature: :phone_clock, demo_only: true },
    [ "GET",    "/api/v1/employee/time_only/summary/csv" ] =>
      { kind: :account, access: :read, feature: :phone_clock, demo_only: true },
    [ "GET",    "/api/v1/employee/time_only/summary/pdf" ] =>
      { kind: :account, access: :read, feature: :phone_clock, demo_only: true },
    [ "POST",   "/api/v1/employee/activation" ] =>
      { kind: :public, access: :write, feature: :portal },
    [ "GET",    "/api/v1/employee/phone_sign_in" ] =>
      { kind: :public, access: :read, feature: :portal },
    [ "POST",   "/api/v1/employee/phone_sign_in" ] =>
      { kind: :public, access: :write, feature: :portal }
  }.freeze

  # p2.04: the time-only contributor's pay-period work summary and downloads.
  TIME_ONLY_SUMMARY_PATHS = %w[
    /api/v1/employee/time_only/summary
    /api/v1/employee/time_only/summary/csv
    /api/v1/employee/time_only/summary/pdf
  ].freeze

  # Non-link routes (:account and :public) cannot be exercised generically via
  # `link_routes`. Each dimension example wraps its assertions in
  # `require_all_non_link_routes_exercised!(dimension)`, which observes every
  # real HTTP request processed by Rails and fails if any non-link route in
  # `ENDPOINT_MANIFEST` was not actually requested in that dimension. Adding a
  # new :account or :public route therefore requires real HTTP tests in every
  # dimension, not just a manifest entry.
  def require_all_non_link_routes_exercised!(dimension)
    exercised = Set.new
    subscriber = lambda do |*, payload|
      verb = payload[:method].to_s.upcase
      path = payload[:path].to_s.split("?", 2).first
      exercised << [ verb, path ]
    end
    ActiveSupport::Notifications.subscribed(subscriber, "process_action.action_controller") { yield }

    expected = ENDPOINT_MANIFEST.select { |_, meta| meta[:kind] != :link }.keys.to_set
    missing = (expected - exercised).to_a.sort
    expect(missing).to be_empty,
      "Non-link employee route(s) not actually exercised in #{dimension} dimension: #{missing.inspect}"
  end

  # Phone sign-in's first step takes no session: whatever session, link or
  # support grant rides along, a right password gives no ticket where no
  # company has the setting on, and the answer names no one.
  def exercise_phone_sign_in!(dimension, headers)
    allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(true)
    allow_any_instance_of(EmployeeLinks::PhoneSignInAttempts).to receive(:take).and_return(:ok)
    # The suite's Clerk double: asking it for a ticket would raise.
    allow(ClerkInvitationService.new).to receive(:verify_password).and_return(:verified)

    get "/api/v1/employee/phone_sign_in", headers: headers
    expect(response.parsed_body).to eq("available" => false), "#{dimension}: phone sign-in offered: #{response.body}"

    origin = { "Origin" => alpha_origin }
    post "/api/v1/employee/phone_sign_in", params: { phone: "+16715550123", password: "Fictional-Pass-2026" }, headers: headers.merge(origin), as: :json
    if headers.key?(ViewAsGrant::HEADER)
      expect(response).to have_http_status(:forbidden), "#{dimension}: phone sign-in returned #{response.status}"
    else
      expect(response).to have_http_status(:unprocessable_content), "#{dimension}: phone sign-in returned #{response.status}"
      expect(response.parsed_body.keys).to contain_exactly("error", "code")
    end
  end

  # p2.01 destinations. The dimension's login holds no time-only grant, so the
  # workspace list names none, and another login's real grant opens nothing.
  def exercise_time_only_destinations!(dimension, headers)
    exercise_phone_sign_in!(dimension, headers)

    get "/api/v1/employee/workspaces", headers: headers
    if response.status == 200
      expect(response.parsed_body).to include("staff_console_url" => nil, "time_only_grants" => []),
        "#{dimension}: workspaces offered a destination: #{response.body}"
    else
      expect(response).to have_http_status(:not_found), "#{dimension}: workspaces returned #{response.status}"
    end

    grant_headers = headers.merge("X-Time-Only-Grant-Id" => foreign_time_only_grant.id.to_s)
    get "/api/v1/employee/time_only", headers: grant_headers
    expect(response).to have_http_status(:not_found), "#{dimension}: time_only read returned #{response.status}"
    TIME_ONLY_SUMMARY_PATHS.each do |path|
      get path, headers: grant_headers
      expect(response).to have_http_status(:not_found), "#{dimension}: #{path} returned #{response.status}"
      expect(response.media_type).not_to eq("application/pdf")
    end
    post "/api/v1/employee/time_only/entries", as: :json, headers: grant_headers,
      params: { action_key: "iso-#{dimension}", work_date: PayrollBusinessClock.today.iso8601, minutes: 30, description: "Isolation" }
    expect(response).to have_http_status(:not_found), "#{dimension}: time_only write returned #{response.status}"
    TenantScope.with_company(alpha.id) { expect(TimekeepingTimeOnlyEntry.count).to eq(0) }
  end

  # A demo company's real time-only grant (no origin check stubbed), sent
  # from the demo's own subdomain unless a dimension says otherwise.
  def time_only_grant_headers(grant, subject: grant.user.clerk_id, azp: clock_demo_alpha_origin, origin: azp)
    bearer(subject, azp: azp).merge("Origin" => origin, "X-Time-Only-Grant-Id" => grant.id.to_s)
  end

  def expect_time_only_grant_refused!(dimension, headers)
    get "/api/v1/employee/time_only", headers: headers
    expect(response).to have_http_status(:not_found), "#{dimension}: own time_only read returned #{response.status}"
    TIME_ONLY_SUMMARY_PATHS.each do |path|
      get path, headers: headers
      expect(response).to have_http_status(:not_found), "#{dimension}: own #{path} returned #{response.status}"
    end
    post "/api/v1/employee/time_only/entries", as: :json, headers: headers,
      params: { action_key: "iso-own-#{dimension}", work_date: PayrollBusinessClock.today.iso8601, minutes: 30, description: "Isolation" }
    expect(response).to have_http_status(:not_found), "#{dimension}: own time_only write returned #{response.status}"
    TenantScope.with_company(clock_demo_alpha.id) do
      expect(TimekeepingTimeOnlyEntry.where(action_key: "iso-own-#{dimension}")).to be_empty
    end
  end

  def self.mounted_employee_routes
    Rails.application.routes.routes.filter_map do |route|
      path = route.path.spec.to_s.sub(/\(\.:format\)\z/, "")
      controller = route.defaults[:controller].to_s
      next unless path.start_with?("/api/v1/employee") || controller.start_with?("api/v1/employee_portal/")

      verb = route.verb.to_s.gsub(/\A\^|\$\z/, "")
      next if verb.blank?

      [ verb, path ]
    end.uniq.sort
  end

  let(:organization) { create(:organization) }
  let(:alpha) { create(:company, organization: organization, name: "Alpha Grill", subdomain_slug: "alpha-iso") }
  let(:bravo) { create(:company, organization: organization, name: "Bravo Cafe", subdomain_slug: "bravo-iso") }
  let(:alpha_origin) { "https://alpha-iso.shimizu-technology.com" }
  let(:bravo_origin) { "https://bravo-iso.shimizu-technology.com" }

  let(:staff) do
    create(:user, company: alpha, organization: organization, role: :super_admin, view_as_allowed: true,
      clerk_id: "user_iso_staff", name: "Support Admin")
  end
  let(:worker_a) do
    create(:user, company: alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_a",
      name: "Jordan Reyes", email: "jordan.a@example.net")
  end
  let(:worker_b) do
    create(:user, company: alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_b",
      name: "Casey Cruz", email: "casey.b@example.net")
  end

  let(:time_only_contributor) do
    create(:user, company: alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_time_only",
      name: "Robin Time", email: "robin.time@example.net")
  end
  let(:foreign_time_only_grant) do
    TenantScope.with_company(alpha.id) do
      TimekeepingTimeOnlyGrant.create!(company: alpha, user: time_only_contributor, status: "active",
        grant_reason: "Isolation matrix", granted_by_user: staff, granted_at: Time.current)
    end
  end

  let(:emp_a) do
    create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", email: "jordan.emp@example.net",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "100 Main St", city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:emp_b) do
    create(:employee, company: alpha, first_name: "Casey", last_name: "Cruz", email: "casey.emp@example.net",
      date_of_birth: Date.new(1991, 3, 15), address_line1: "200 Oak Ave", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:emp_bravo) do
    create(:employee, company: bravo, first_name: "Jordan", last_name: "Reyes", email: "jordan.bravo@example.net",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "300 Palm Dr", city: "Dededo", state: "GU", zip: "96929")
  end

  let(:link_a) do
    EmployeeAccountLink.create!(user: worker_a, company: alpha, employee: emp_a, status: "active", activated_at: 2.days.ago)
  end
  let(:link_b) do
    EmployeeAccountLink.create!(user: worker_b, company: alpha, employee: emp_b, status: "active", activated_at: 2.days.ago)
  end
  let(:link_bravo) do
    EmployeeAccountLink.create!(user: worker_a, company: bravo, employee: emp_bravo, status: "active", activated_at: 2.days.ago)
  end

  let(:contractor_a) do
    create(:employee, company: alpha, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Reyes", email: "jordan.contractor@example.net",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "100 Main St", city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:contractor_b) do
    create(:employee, company: alpha, employment_type: "contractor", contractor_type: "individual",
      first_name: "Casey", last_name: "Cruz", email: "casey.contractor@example.net",
      date_of_birth: Date.new(1991, 3, 15), address_line1: "200 Oak Ave", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:contractor_bravo) do
    create(:employee, company: bravo, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Reyes", email: "jordan.bravo.contractor@example.net",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "300 Palm Dr", city: "Dededo", state: "GU", zip: "96929")
  end
  let(:contractor_user_a) do
    create(:user, company: alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_contractor_a",
      name: "Jordan Reyes", email: "jordan.contractor.user@example.net")
  end
  let(:contractor_link_a) do
    EmployeeAccountLink.create!(user: contractor_user_a, company: alpha, employee: contractor_a, status: "active", activated_at: 2.days.ago)
  end
  let(:contractor_link_b) do
    EmployeeAccountLink.create!(user: worker_b, company: alpha, employee: contractor_b, status: "active", activated_at: 2.days.ago)
  end
  let(:contractor_link_bravo) do
    EmployeeAccountLink.create!(user: contractor_user_a, company: bravo, employee: contractor_bravo, status: "active", activated_at: 2.days.ago)
  end

  # The matrix's real companies (alpha, bravo) keep Phone clock off, as every real
  # company does by default, so these demo fixtures exercise the clock routes where
  # the matrix asserts real reads and writes work. The go-live block at the end
  # turns it on for a real company the way production does.
  let(:clock_demo_alpha) do
    create(:company, organization: organization, name: "Clock Demo Alpha", payroll_environment: "live", demo: true,
      subdomain_slug: "clock-alpha-iso",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "clock-alpha-iso" })
  end
  let(:clock_demo_bravo) do
    create(:company, organization: organization, name: "Clock Demo Bravo", payroll_environment: "live", demo: true,
      subdomain_slug: "clock-bravo-iso",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "clock-bravo-iso" })
  end
  let(:clock_demo_alpha_origin) { "https://clock-alpha-iso.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:clock_demo_bravo_origin) { "https://clock-bravo-iso.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:clock_time_only_contributor) do
    create(:user, company: clock_demo_alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_clock_time_only",
      name: "Robin Costing", email: "demo.time.only@demo-iso.example")
  end
  let(:clock_time_only_grant) do
    TenantScope.with_company(clock_demo_alpha.id) do
      TimekeepingTimeOnlyGrant.create!(company: clock_demo_alpha, user: clock_time_only_contributor, status: "active",
        grant_reason: "Isolation matrix costing", granted_by_user: staff, granted_at: Time.current)
    end
  end
  let(:clock_worker_a) do
    create(:user, company: clock_demo_alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_clock_a",
      name: "Jordan Clock", email: "demo.clock.a@demo-iso.example")
  end
  let(:clock_worker_b) do
    create(:user, company: clock_demo_alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_clock_b",
      name: "Casey Clock", email: "demo.clock.b@demo-iso.example")
  end
  let(:clock_emp_a) do
    create(:employee, company: clock_demo_alpha, first_name: "Jordan", last_name: "Clock", email: "demo.clock.a@demo-iso.example",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "100 Demo St", city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:clock_emp_b) do
    create(:employee, company: clock_demo_alpha, first_name: "Casey", last_name: "Clock", email: "demo.clock.b@demo-iso.example",
      date_of_birth: Date.new(1991, 3, 15), address_line1: "200 Demo Ave", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:clock_emp_bravo) do
    create(:employee, company: clock_demo_bravo, first_name: "Jordan", last_name: "BravoClock", email: "demo.clock.bravo@demo-iso.example",
      date_of_birth: Date.new(1992, 6, 30), address_line1: "300 Demo Dr", city: "Dededo", state: "GU", zip: "96929")
  end
  let(:clock_link_a) do
    EmployeeAccountLink.create!(user: clock_worker_a, company: clock_demo_alpha, employee: clock_emp_a, status: "active", activated_at: 2.days.ago)
  end
  let(:clock_link_b) do
    EmployeeAccountLink.create!(user: clock_worker_b, company: clock_demo_alpha, employee: clock_emp_b, status: "active", activated_at: 2.days.ago)
  end
  let(:clock_link_bravo) do
    EmployeeAccountLink.create!(user: clock_worker_a, company: clock_demo_bravo, employee: clock_emp_bravo, status: "active", activated_at: 2.days.ago)
  end

  let(:stub_pdf_bytes) { "%PDF-1.4 isolation-stub" }
  let(:w2_pdf_bytes) { "%PDF-1.4 isolation-w2gu" }
  let(:w4_pdf_bytes) { "%PDF-1.4 isolation-w4-upload" }
  let(:storage) { instance_double(R2StorageService) }

  around do |example|
    saved = ENV.to_h.slice("RLS_CONTEXT_GUARD_MODE", "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY)
    ENV.update(
      "RLS_CONTEXT_GUARD_MODE" => "raise",
      "AUTH_ENABLED" => "true",
      "REQUIRE_MFA" => "true",
      DemoOutbound::ENV_KEY => "demo.worker@demo-iso.example,demo.employee@demo-iso.example,demo.clock.a@demo-iso.example,demo.clock.b@demo-iso.example,demo.time.only@demo-iso.example"
    )
    example.run
  ensure
    %w[RLS_CONTEXT_GUARD_MODE AUTH_ENABLED REQUIRE_MFA].push(DemoOutbound::ENV_KEY).each { |key| ENV[key] = saved[key] }
  end

  before do
    DeliveryDisclosures::DraftSeeds.seed!
    stub_w4_fingerprint_key!
    allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return("w9-isolation-test-hmac-key")
    @w9_ceremony = W9CeremonyVersion.create!(
      version: "2024-03-iso-approved",
      form_revision: W9Digital::FORM_REVISION,
      certification_text: W9FormEdition.current.certification_text,
      program_notice: "Approved isolation test W-9 notice.",
      status: "approved",
      approved_at: 1.day.ago,
      approval_reference: "COUNSEL-12c-ISO",
      drt_confirmed_at: 1.day.ago,
      drt_confirmation_reference: "DRT-W9-ISO"
    )
    @alpha_profile = enable_all_employee_features!(alpha)
    @bravo_profile = enable_all_employee_features!(bravo)
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    @clock_alpha_profile = enable_all_employee_features!(clock_demo_alpha)
    @clock_bravo_profile = enable_all_employee_features!(clock_demo_bravo)
    # The cutoff notice (#879) is on too, with a cutoff due before tonight ends, so
    # its read and acknowledge routes have a live notice to isolate.
    guam_today = PayrollBusinessClock.today
    [ clock_demo_alpha, clock_demo_bravo ].each do |demo_company|
      TenantScope.with_company(demo_company.id) do
        ModuleSwitch.turn_on_for_demo!(demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff, expected_id: nil)
        ModuleSwitch.turn_on_for_demo!(demo_company, Timekeeping::Cutoff::SWITCH_KEY, actor: staff, expected_id: nil)
        set_time_cutoff_mode!(demo_company, "remind")
        create(:company_pay_schedule, company: demo_company, confirmed_by: staff, time_tracking_cutoff_days: 1, payroll_cutoff_at_minutes: 1439)
        create(:pay_period, company: demo_company, start_date: guam_today - 15, end_date: guam_today - 1, pay_date: guam_today + 1)
      end
    end
    # Work lines (p2.03) need the practice company's client choices.
    refresh_practice_choices!(clock_demo_alpha)
    # Worker A has a time clock number for the kiosk PIN routes; worker B has none.
    KioskSpecHelpers.use_worker_code_and_pin!(clock_demo_alpha, actor: staff)
    TenantScope.with_company(clock_demo_alpha.id) do
      Timekeeping::Kiosk.new.configure_worker_credential!(company: clock_demo_alpha, employee_id: clock_emp_a.id,
        worker_code: "7101", pin: "2468", authorize: ->(_locked) { staff })
      # Worker A's own posted stub and verified address for email-to-self (#880).
      clock_emp_a.update_columns(email_verified_at: 1.day.ago)
      period = create(:pay_period, :committed, company: clock_demo_alpha, start_date: Date.new(2026, 6, 2),
        end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 15))
      @clock_stub_id = EmployeeDocument.create!(
        company: clock_demo_alpha, payroll_item: create(:payroll_item, pay_period: period, employee: clock_emp_a),
        revision: 1, status: "posted", storage_key: "employee_documents/iso/clock-stub-#{clock_emp_a.id}.pdf",
        sha256: Digest::SHA256.hexdigest(stub_pdf_bytes), posted_at: Time.current
      ).id
    end
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:download) do |key|
      key.include?("w2gu") ? w2_pdf_bytes : stub_pdf_bytes
    end
    allow(storage).to receive(:download_with_limit) do |key, max_bytes:|
      key.start_with?("signed_forms", "w4/spec") ? w4_pdf_bytes : stub_pdf_bytes
    end
    allow(storage).to receive(:upload_immutable_private).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:from_email).and_return("noreply@example.test")
    allow(PortalNotifications::Transport).to receive(:deliver).and_return("id" => "msg_iso_1")
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    CompanyHelpContact.create!(company: alpha, position: 1, name: "Alpha Manager", phone: "671-555-0101")
    CompanyHelpContact.create!(company: bravo, position: 1, name: "Bravo Manager", phone: "671-555-0102")
  end

  def enable_all_employee_features!(company, enabled: true, features: {})
    defaults = { "stubs" => true, "tax_forms" => true, "profile_requests" => true, "delivery_consent" => true }
    profile = company.client_operating_profiles.create!(
      effective_on: Date.new(2026, 1, 1), version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: enabled,
      options: { "subdomain_enabled" => true, "employee_portal" => { "features" => defaults.merge(features) } }
    )
    # A profile flag alone opens nothing (M4-9d): turn it on the way the switch does.
    activate_employee_app!(company) if enabled
    if enabled && defaults.merge(features)["tax_forms"]
      TenantScope.as_system(reason: "Enable W-4 upload module switches for isolation fixture") do
        %w[hr.w4_summary hr.w4_digital hr.w9_digital hr.signed_form_uploads].each do |switch_key|
          next if CompanyModuleSwitch.open.exists?(company_id: company.id, key: switch_key)

          CompanyModuleSwitch.create!(company: company, key: switch_key, turned_on_at: Time.current, turned_on_by: staff)
        end
      end
    end
    TenantSubdomainRegistry.invalidate!
    profile
  end

  def seed_employee_resources(employee, link, pay_date: Date.new(2026, 6, 15))
    period = create(:pay_period, :committed, company: employee.company,
      start_date: pay_date - 13.days, end_date: pay_date - 1.day, pay_date: pay_date)
    item = create(:payroll_item, pay_period: period, employee: employee)
    statement = EmployeeDocument.create!(
      company: employee.company, payroll_item: item, revision: 1, status: "posted",
      storage_key: "employee_documents/iso/stub-#{employee.id}-#{period.id}.pdf",
      sha256: Digest::SHA256.hexdigest(stub_pdf_bytes), posted_at: Time.current
    )
    tax_form = EmployeeDocument.create!(
      company: employee.company, employee: employee, tax_year: 2026, revision: 1, status: "posted",
      storage_key: "employee_documents/iso/w2gu-#{employee.id}.pdf",
      sha256: Digest::SHA256.hexdigest(w2_pdf_bytes), posted_at: Time.current
    )
    contact = EmployeeEmergencyContact.create!(
      company: employee.company, employee: employee, name: "Emergency #{employee.id}", relationship: "Sibling", phone: "+16715550111"
    )
    address_request = EmployeeChangeRequest.create!(
      company: employee.company, employee: employee, requested_by: link.user, requested_by_link: link,
      request_kind: "update", status: :pending,
      proposed_changes: { "address_line1" => "999 Proposed Way", "city" => "Tamuning", "state" => "GU", "zip" => "96913" },
      original_values: employee.slice(*EmployeeChangeRequest::ADDRESS_FIELDS)
    )
    w4_election = employee.employee_w4_elections.create!(
      company: employee.company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 21),
      receipt_method: "paper",
      source: "paper",
      reason: "Paper W-4 isolation fixture",
      created_by: staff
    )
    w4_upload = EmployeeSignedFormUpload.create!(
      company: employee.company,
      employee: employee,
      uploaded_by: staff,
      form_kind: "w4",
      employee_w4_election: w4_election,
      received_on: Date.new(2026, 1, 21),
      form_year: 2026,
      legibility_confirmed_at: Time.current,
      original_filename: "w4-signed-#{employee.id}.pdf",
      content_type: "application/pdf",
      byte_size: w4_pdf_bytes.bytesize,
      sha256: Digest::SHA256.hexdigest(w4_pdf_bytes),
      storage_key: "signed_forms/company_#{employee.company_id}/w4/2026/01/iso-#{employee.id}.pdf",
      scan_status: "not_scanned",
      linked_to_legacy_source: false
    )
    ceremony = W4CeremonyVersion.find_or_create_by!(company: employee.company, version: "iso-draft") { |row| row.text = "Synthetic ceremony" }
    w4_signature = synthetic_w4_signature!(employee: employee, user: link.user, link: link, ceremony: ceremony,
      pdf_sha256: Digest::SHA256.hexdigest(w4_pdf_bytes))
    { statement: statement, tax_form: tax_form, w4_upload: w4_upload, w4_signature: w4_signature,
      emergency_contact: contact, address_request: address_request }
  end

  def resolve_path(template, resources)
    meta = ENDPOINT_MANIFEST.fetch(template)
    path = template.last
    return path unless meta[:resource]

    record = resources.fetch(meta[:resource])
    path.sub(":id", record.id.to_s)
  end

  def payload_for(template, email_override: nil)
    verb, path = template
    return nil if verb == "GET" || verb == "DELETE"

    case path
    when "/api/v1/employee/profile/phone"
      { phone: "671-555-0199" }
    when "/api/v1/employee/profile/email"
      { email: email_override || "verified.new@example.net" }
    when "/api/v1/employee/profile/email/confirm"
      { verification_id: "0" * 32, code: "123456" }
    when "/api/v1/employee/emergency_contacts", "/api/v1/employee/emergency_contacts/:id"
      { name: "Sam Santos", relationship: "Spouse", phone: "671-555-0188" }
    when "/api/v1/employee/address_requests", "/api/v1/employee/address_requests/:id"
      { address: { address_line1: "450 Updated Ln", city: "Hagatna", state: "GU", zip: "96910" } }
    when "/api/v1/employee/delivery_consents"
      disclosure = DeliveryDisclosure.current_for("pay_statements")
      { kind: "pay_statements", acknowledged: true, disclosure_version: disclosure.version, disclosure_digest: disclosure.digest }
    when "/api/v1/employee/delivery_consents/withdraw"
      { kind: "pay_statements" }
    when "/api/v1/employee/delivery_consents/keep_paper"
      # W-2GU: the matrix gives pay statement consent, which keep paper refuses.
      { kind: "w2gu" }
    when "/api/v1/employee/delivery_consents/w2gu_access_proof/pdf"
      {}
    when "/api/v1/employee/terms_acceptance"
      { terms_version: EmployeeTermsVersion.current.version }
    when "/api/v1/employee/w9/preview", "/api/v1/employee/w9/check_tin"
      { w9: w9_isolation_entries }
    when "/api/v1/employee/w9/sign"
      built = W9PayloadBuilder.new(w9_isolation_entries).call!
      {
        w9: w9_isolation_entries,
        payload_sha256: built.payload_sha256,
        typed_name: "Jordan Reyes",
        ceremony_version_id: @w9_ceremony.id
      }
    when "/api/v1/employee/clock/cutoff_notice/acknowledge"
      TenantScope.with_company(clock_demo_alpha.id) do
        resolved = Timekeeping::Cutoff.active(clock_demo_alpha)
        { notice_id: resolved.notice_id, stage: Timekeeping::Cutoff.stage(resolved, Time.current) }
      end
    when "/api/v1/employee/kiosk_pin"
      { pin: "5821", pin_confirmation: "5821" }
    when "/api/v1/employee/kiosk_pin/generate"
      {}
    when "/api/v1/employee/statement_email"
      { statement_id: @clock_stub_id.to_s }
    when "/api/v1/employee/clock/in"
      { action_key: "ck-iso-in-#{SecureRandom.hex(6)}" }
    when "/api/v1/employee/clock/out"
      { action_key: "ck-iso-out-#{SecureRandom.hex(6)}" }
    when "/api/v1/employee/clock/category_switches"
      # A switch needs a minute on the current segment (p3.02).
      travel 61.seconds
      { action_key: "ck-iso-cs-#{SecureRandom.hex(6)}", work_category_id: clock_switch_category_id! }
    when "/api/v1/employee/clock/breaks/start"
      { action_key: "ck-iso-bs-#{SecureRandom.hex(6)}", break_type: "unpaid_meal" }
    when "/api/v1/employee/clock/breaks/end"
      { action_key: "ck-iso-be-#{SecureRandom.hex(6)}" }
    when "/api/v1/employee/clock/breaks/worked_lunch_reports"
      # Worker A's latest unpaid lunch with no report yet; "1" is no lunch at
      # all, so every refusal dimension stops before the lookup.
      { action_key: "ck-iso-wl-#{SecureRandom.hex(6)}", break_id: clock_reportable_lunch_id || "1" }
    when "/api/v1/employee/clock/exceptions"
      {
        action_key: "ck-iso-ex-#{SecureRandom.hex(6)}",
        shift_id: 1,
        exception_type: "meal_waiver",
        worker_consented: true,
        employer_consented: true,
        reason: "Short workday",
        evidence_summary: "Mutual waiver"
      }
    when "/api/v1/employee/work_lines/day_logs"
      # A day log needs a review group to be reviewed under.
      assign_review_group!(clock_demo_alpha, clock_emp_a, staff)
      { action_key: "wl-iso-day-#{SecureRandom.hex(6)}", work_date: PayrollBusinessClock.today.iso8601, lines: [ { minutes: 30, description: "Isolation" } ] }
    when "/api/v1/employee/work_lines/splits"
      # Worker A's latest completed session (the outage recovery), split as one line of its full worked time.
      shift = TenantScope.with_company(clock_demo_alpha.id) do
        subject = TimekeepingClockSubject.find_by(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        subject && TimekeepingShift.where(company_id: clock_demo_alpha.id, clock_subject_id: subject.id, status: "completed")
          .where.not(id: TimekeepingWorkLog.where(company_id: clock_demo_alpha.id).where.not(shift_id: nil).select(:shift_id))
          .order(:worked_seconds).last
      end
      minutes = shift ? TenantScope.with_company(clock_demo_alpha.id) { Timekeeping::WorkLines.effective_session(shift)[:minutes] } : 60
      { action_key: "wl-iso-split-#{SecureRandom.hex(6)}", shift_id: shift&.id || 1, lines: [ { minutes: [ minutes, 1 ].max } ] }
    # AP-6: shift_id 1 is no shift at all, so every refusal dimension stops
    # before the lookup; the baseline and effect checks swap in a real entry.
    when "/api/v1/employee/clock/entry_changes/withdrawals"
      { action_key: "ec-iso-wd-#{SecureRandom.hex(6)}", shift_id: 1, reason: "Logged the wrong day" }
    when "/api/v1/employee/clock/entry_changes/change_requests"
      { action_key: "ec-iso-chg-#{SecureRandom.hex(6)}", shift_id: 1, reason: "Left later than logged",
        clocked_in_at: 3.days.ago.iso8601, clocked_out_at: (3.days.ago + 45.minutes).iso8601, unpaid_break_minutes: 0 }
    when "/api/v1/employee/clock/recoveries"
      {
        action_key: "ck-iso-rec-#{SecureRandom.hex(6)}",
        recovery_kind: "outage_shift",
        recovery_source: "outage",
        reason: "Outage recovery",
        clocked_in_at: 5.hours.ago.iso8601,
        clocked_out_at: 3.hours.ago.iso8601
      }
    when "/api/v1/employee/leave_requests"
      { leave_type: "vacation", start_date: (PayrollBusinessClock.today + 3).iso8601 }
    when "/api/v1/employee/leave_requests/cancel", "/api/v1/employee/leave_requests/undo_cancel"
      # Clock Employee A's latest request in the state the action expects.
      status = path.end_with?("undo_cancel") ? "cancelled" : "pending"
      leave = TenantScope.as_system(reason: "Find the isolation fixture's leave request") do
        TimekeepingLeaveRequest.where(employee_id: clock_emp_a.id, status: status).order(:id).last
      end
      { id: leave&.id || 1, expected_version: leave&.version || 0 }
    else
      {}
    end
  end

  # Worker A's latest unpaid lunch with no worked-lunch report yet, or nil.
  def clock_reportable_lunch_id
    TenantScope.with_company(clock_demo_alpha.id) do
      subject = TimekeepingClockSubject.find_by(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
      next nil unless subject

      shifts = TimekeepingShift.where(company_id: clock_demo_alpha.id, clock_subject_id: subject.id).to_a
      Timekeeping::WorkedDuringMeal.reportable_breaks(company_id: clock_demo_alpha.id, shifts: shifts).first&.id&.to_s
    end
  end

  # A finished 31-minute lunch for Worker A, unpaid under the company's
  # no-question default (W-B1), so the worked-lunch report has something to
  # report. It is yesterday's outage recovery, clear of the logged entries
  # (two or more days back) and the recoveries route (hours ago), and it
  # moves no clock, so the example's tokens stay fresh.
  def seed_clock_unpaid_lunch!
    return if clock_reportable_lunch_id

    day = PayrollBusinessClock.today - 1
    at = ->(hour, minute) { Time.find_zone!("Pacific/Guam").local(day.year, day.month, day.day, hour, minute).iso8601 }
    TenantScope.with_company(clock_demo_alpha.id) do
      Timekeeping::PhoneClock.new(context: clock_link_a, actor: clock_worker_a, link: clock_link_a).recover!(
        action_key: "iso-wl-#{SecureRandom.hex(4)}", recovery_kind: "outage_shift", recovery_source: "outage",
        reason: "Outage recovery", clocked_in_at: at.call(10, 0), clocked_out_at: at.call(11, 0),
        breaks: [ { "break_type" => "unpaid_meal", "started_at" => at.call(10, 10), "ended_at" => at.call(10, 41) } ]
      )
    end
  end

  # Worker A's assignment gets a work category to switch to (p3.02), written
  # directly so it works whether or not Phone clock is on in this example.
  def clock_switch_category_id!
    @clock_switch_category_id ||= begin
      assign_review_group!(clock_demo_alpha, clock_emp_a, staff)
      TenantScope.with_company(clock_demo_alpha.id) do
        category = TimekeepingWorkCategory.create!(company: clock_demo_alpha, name: "Isolation Prep", code: "IP", status: "active",
          created_by_user: staff)
        subject = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        assignment = TimekeepingWorkerAssignment.active.find_by!(company_id: clock_demo_alpha.id, clock_subject_id: subject.id)
        TimekeepingWorkerAssignmentCategory.create!(company: clock_demo_alpha, worker_assignment: assignment, work_category: category)
        category.id
      end
    end
  end

  def w9_isolation_entries
    {
      "line1_name" => "Jordan Reyes",
      "line2_business_name" => "",
      "line3a_tax_classification" => "individual_sole_proprietor",
      "line3b_foreign_partners" => false,
      "line5_address" => "100 Main St",
      "line6_city" => "Tamuning",
      "line6_state" => "GU",
      "line6_zip" => "96913",
      "tin_type" => "ssn",
      "tin" => "899-43-1010",
      "backup_withholding_item2_struck" => false,
      "us_person_certified" => true
    }
  end

  def route_link(route, default_link, contractor_link, clock_link = nil)
    meta = ENDPOINT_MANIFEST.fetch(route)
    return clock_link if meta[:demo_only] && clock_link
    return contractor_link if meta[:contractor_only]

    default_link
  end

  def clock_link_headers(link, subject: link.user.clerk_id, azp: clock_demo_alpha_origin, origin: azp, **claims)
    link_headers(link, subject: subject, azp: azp, **claims).merge("Origin" => origin)
  end

  def seed_clock_shift!(target_link, action_key:)
    TenantScope.with_company(target_link.company_id) do
      Timekeeping::PhoneClock.new(context: target_link, actor: target_link.user, link: target_link)
        .clock_in!(action_key: action_key)
      TimekeepingShift.joins(:clock_subject)
        .find_by!(company_id: target_link.company_id, timekeeping_clock_subjects: { employee_id: target_link.employee_id })
    end
  end

  def send_employee_request(template, path:, headers:, body: nil)
    verb = template.first.downcase.to_sym
    req_headers = headers.dup
    if body
      req_headers["CONTENT_TYPE"] = "application/json"
      public_send(verb, path, params: body.to_json, headers: req_headers)
    else
      public_send(verb, path, headers: req_headers)
    end
  end

  # REQUIRE_MFA is on here, so every login, employee-only ones included, has
  # an enrolled, freshly verified second factor unless a test says otherwise.
  def bearer(subject, **options)
    super(subject, fva: [ 0, 0 ], two_factor_enabled: true, **options)
  end

  def link_headers(link, subject: link.user.clerk_id, azp: alpha_origin, **claims)
    bearer(subject, azp: azp, **claims).merge("X-Employee-Link-Id" => link.id.to_s)
  end

  ENTRY_CHANGE_WRITES = %w[/api/v1/employee/clock/entry_changes/withdrawals /api/v1/employee/clock/entry_changes/change_requests].freeze

  # A short entry the worker logged themselves (AP-6), each on its own earlier day.
  def seed_logged_entry!(target_link)
    @logged_entry_seq = (@logged_entry_seq || 0) + 1
    day = PayrollBusinessClock.today - (@logged_entry_seq + 1)
    clocked_in_at = Time.find_zone!("Pacific/Guam").local(day.year, day.month, day.day, 6, 0)
    TenantScope.with_company(target_link.company_id) do
      Timekeeping::PhoneClock.new(context: target_link, actor: target_link.user, link: target_link).recover!(
        action_key: "iso-logged-#{SecureRandom.hex(4)}", recovery_kind: "completed_work", recovery_source: nil, reason: nil,
        clocked_in_at: clocked_in_at.iso8601, clocked_out_at: (clocked_in_at + 30.minutes).iso8601
      )
    end
    [ TenantScope.with_company(target_link.company_id) do
      TimekeepingShift.joins(:clock_subject).where(company_id: target_link.company_id, clocked_in_at: clocked_in_at,
        timekeeping_clock_subjects: { employee_id: target_link.employee_id }).sole.id
    end, clocked_in_at ]
  end

  def entry_change_body(route, body, target_link)
    shift_id, clocked_in_at = seed_logged_entry!(target_link)
    return body.merge(shift_id: shift_id) if route.last.end_with?("/withdrawals")

    body.merge(shift_id: shift_id, clocked_in_at: clocked_in_at.iso8601, clocked_out_at: (clocked_in_at + 45.minutes).iso8601)
  end

  def link_routes
    self.class.mounted_employee_routes.select { |route| ENDPOINT_MANIFEST.fetch(route)[:kind] == :link }
  end

  def seed_active_consent!(employee, link, kind: "pay_statements")
    disclosure = DeliveryDisclosure.current_for(kind)
    DeliveryConsent.create!(
      company: employee.company, user: link.user, employee: employee, employee_account_link: link,
      delivery_disclosure: disclosure, kind: kind, disclosure_version: disclosure.version,
      disclosure_digest: disclosure.digest, given_at: 1.hour.ago, method: "employee_portal_checkbox"
    )
  end

  # Everything an employee-app write can change for one employee and link.
  def employee_write_snapshot(employee, link)
    employee.reload
    {
      employee: employee.attributes.except("updated_at"),
      link: link.reload.attributes.except("updated_at"),
      emergency_contacts: EmployeeEmergencyContact.where(employee_id: employee.id).order(:id).map { |c| c.attributes.except("updated_at") },
      change_requests: EmployeeChangeRequest.where(employee_id: employee.id).order(:id).map { |r| r.attributes.except("updated_at") },
      delivery_consents: DeliveryConsent.where(employee_id: employee.id).order(:id).map { |c| c.attributes.except("updated_at") },
      delivery_preferences: DeliveryPreference.where(employee_id: employee.id).order(:id).map { |p| p.attributes.except("updated_at") },
      w4_drafts: EmployeeW4Draft.for_link(link).order(:id).map(&:attributes),
      w4_signatures: EmployeeW4Signature.where(employee_id: employee.id).order(:id).map(&:attributes),
      changes_to_confirm: EmployeeContactChangeToConfirm.where(employee_id: employee.id).order(:id).map { |c| c.attributes.except("updated_at") },
      w9_submissions: EmployeeW9Submission.where(employee_id: employee.id).order(:id).map { |s| s.attributes.except("updated_at") },
      timekeeping_shifts: TimekeepingShift.joins(:clock_subject)
        .where(company_id: employee.company_id, timekeeping_clock_subjects: { employee_id: employee.id })
        .order(:id).map { |s| s.attributes.except("updated_at") },
      timekeeping_punches: TimekeepingPunch.joins(:clock_subject)
        .where(company_id: employee.company_id, timekeeping_clock_subjects: { employee_id: employee.id })
        .order(:id).map(&:attributes),
      timekeeping_clock_actions: TimekeepingClockAction.joins(:clock_subject)
        .where(company_id: employee.company_id, timekeeping_clock_subjects: { employee_id: employee.id })
        .order(:id).map(&:attributes),
      timekeeping_leave_requests: TimekeepingLeaveRequest.where(company_id: employee.company_id, employee_id: employee.id)
        .order(:id).map { |row| row.attributes.except("updated_at") }
    }
  end

  def expect_empty_not_found(context_label)
    expect(response).to have_http_status(:not_found), "#{context_label}: expected 404, got #{response.status} (#{response.body.inspect})"
    expect(response.body).to eq(""), "#{context_label}: expected empty body, got #{response.body.inspect}"
    expected = expected_cache_control(context_label)
    expect(response.headers["Cache-Control"]).to eq(expected), "#{context_label}: expected Cache-Control: #{expected}"
  end

  # 1. Fail-closed route coverage guard: CI fails if a new employee route is
  # added without isolation coverage in ENDPOINT_MANIFEST. Link-scoped routes
  # are exercised automatically via `link_routes`; non-link routes are enforced
  # at runtime in every dimension via `require_all_non_link_routes_exercised!`.
  it "fails if any mounted employee route is missing from the isolation matrix" do
    expect(RlsContextGuard.mode).to eq("raise")
    mounted = self.class.mounted_employee_routes
    expect(mounted).not_to be_empty

    uncovered = mounted - ENDPOINT_MANIFEST.keys
    stale = ENDPOINT_MANIFEST.keys - mounted
    expect(uncovered).to be_empty, "Uncovered employee routes missing isolation tests: #{uncovered.inspect}"
    expect(stale).to be_empty, "Stale routes in ENDPOINT_MANIFEST no longer mounted: #{stale.inspect}"
  end

  # Positive baseline: confirm every link-scoped endpoint is actually reachable
  # (never a routing/fixture 404) under valid real authentication.
  it "reaches every link-scoped employee endpoint under valid real auth and RLS raise" do
    resources = seed_employee_resources(emp_a, link_a)
    headers = link_headers(link_a, azp: alpha_origin)
    contractor_headers = link_headers(contractor_link_a, azp: alpha_origin)
    clock_headers = clock_link_headers(clock_link_a)
    w9_preview_token = nil

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      # Keep an active pending address request for update/delete, and clear before create.
      if route == [ "POST", "/api/v1/employee/address_requests" ]
        EmployeeChangeRequest.where(employee_id: emp_a.id, status: :pending).delete_all
      elsif route.last == "/api/v1/employee/address_requests/:id"
        current_pending = EmployeeChangeRequest.where(employee_id: emp_a.id, status: :pending).last
        resources[:address_request] = current_pending || EmployeeChangeRequest.create!(
          company: alpha, employee: emp_a, requested_by: worker_a, requested_by_link: link_a,
          request_kind: "update", status: :pending,
          proposed_changes: { "address_line1" => "888 Reset St", "city" => "Tamuning", "state" => "GU", "zip" => "96913" },
          original_values: emp_a.slice(*EmployeeChangeRequest::ADDRESS_FIELDS)
        )
      elsif route.last == "/api/v1/employee/emergency_contacts/:id" && resources[:emergency_contact].reload.deleted_at.present?
        resources[:emergency_contact] = EmployeeEmergencyContact.create!(
          company: alpha, employee: emp_a, name: "Emergency Reset", relationship: "Sibling", phone: "+16715550111"
        )
      elsif route == [ "POST", "/api/v1/employee/clock/breaks/end" ]
        TenantScope.with_company(clock_demo_alpha.id) do
          clock = Timekeeping::PhoneClock.new(context: clock_link_a, actor: clock_worker_a, link: clock_link_a)
          clock.clock_in!(action_key: "iso-base-in-#{SecureRandom.hex(4)}")
          clock.start_break!(action_key: "iso-base-bs-#{SecureRandom.hex(4)}", break_type: "unpaid_meal")
        end
      elsif route == [ "POST", "/api/v1/employee/clock/breaks/worked_lunch_reports" ]
        seed_clock_unpaid_lunch!
      elsif route == [ "POST", "/api/v1/employee/clock/category_switches" ]
        # A switch needs an open shift that isn't on a break.
        TenantScope.with_company(clock_demo_alpha.id) do
          clock = Timekeeping::PhoneClock.new(context: clock_link_a, actor: clock_worker_a, link: clock_link_a)
          status = clock.status_payload["status"]
          clock.end_break!(action_key: "iso-base-cs-be-#{SecureRandom.hex(4)}") if status == "on_break"
          clock.clock_in!(action_key: "iso-base-cs-in-#{SecureRandom.hex(4)}") if status == "clocked_out"
        end
      elsif route == [ "POST", "/api/v1/employee/clock/in" ]
        TenantScope.with_company(clock_demo_alpha.id) do
          clock = Timekeeping::PhoneClock.new(context: clock_link_a, actor: clock_worker_a, link: clock_link_a)
          clock.end_break!(action_key: "iso-base-be-#{SecureRandom.hex(4)}")
          clock.clock_out!(action_key: "iso-base-out-#{SecureRandom.hex(4)}")
        end
      end

      path = resolve_path(route, resources)
      if meta[:contractor_only]
        send_employee_request(route, path: path, headers: headers, body: payload_for(route))
        expect_empty_not_found("non-contractor #{route.join(' ')}")
      elsif meta[:demo_only]
        # Phone clock is off by default for every real company until its go-live gates pass.
        send_employee_request(route, path: path, headers: headers, body: payload_for(route))
        expect(response).to have_http_status(:not_found), "real-company demo-only #{route.join(' ')} returned #{response.status}"
        expect(response.parsed_body).to eq("code" => "module_switched_off")
      end

      active_headers = if meta[:demo_only]
        clock_headers
      elsif meta[:contractor_only]
        contractor_headers
      else
        headers
      end
      body = payload_for(route)
      body[:preview_token] = w9_preview_token if route.last == "/api/v1/employee/w9/sign"
      if route.last == "/api/v1/employee/clock/exceptions"
        # The logged entries seeded for the entry-change routes are not clock shifts.
        clock_shift = TenantScope.with_company(clock_demo_alpha.id) { TimekeepingShift.where(company_id: clock_demo_alpha.id).where.not(entry_source: "manual_recovery").last }
        body = body.merge(shift_id: clock_shift.id) if clock_shift
      end
      body = entry_change_body(route, body, clock_link_a) if ENTRY_CHANGE_WRITES.include?(route.last)
      send_employee_request(route, path: path, headers: active_headers, body: body)
      if route.last == "/api/v1/employee/w9/preview"
        w9_preview_token = response.parsed_body.dig("data", "preview_token")
      end
      if meta[:signing_locked]
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("code" => "w4_signing_unavailable")
      elsif route.last == "/api/v1/employee/profile/email/confirm"
        # The dummy verification_id reaches the code check itself, so this
        # specific error proves auth, link, feature, and step-up all passed.
        expect(response).to have_http_status(:unprocessable_content), "Baseline confirm returned #{response.status} (#{response.body})"
        expect(response.parsed_body).to eq("error" => "The verification code is invalid or expired.")
      else
        expect([ 200, 201, 202 ]).to include(response.status),
          "Baseline #{route.join(' ')} returned #{response.status} (#{response.body})"
      end
    end
  end

  # Positive baseline for time-only entry: a demo grant opens for its own
  # login from the demo's own subdomain, with no origin check stubbed.
  it "opens a real demo time-only grant for its own login under valid real auth and RLS raise" do
    headers = time_only_grant_headers(clock_time_only_grant)
    get "/api/v1/employee/time_only", headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("purpose" => "costing")

    post "/api/v1/employee/time_only/entries", as: :json, headers: headers,
      params: { action_key: "iso-own-baseline", work_date: PayrollBusinessClock.today.iso8601, minutes: 30, description: "Isolation" }
    expect(response).to have_http_status(:created), response.body
    TenantScope.with_company(clock_demo_alpha.id) do
      expect(TimekeepingTimeOnlyEntry.sole).to have_attributes(grant_id: clock_time_only_grant.id, user_id: clock_time_only_contributor.id)
    end

    TIME_ONLY_SUMMARY_PATHS.each do |path|
      get path, headers: headers
      expect(response).to have_http_status(:ok), "#{path} returned #{response.status}"
    end
    get "/api/v1/employee/time_only/summary", headers: headers
    expect(response.parsed_body.dig("totals", "minutes")).to eq(30)
  end

  # 2. Cross-company isolation across EVERY employee endpoint.
  it "enforces cross-company isolation across every employee endpoint" do
    require_all_non_link_routes_exercised!(:cross_company) do
    resources_a = seed_employee_resources(emp_a, link_a)
    resources_bravo = seed_employee_resources(emp_bravo, link_bravo)
    clock_bravo_shift = seed_clock_shift!(clock_link_bravo, action_key: "ck-iso-cross-co-bravo")

    # Link-scoped routes:
    # (a) bravo link presented on alpha's subdomain -> 404
    # (b) bravo resource IDs requested through alpha link -> 404
    # (c) spoofed X-Company-Id header never exposes bravo data
    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      bravo_path = resolve_path(route, resources_bravo)
      bravo_link = route_link(route, link_bravo, contractor_link_bravo, clock_link_bravo)
      alpha_link = route_link(route, link_a, contractor_link_a, clock_link_a)
      cross_headers = meta[:demo_only] ? clock_link_headers(bravo_link, azp: clock_demo_alpha_origin) : link_headers(bravo_link, azp: alpha_origin)
      send_employee_request(route, path: bravo_path, headers: cross_headers, body: payload_for(route))
      expect_empty_not_found("cross-company subdomain #{route.join(' ')}")

      if meta[:resource]
        send_employee_request(route, path: bravo_path, headers: link_headers(alpha_link, azp: alpha_origin), body: payload_for(route))
        expect_empty_not_found("cross-company resource #{route.join(' ')}")
      end

      if meta[:access] == :read && !meta[:resource]
        alpha_path = resolve_path(route, resources_a)
        read_headers = if meta[:demo_only]
          clock_link_headers(alpha_link, azp: clock_demo_alpha_origin).merge("X-Company-Id" => clock_demo_bravo.id.to_s)
        else
          link_headers(alpha_link, azp: alpha_origin).merge("X-Company-Id" => bravo.id.to_s)
        end
        send_employee_request(route, path: alpha_path, headers: read_headers)
        if meta[:signing_locked]
          expect(response).to have_http_status(:not_found)
          expect(response.parsed_body).to eq("code" => "w4_signing_unavailable")
          next
        end
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("Bravo Manager", "300 Palm Dr", "jordan.bravo@example.net")
        if route.last == "/api/v1/employee/statements"
          expect(response.parsed_body.fetch("statements").pluck("id")).not_to include(resources_bravo[:statement].id.to_s)
        elsif route.last == "/api/v1/employee/tax_forms"
          expect(response.parsed_body.fetch("tax_forms").pluck("id")).not_to include(resources_bravo[:tax_form].id.to_s)
        elsif route.last == "/api/v1/employee/clock"
          expect(response.parsed_body["active_shift"]).to be_nil
          expect(response.parsed_body.fetch("recent_shifts").pluck("id")).not_to include(clock_bravo_shift.id.to_s)
        end
      end
    end

    # GET /api/v1/employee/links on alpha subdomain hides bravo link.
    exercise_time_only_destinations!(:cross_company, bearer("user_iso_a", azp: alpha_origin))
    # The login's own demo grant, from another demo's or a live client's
    # subdomain, or sent by a page on another subdomain.
    expect_time_only_grant_refused!(:cross_company_azp, time_only_grant_headers(clock_time_only_grant, azp: clock_demo_bravo_origin))
    expect_time_only_grant_refused!(:cross_company_live_azp, time_only_grant_headers(clock_time_only_grant, azp: alpha_origin))
    expect_time_only_grant_refused!(:cross_company_origin, time_only_grant_headers(clock_time_only_grant, origin: clock_demo_bravo_origin))
    get "/api/v1/employee/links", headers: bearer("user_iso_a", azp: alpha_origin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links").pluck("id")).to eq([ link_a.id ])

    # POST /api/v1/employee/links/claim rejects bravo invite from alpha subdomain and cross-org invite.
    bravo_invite = invite!(create(:employee, company: bravo, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30)),
      actor: create(:user, role: :admin, company: bravo, organization: organization), delivery: "code")
    post "/api/v1/employee/links/claim",
      params: activation_params(bravo_invite.link.employee, code: bravo_invite.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(bravo_invite.link.reload).to be_invited

    other_org_company = create(:company, name: "Other Org Co")
    enable_all_employee_features!(other_org_company)
    other_org_emp = create(:employee, company: other_org_company, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30))
    other_org_invite = invite!(other_org_emp, actor: create(:user, role: :admin, company: other_org_company), delivery: "code")
    post "/api/v1/employee/links/claim",
      params: activation_params(other_org_emp, code: other_org_invite.code).except(:email).to_json,
      headers: bearer("user_iso_a").merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(other_org_invite.link.reload).to be_invited

    # POST /api/v1/employee/links/reactivate rejects bravo invite from alpha subdomain.
    rehire_user = create(:user, company: bravo, organization: organization, role: :portal_employee, clerk_id: "user_iso_rehire",
      active: false, deactivated_at: 20.minutes.ago, deactivation_reason: "last_employee_link_closed", invitation_status: "accepted")
    EmployeeAccountLink.create!(user: rehire_user, company: bravo, employee: bravo_invite.link.employee, status: "revoked", revoked_at: 20.minutes.ago)
    clerk_session!("sess_user_iso_rehire", user_id: "user_iso_rehire", created_at: 10.minutes.ago)
    post "/api/v1/employee/links/reactivate",
      params: activation_params(bravo_invite.link.employee, code: bravo_invite.code).except(:email).to_json,
      headers: bearer("user_iso_rehire", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(rehire_user.reload).not_to be_active

    # POST /api/v1/employee/activation refuses an Alpha employee's details against Bravo's invite.
    # (Bravo's own details from Alpha's subdomain are covered by the example below.)
    post_activation(activation_params(emp_a, code: bravo_invite.code, ssn_last4: emp_a.ssn_digits.last(4)), origin: alpha_origin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("error" => Api::V1::EmployeePortal::ActivationsController::FAILED, "code" => "activation_failed")
    expect(bravo_invite.link.reload).to have_attributes(status: "invited", user_id: nil)
    end
  end

  # Activation for a company with an enabled subdomain refuses a browser Origin
  # from another client's subdomain with the same generic activation_failed
  # answer (revealing nothing about the invite), succeeds from its own subdomain
  # or without an Origin header, and Bind (/auth/me) still refuses a token whose
  # azp names another company's subdomain.
  it "refuses activation from another company's subdomain and binds only on the invite company's own subdomain" do
    bravo_emp = create(:employee, company: bravo, first_name: "Riley", last_name: "Santos", date_of_birth: Date.new(1990, 4, 12))
    bravo_invite = invite!(bravo_emp, actor: create(:user, role: :admin, company: bravo, organization: organization), delivery: "code")

    # Bravo's invitee with correct DOB and SSN-4 from Alpha's origin is refused
    # with the same generic failure and leaves the invite untouched.
    post_activation(activation_params(bravo_emp, code: bravo_invite.code), origin: alpha_origin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("error" => Api::V1::EmployeePortal::ActivationsController::FAILED, "code" => "activation_failed")
    expect(bravo_invite.link.reload).to have_attributes(status: "invited", user_id: nil, failed_activation_attempts: 0)
    expect(clerk_invitations).to be_empty

    # Same-origin activation from Bravo's own subdomain succeeds and redirects to Bravo.
    post_activation(activation_params(bravo_emp, code: bravo_invite.code), origin: bravo_origin)
    expect_sign_up_started
    link = bravo_invite.link.reload
    expect(link).to have_attributes(status: "invited", company_id: bravo.id)
    expect(link.user).to have_attributes(company_id: bravo.id, clerk_id: nil)
    expect(clerk_invitations.last.fetch(:redirect_url)).to eq("#{bravo_origin}/sign-up")

    # Bind (/auth/me) still refuses a foreign azp and accepts Bravo's own azp.
    metadata = { "payroll_employee_link_id" => link.id, "payroll_invite_generation" => link.invite_generation }
    bind = lambda do |azp|
      TenantScope.as_system(reason: "Check the employee bind subdomain rule") do
        ApplicationRecord.transaction { EmployeeLinks::Bind.lock_link(link.user, metadata, azp: azp) }
      end
    end
    expect(bind.call(alpha_origin)).to be_nil
    expect(bind.call(bravo_origin)).to eq(link)
    expect(link.reload).to have_attributes(status: "invited", user_id: link.user_id)
  end

  it "allows activation without an Origin header and keeps current behavior for companies without a subdomain" do
    bravo_emp = create(:employee, company: bravo, first_name: "Morgan", last_name: "Cruz", date_of_birth: Date.new(1993, 8, 22))
    bravo_invite = invite!(bravo_emp, actor: create(:user, role: :admin, company: bravo, organization: organization), delivery: "code")

    post_activation(activation_params(bravo_emp, code: bravo_invite.code, email: "morgan.no.origin@example.net"))
    expect_sign_up_started
    expect(bravo_invite.link.reload.user).to have_attributes(company_id: bravo.id, clerk_id: nil)

    shared_co = create(:company, organization: organization, name: "Shared Co", subdomain_slug: nil)
    enable_employee_app!(shared_co, subdomain: false)
    shared_emp = create(:employee, company: shared_co, first_name: "Devon", last_name: "Lim", date_of_birth: Date.new(1991, 11, 5))
    shared_invite = invite!(shared_emp, actor: create(:user, role: :admin, company: shared_co, organization: organization), delivery: "code")

    post_activation(activation_params(shared_emp, code: shared_invite.code, email: "devon.shared@example.net"),
      origin: EmployeeLinkHelpers::APP_URL)
    expect_sign_up_started
    expect(shared_invite.link.reload.user).to have_attributes(company_id: shared_co.id, clerk_id: nil)
  end

  # 3. Cross-employee isolation (same company) across EVERY employee endpoint.
  it "enforces cross-employee isolation within the same company across every employee endpoint" do
    require_all_non_link_routes_exercised!(:cross_employee) do
    resources_a = seed_employee_resources(emp_a, link_a)
    resources_b = seed_employee_resources(emp_b, link_b)
    clock_b_shift = seed_clock_shift!(clock_link_b, action_key: "ck-iso-cross-emp-b")
    headers_a = link_headers(link_a, azp: alpha_origin)

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      if meta[:resource]
        b_path = resolve_path(route, resources_b)
        send_employee_request(route, path: b_path, headers: headers_a, body: payload_for(route))
        expect_empty_not_found("cross-employee resource #{route.join(' ')}")
      elsif meta[:access] == :read
        a_path = resolve_path(route, resources_a)
        read_headers = if meta[:demo_only]
          clock_link_headers(clock_link_a)
        elsif meta[:contractor_only]
          link_headers(contractor_link_a, azp: alpha_origin)
        else
          headers_a
        end
        send_employee_request(route, path: a_path, headers: read_headers)
        if meta[:signing_locked]
          expect(response).to have_http_status(:not_found)
          expect(response.parsed_body).to eq("code" => "w4_signing_unavailable")
          next
        end
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("Casey", "casey.emp@example.net", "casey.contractor@example.net", "200 Oak Ave", "Emergency #{emp_b.id}")
        if route.last == "/api/v1/employee/statements"
          expect(response.parsed_body.fetch("statements").pluck("id")).not_to include(resources_b[:statement].id.to_s)
        elsif route.last == "/api/v1/employee/tax_forms"
          expect(response.parsed_body.fetch("tax_forms").pluck("id")).not_to include(resources_b[:tax_form].id.to_s)
        elsif route.last == "/api/v1/employee/clock"
          expect(response.parsed_body["active_shift"]).to be_nil
          expect(response.parsed_body.fetch("recent_shifts").pluck("id")).not_to include(clock_b_shift.id.to_s)
        end
      end
    end

    # GET /api/v1/employee/links never returns another employee's links.
    exercise_time_only_destinations!(:cross_employee, bearer("user_iso_a", azp: alpha_origin))
    get "/api/v1/employee/links", headers: bearer("user_iso_a", azp: alpha_origin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links").pluck("id")).to eq([ link_a.id ])

    # Claim, reactivate, activation reject another employee's invite/details.
    stranger_emp = create(:employee, company: alpha, first_name: "Taylor", last_name: "Ng", date_of_birth: Date.new(1985, 8, 20))
    stranger_invite = invite!(stranger_emp, actor: staff, delivery: "code")

    post "/api/v1/employee/links/claim",
      params: activation_params(stranger_emp, code: stranger_invite.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(stranger_invite.link.reload).to be_invited

    deactivated_a = create(:user, company: alpha, organization: organization, role: :portal_employee, clerk_id: "user_iso_deact_a",
      active: false, deactivated_at: 20.minutes.ago, deactivation_reason: "last_employee_link_closed", invitation_status: "accepted")
    clerk_session!("sess_user_iso_deact_a", user_id: "user_iso_deact_a", created_at: 10.minutes.ago)
    post "/api/v1/employee/links/reactivate",
      params: activation_params(stranger_emp, code: stranger_invite.code).except(:email).to_json,
      headers: bearer("user_iso_deact_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(deactivated_a.reload).not_to be_active

    post_activation(activation_params(emp_a, code: stranger_invite.code))
    expect(response).to have_http_status(:unprocessable_content)
    end
  end

  # 3b. Writes without a resource ID take their employee from the link alone:
  # with A's link, each one changes A and never B, even when the body names B.
  it "applies same-company writes without a resource ID to the presenting link's employee only" do
    seed_employee_resources(emp_a, link_a)
    seed_employee_resources(emp_b, link_b)
    seed_active_consent!(emp_b, link_b)
    EmployeeChangeRequest.where(employee_id: emp_a.id, status: :pending).delete_all
    headers_a = link_headers(link_a, azp: alpha_origin)
    contractor_headers_a = link_headers(contractor_link_a, azp: alpha_origin)
    clock_headers_a = clock_link_headers(clock_link_a)
    a_before = employee_write_snapshot(emp_a, link_a)
    b_before = employee_write_snapshot(emp_b, link_b)
    contractor_b_before = employee_write_snapshot(contractor_b, contractor_link_b)
    clock_b_before = employee_write_snapshot(clock_emp_b, clock_link_b)
    consent_audits = ->(link, event) { AuditLog.where(action: "employee_delivery_consents##{event}", record_id: link.id) }
    delivered_emails = []
    allow(PortalNotifications::Transport).to receive(:deliver) do |payload, **|
      delivered_emails << payload
      { "id" => "msg_iso_#{delivered_emails.size}" }
    end
    issued_email_verification = {}

    # Ordered: email code is issued before it is confirmed; consent is given before it is withdrawn.
    w9_preview_token = nil
    effects = {
      [ "PATCH", "/api/v1/employee/profile/phone" ] => lambda {
        expect(emp_a.reload.phone).not_to eq(a_before[:employee]["phone"])
        expect(emp_a.phone).to end_with("5550199")
      },
      [ "POST", "/api/v1/employee/profile/email" ] => lambda {
        expect(link_a.reload.profile_email_challenge).to be_present
        expect(a_before[:link]["profile_email_challenge"]).to be_nil
        verification_id = response.parsed_body.fetch("verification_id")
        code = delivered_emails.last.fetch(:text)[/\b(\d{6})\b/, 1]
        expect(verification_id).to be_present
        expect(code).to match(/\A\d{6}\z/)
        issued_email_verification.replace(verification_id: verification_id, code: code)
      },
      [ "POST", "/api/v1/employee/profile/email/confirm" ] => lambda {
        expect(emp_a.reload.email).to eq("verified.new@example.net")
        expect(emp_a.email).not_to eq(a_before[:employee]["email"])
        expect(emp_a.email_verified_at).to be_present
      },
      [ "POST", "/api/v1/employee/emergency_contacts" ] => lambda {
        expect(EmployeeEmergencyContact.where(employee_id: emp_a.id, name: "Sam Santos").count).to eq(1)
      },
      [ "POST", "/api/v1/employee/address_requests" ] => lambda {
        expect(EmployeeChangeRequest.where(employee_id: emp_a.id, status: :pending).sole.proposed_changes)
          .to include("address_line1" => "450 Updated Ln")
      },
      [ "POST", "/api/v1/employee/delivery_consents/keep_paper" ] => lambda {
        expect(DeliveryPreference.where(employee_id: emp_a.id, kind: "w2gu").sole.employee_account_link_id).to eq(link_a.id)
      },
      [ "POST", "/api/v1/employee/terms_acceptance" ] => lambda {
        # Link A agreed to an earlier version just before this request (see the
        # loop below), so this records exactly one new acceptance, on A only.
        current = EmployeeTermsVersion.current.version
        accepted = AuditLog.where(action: "employee_links#terms_accepted", record_type: EmployeeLinks::AUDIT_RECORD_TYPE)
        expect(response.parsed_body.dig("terms", "accepted")).to be(true)
        expect(accepted.map { |row| [ row.record_id, row.company_id, row.user_id, row.metadata["terms_version"] ] })
          .to eq([ [ link_a.id, link_a.company_id, link_a.user_id, current ] ])
        expect(accepted.where(record_id: link_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/delivery_consents" ] => lambda {
        expect(DeliveryConsent.active.where(employee_id: emp_a.id, kind: "pay_statements").count).to eq(1)
      },
      [ "POST", "/api/v1/employee/delivery_consents/w2gu_access_proof/pdf" ] => lambda {
        expect(response.parsed_body["access_proof_token"]).to be_present
        expect(consent_audits.call(link_a, "w2gu_access_proof").count).to eq(1)
        expect(consent_audits.call(link_b, "w2gu_access_proof")).to be_empty
      },
      [ "POST", "/api/v1/employee/delivery_consents/withdraw" ] => lambda {
        expect(DeliveryConsent.where(employee_id: emp_a.id, kind: "pay_statements").sole.withdrawn_at).to be_present
      },
      # The number step answers and writes nothing, for A or B.
      [ "POST", "/api/v1/employee/w9/check_tin" ] => lambda {
        expect(response.parsed_body).to eq("data" => { "ok" => true })
        expect(EmployeeAccountLink.where(id: [ contractor_link_a.id, contractor_link_b.id ]).where.not(w9_signing_preview: nil)).to be_empty
        expect(EmployeeW9Submission.where(employee_id: [ contractor_a.id, contractor_b.id ])).to be_empty
      },
      [ "POST", "/api/v1/employee/w9/preview" ] => lambda {
        expect(response.parsed_body.dig("data", "payload_sha256")).to be_present
        w9_preview_token = response.parsed_body.dig("data", "preview_token")
        expect(EmployeeW9Submission.where(employee_id: contractor_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/w9/sign" ] => lambda {
        expect(EmployeeW9Submission.where(employee_id: contractor_a.id).count).to eq(1)
        expect(EmployeeW9Submission.where(employee_id: contractor_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/in" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingShift.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id, status: "working").count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/category_switches" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        TenantScope.with_company(clock_demo_alpha.id) do
          expect(TimekeepingWorkCategorySwitch.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id).count).to eq(1)
          expect(TimekeepingWorkCategorySwitch.where(company_id: clock_demo_alpha.id).where.not(clock_subject_id: subject_a.id)).to be_empty
        end
      },
      [ "POST", "/api/v1/employee/clock/breaks/start" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingBreak.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id, status: "active").count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/breaks/end" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingBreak.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id, status: "completed").count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/out" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingShift.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id, status: "completed").count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/exceptions" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingShiftException.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id).count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/cutoff_notice/acknowledge" ] => lambda {
        expect(TimekeepingCutoffAcknowledgement.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id).count).to eq(1)
        expect(TimekeepingCutoffAcknowledgement.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/recoveries" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        expect(TimekeepingRecoveryEvent.where(company_id: clock_demo_alpha.id, clock_subject_id: subject_a.id).count).to eq(1)
        expect(TimekeepingClockSubject.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/clock/entry_changes/withdrawals" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          withdrawn = TimekeepingShiftChangeRequest.where(company_id: clock_demo_alpha.id, kind: "withdrawal")
          expect(withdrawn.pluck(:employee_id)).to eq([ clock_emp_a.id ])
          expect(TimekeepingShift.find(withdrawn.sole.shift_id).status).to eq("withdrawn")
        end
      },
      [ "POST", "/api/v1/employee/clock/entry_changes/change_requests" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          expect(TimekeepingShiftChangeRequest.where(company_id: clock_demo_alpha.id, kind: "change", status: "pending").pluck(:employee_id))
            .to eq([ clock_emp_a.id ])
        end
      },
      # Ordered: a request exists before it is cancelled, and is cancelled before the undo.
      [ "POST", "/api/v1/employee/leave_requests" ] => lambda {
        expect(TimekeepingLeaveRequest.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id, status: "pending").count).to eq(1)
        expect(TimekeepingLeaveRequest.where(employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/leave_requests/cancel" ] => lambda {
        expect(TimekeepingLeaveRequest.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id).sole.status).to eq("cancelled")
        expect(TimekeepingLeaveRequest.where(employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/leave_requests/undo_cancel" ] => lambda {
        expect(TimekeepingLeaveRequest.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id).sole.status).to eq("pending")
        expect(TimekeepingLeaveRequest.where(employee_id: clock_emp_b.id)).to be_empty
      },
      [ "POST", "/api/v1/employee/work_lines/day_logs" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          expect(TimekeepingWorkLog.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id, kind: "day_log").count).to eq(1)
          expect(TimekeepingWorkLog.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
        end
      },
      [ "POST", "/api/v1/employee/work_lines/splits" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          expect(TimekeepingWorkLog.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id, kind: "shift_split").count).to eq(1)
          expect(TimekeepingWorkLog.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
        end
      },
      [ "POST", "/api/v1/employee/statement_email" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          expect(WorkerStatementLink.where(company_id: clock_demo_alpha.id).pluck(:employee_id, :origin, :statement_ref))
            .to eq([ [ clock_emp_a.id, "self", @clock_stub_id.to_s ] ])
        end
        expect(PortalNotifications::Transport).to have_received(:deliver)
          .with(hash_including(to: "demo.clock.a@demo-iso.example"), idempotency_key: /\Aworker-statement-link-/)
      },
      [ "PATCH", "/api/v1/employee/kiosk_pin" ] => lambda {
        TenantScope.with_company(clock_demo_alpha.id) do
          credential_a = TimekeepingKioskWorkerCredential.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
          expect(credential_a.configured_by_user_id).to eq(clock_worker_a.id)
          expect(Timekeeping::KioskPinVerifier.verify_pin("5821", credential_a.pin_verifier)).to be(true)
          expect(TimekeepingKioskWorkerCredential.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
        end
        expect(response.body).not_to include("5821")
      },
      [ "POST", "/api/v1/employee/kiosk_pin/generate" ] => lambda {
        generated_pin = response.parsed_body.fetch("pin")
        expect(generated_pin).to match(/\A\d{6}\z/)
        TenantScope.with_company(clock_demo_alpha.id) do
          credential_a = TimekeepingKioskWorkerCredential.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
          expect(credential_a.configured_by_user_id).to eq(clock_worker_a.id)
          expect(Timekeeping::KioskPinVerifier.verify_pin(generated_pin, credential_a.pin_verifier)).to be(true)
          expect(TimekeepingKioskWorkerCredential.where(company_id: clock_demo_alpha.id, employee_id: clock_emp_b.id)).to be_empty
        end
      },
      # Last, so the recovered shift it reports on doesn't change the clock
      # effects' shift counts above.
      [ "POST", "/api/v1/employee/clock/breaks/worked_lunch_reports" ] => lambda {
        subject_a = TimekeepingClockSubject.find_by!(company_id: clock_demo_alpha.id, employee_id: clock_emp_a.id)
        TenantScope.with_company(clock_demo_alpha.id) do
          reports = TimekeepingShiftException.where(company_id: clock_demo_alpha.id,
            exception_type: TimekeepingShiftException::MEAL_INTERRUPTION_REPORT)
          expect(reports.where(clock_subject_id: subject_a.id).count).to eq(1)
          expect(reports.where.not(clock_subject_id: subject_a.id)).to be_empty
        end
      }
    }
    locked_writes = link_routes.select { |route| ENDPOINT_MANIFEST.fetch(route).values_at(:access, :signing_locked) == [ :write, true ] }
    locked_writes.each do |route|
      send_employee_request(route, path: route.last, headers: headers_a, body: { employee_id: emp_b.id, employee_account_link_id: link_b.id })
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "w4_signing_unavailable")
      expect(employee_write_snapshot(emp_a, link_a)).to eq(a_before)
      expect(employee_write_snapshot(emp_b, link_b)).to eq(b_before)
    end
    no_id_writes = link_routes.select { |route| ENDPOINT_MANIFEST.fetch(route).values_at(:access, :resource) == [ :write, nil ] }
    expect((effects.keys + locked_writes).sort).to eq(no_id_writes.sort), "Every link-scoped write without a resource ID needs an effect check here"

    effects.each do |route, expect_effect_on_a|
      # A real unpaid lunch to report, before the payload names it.
      seed_clock_unpaid_lunch! if route.last == "/api/v1/employee/clock/breaks/worked_lunch_reports"
      # None of these routes takes a target selector; the body names B anyway.
      meta = ENDPOINT_MANIFEST.fetch(route)
      contractor_route = meta[:contractor_only]
      demo_clock_route = meta[:demo_only]
      base_payload = route.last == "/api/v1/employee/profile/email/confirm" ? issued_email_verification : payload_for(route)
      base_payload[:preview_token] = w9_preview_token if route.last == "/api/v1/employee/w9/sign"
      if route.last == "/api/v1/employee/clock/exceptions"
        # The logged entries seeded for the entry-change routes are not clock shifts.
        clock_shift = TenantScope.with_company(clock_demo_alpha.id) { TimekeepingShift.where(company_id: clock_demo_alpha.id).where.not(entry_source: "manual_recovery").last }
        base_payload = base_payload.merge(shift_id: clock_shift.id) if clock_shift
      end
      base_payload = entry_change_body(route, base_payload, clock_link_a) if ENTRY_CHANGE_WRITES.include?(route.last)
      spoofed_emp = demo_clock_route ? clock_emp_b : (contractor_route ? contractor_b : emp_b)
      spoofed_link = demo_clock_route ? clock_link_b : (contractor_route ? contractor_link_b : link_b)
      body = base_payload.merge(employee_id: spoofed_emp.id, employee_account_link_id: spoofed_link.id)
      request_headers = if demo_clock_route
        clock_headers_a
      elsif contractor_route
        contractor_headers_a
      else
        headers_a
      end
      if route.last == "/api/v1/employee/terms_acceptance"
        # A real earlier answer, so A hasn't accepted the version in effect and
        # the request has to write one (the spec default only fills in links
        # with no recorded answer at all).
        TenantScope.with_company(link_a.company_id) do
          EmployeeLinks.audit!(link_a, "sign_up_started", user: link_a.user, metadata: { terms_version: "isolation-prior-version" })
        end
      end
      send_employee_request(route, path: route.last, headers: request_headers, body: body)
      expect([ 200, 201, 202 ]).to include(response.status), "#{route.join(' ')} returned #{response.status} (#{response.body})"
      expect_effect_on_a.call
      expect(employee_write_snapshot(emp_b, link_b)).to eq(b_before), "#{route.join(' ')} with A's link changed Employee B"
      expect(employee_write_snapshot(contractor_b, contractor_link_b)).to eq(contractor_b_before),
        "#{route.join(' ')} with A's link changed Contractor B"
      expect(employee_write_snapshot(clock_emp_b, clock_link_b)).to eq(clock_b_before),
        "#{route.join(' ')} with A's link changed Clock Employee B"
    end
  end

  # 4. Cross-link isolation across EVERY employee endpoint.
  it "enforces cross-link isolation across every employee endpoint" do
    require_all_non_link_routes_exercised!(:cross_link) do
    resources_b = seed_employee_resources(emp_b, link_b)
    resources_bravo = seed_employee_resources(emp_bravo, link_bravo)

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      # Worker A presenting Worker B's link header -> 404.
      b_path = resolve_path(route, resources_b)
      other_link = route_link(route, link_b, contractor_link_b, clock_link_b)
      cross_link_headers = if meta[:demo_only]
        clock_link_headers(other_link, subject: clock_worker_a.clerk_id, azp: clock_demo_alpha_origin)
      else
        link_headers(other_link, subject: worker_a.clerk_id, azp: alpha_origin)
      end
      send_employee_request(route, path: b_path, headers: cross_link_headers, body: payload_for(route))
      expect_empty_not_found("cross-link other user #{route.join(' ')}")

      # Worker A presenting own alpha link header with own bravo link's resource ID -> 404.
      if ENDPOINT_MANIFEST.fetch(route)[:resource]
        bravo_path = resolve_path(route, resources_bravo)
        send_employee_request(route, path: bravo_path,
          headers: link_headers(link_a, azp: alpha_origin), body: payload_for(route))
        expect_empty_not_found("cross-link own second company resource #{route.join(' ')}")
      end
    end

    # Account routes ignore spoofed X-Employee-Link-Id and refuse claiming a link routed to another user.
    exercise_time_only_destinations!(:cross_link, bearer("user_iso_a").merge("X-Employee-Link-Id" => link_b.id.to_s))
    get "/api/v1/employee/links", headers: bearer("user_iso_a").merge("X-Employee-Link-Id" => link_b.id.to_s)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links").pluck("id")).not_to include(link_b.id)

    routed_emp = create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", email: "routed.client@example.net",
      date_of_birth: Date.new(1992, 6, 30))
    routed_user = create(:user, company: alpha, organization: organization, role: :client, name: "Jordan Reyes",
      email: "routed.client@example.net", clerk_id: "user_iso_routed")
    routed_invite = invite!(routed_emp, actor: staff, confirm_same_person_email: true)
    expect(routed_invite.link.claim_user_id).to eq(routed_user.id)

    post "/api/v1/employee/links/claim",
      params: activation_params(routed_emp, token: routed_invite.token).except(:email).to_json,
      headers: bearer("user_iso_a").merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)

    post "/api/v1/employee/links/reactivate",
      params: activation_params(routed_emp, token: routed_invite.token).except(:email).to_json,
      headers: bearer("user_iso_a").merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)

    post_activation(activation_params(routed_emp, token: routed_invite.token, email: "hijack@example.net"))
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["next"]).to eq("sign_in")
    end
  end

  # 5. Former employee (read-only and correct window) across EVERY employee endpoint.
  it "enforces former-employee read-only rules and access windows across every employee endpoint" do
    require_all_non_link_routes_exercised!(:former) do
    cutoff = Time.find_zone!("Pacific/Guam").local(2026, 7, 1, 23, 59, 59)
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 6, 20, 12)) do
      resources_before = seed_employee_resources(emp_a, link_a, pay_date: Date.new(2026, 6, 15))
      # Statement dated AFTER former_access_until must never be visible.
      future_period = create(:pay_period, :committed, company: alpha,
        start_date: Date.new(2026, 7, 2), end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 16))
      future_item = create(:payroll_item, pay_period: future_period, employee: emp_a)
      future_statement = EmployeeDocument.create!(
        company: alpha, payroll_item: future_item, revision: 1, status: "posted",
        storage_key: "employee_documents/iso/stub-future.pdf",
        sha256: Digest::SHA256.hexdigest(stub_pdf_bytes), posted_at: Time.current
      )

      # Consent given while active, so the former-window withdrawal has a real record to withdraw.
      prior_consent = seed_active_consent!(emp_a, link_a)
      link_a.update!(status: "former", former_at: Time.current, former_access_until: cutoff, former_profile_access_until: cutoff)
      contractor_link_a.update!(status: "former", former_at: Time.current, former_access_until: cutoff, former_profile_access_until: cutoff)
      clock_link_a.update!(status: "former", former_at: Time.current, former_access_until: cutoff, former_profile_access_until: cutoff)
      headers = link_headers(link_a, azp: alpha_origin)
      contractor_headers = link_headers(contractor_link_a, azp: alpha_origin)
      clock_headers = clock_link_headers(clock_link_a)

      # Phase A: Open former window -> reads allowed (within window), writes refused (404),
      # except one-tap delivery consent withdrawal (allowed per §8a).
      link_routes.each do |route|
        meta = ENDPOINT_MANIFEST.fetch(route)
        path = resolve_path(route, resources_before)
        active_headers = if meta[:demo_only]
          clock_headers
        elsif meta[:contractor_only]
          contractor_headers
        else
          headers
        end
        send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
        if (meta[:access] == :read && !meta[:signing_locked]) || meta[:former_writable]
          expect(response).to have_http_status(:ok), "Open former #{route.join(' ')} returned #{response.status}: #{response.body}"
          expect(response.parsed_body["can_clock"]).to eq(false) if route.last == "/api/v1/employee/clock"
        else
          expect_empty_not_found("open former write #{route.join(' ')}")
        end
      end

      # The one-tap withdrawal in the open window actually withdrew the consent.
      expect(prior_consent.reload).to have_attributes(withdrawn_by_user_id: worker_a.id)
      expect(prior_consent.withdrawn_at).to be_present
      expect(DeliveryConsent.active.where(employee_id: emp_a.id)).to be_empty
      expect(EmployeeContactChangeToConfirm.where(employee_id: emp_a.id, change_kind: "delivery_consent").count).to eq(1)

      # Post-cutoff statement is hidden from list, detail, and PDF.
      get "/api/v1/employee/statements", headers: headers
      expect(response.parsed_body.fetch("statements").pluck("id")).to eq([ resources_before[:statement].id.to_s ])
      get "/api/v1/employee/statements/#{future_statement.id}", headers: headers
      expect_empty_not_found("former post-cutoff statement show")
      get "/api/v1/employee/statements/#{future_statement.id}/pdf", headers: headers
      expect_empty_not_found("former post-cutoff statement pdf")

      # Phase B: Profile cutoff passed while W-2GU retention keeps former_access_until open.
      link_a.update!(former_profile_access_until: 1.day.ago, former_access_until: 30.days.from_now)
      get "/api/v1/employee/profile", headers: headers
      expect_empty_not_found("former past profile cutoff")
      get "/api/v1/employee/tax_forms", headers: headers
      expect(response).to have_http_status(:ok)

      # Phase C: Past former_access_until -> EVERY link-scoped endpoint (including withdraw) is 404,
      # and GET /links excludes it.
      link_a.update!(former_access_until: 1.minute.ago)
      contractor_link_a.update!(former_access_until: 1.minute.ago)
      clock_link_a.update!(former_access_until: 1.minute.ago)
      link_routes.each do |route|
        meta = ENDPOINT_MANIFEST.fetch(route)
        path = resolve_path(route, resources_before)
        active_headers = if meta[:demo_only]
          clock_headers
        elsif meta[:contractor_only]
          contractor_headers
        else
          headers
        end
        send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
        expect_empty_not_found("expired former #{route.join(' ')}")
      end

      exercise_time_only_destinations!(:former, bearer("user_iso_a", azp: alpha_origin))
      get "/api/v1/employee/links", headers: bearer("user_iso_a", azp: alpha_origin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links")).to be_empty

      # Activation / claim / reactivate refuse a terminated/former employee's invite.
      emp_a.update!(status: "terminated", termination_date: Date.new(2026, 6, 1))
      stale_invite = EmployeeAccountLink.create!(company: alpha, employee: emp_a, status: "invited",
        invite_token_digest: EmployeeAccountLink.token_digest("terminated-token"), invite_expires_at: 7.days.from_now)
      post_activation(activation_params(emp_a, token: "terminated-token"))
      expect(response).to have_http_status(:unprocessable_content)
      post "/api/v1/employee/links/claim",
        params: activation_params(emp_a, token: "terminated-token").except(:email).to_json,
        headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/links/reactivate",
        params: activation_params(emp_a, token: "terminated-token").except(:email).to_json,
        headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:not_found)
      expect(stale_invite.reload).to be_invited
    end
    end
  end

  # 6. Revoked link across EVERY employee endpoint.
  it "blocks revoked links across every employee endpoint" do
    require_all_non_link_routes_exercised!(:revoked) do
    resources_a = seed_employee_resources(emp_a, link_a)
    link_a.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "Lost device")
    contractor_link_a.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "Lost device")
    clock_link_a.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "Lost device")
    headers = link_headers(link_a, azp: alpha_origin)
    contractor_headers = link_headers(contractor_link_a, azp: alpha_origin)
    clock_headers = clock_link_headers(clock_link_a)

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      path = resolve_path(route, resources_a)
      active_headers = if meta[:demo_only]
        clock_headers
      elsif meta[:contractor_only]
        contractor_headers
      else
        headers
      end
      send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
      expect_empty_not_found("revoked #{route.join(' ')}")
    end

    exercise_time_only_destinations!(:revoked, bearer("user_iso_a", azp: alpha_origin))
    get "/api/v1/employee/links", headers: bearer("user_iso_a", azp: alpha_origin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links")).to be_empty

    # Revoked invite cannot activate, claim, or reactivate.
    inv = invite!(create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30)),
      actor: staff, delivery: "code")
    inv.link.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "Cancelled")

    post_activation(activation_params(inv.link.employee, code: inv.code))
    expect(response).to have_http_status(:unprocessable_content)
    post "/api/v1/employee/links/claim",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    post "/api/v1/employee/links/reactivate",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    end
  end

  # 7. Locked link across EVERY employee endpoint.
  it "blocks locked links across every employee endpoint" do
    require_all_non_link_routes_exercised!(:locked) do
    resources_a = seed_employee_resources(emp_a, link_a)
    link_a.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    contractor_link_a.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    clock_link_a.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    headers = link_headers(link_a, azp: alpha_origin)
    contractor_headers = link_headers(contractor_link_a, azp: alpha_origin)
    clock_headers = clock_link_headers(clock_link_a)

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      path = resolve_path(route, resources_a)
      active_headers = if meta[:demo_only]
        clock_headers
      elsif meta[:contractor_only]
        contractor_headers
      else
        headers
      end
      send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
      expect_empty_not_found("locked #{route.join(' ')}")
    end

    exercise_time_only_destinations!(:locked, bearer("user_iso_a", azp: alpha_origin))
    get "/api/v1/employee/links", headers: bearer("user_iso_a", azp: alpha_origin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links")).to be_empty

    # Locked invite cannot activate, claim, or reactivate.
    inv = invite!(create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30)),
      actor: staff, delivery: "code")
    inv.link.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)

    post_activation(activation_params(inv.link.employee, code: inv.code))
    expect(response).to have_http_status(:unprocessable_content)
    post "/api/v1/employee/links/claim",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    post "/api/v1/employee/links/reactivate",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a", azp: alpha_origin).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    end
  end

  # 7b. The activation-lock checks that run after the write transaction
  # reloads the link (profile writes, consent create, consent withdrawal).
  # No supported path puts an activation lock on an active link: locks are
  # written only while a link is invited and are cleared on bind/claim
  # (EmployeeAppRollout#status_of). These guards are therefore defensive, so
  # this example simulates a concurrent lock landing between admission (which
  # saw the link unlocked) and the transactional reload (which sees it locked).
  it "refuses employee writes when the link is locked between admission and the transactional reload" do
    seed_employee_resources(emp_a, link_a)
    EmployeeChangeRequest.where(employee_id: emp_a.id, status: :pending).delete_all
    consent = seed_active_consent!(emp_a, link_a)
    headers = link_headers(link_a, azp: alpha_origin)
    lock_columns = %w[failed_activation_attempts activation_locked_at activation_locked_until]
    unlock = -> { link_a.update_columns(failed_activation_attempts: 0, activation_locked_at: nil, activation_locked_until: nil) }
    guarded = [
      [ "PATCH", "/api/v1/employee/profile/phone" ],
      [ "POST", "/api/v1/employee/profile/email" ],
      [ "POST", "/api/v1/employee/emergency_contacts" ],
      [ "POST", "/api/v1/employee/address_requests" ],
      [ "POST", "/api/v1/employee/delivery_consents/withdraw" ],
      [ "POST", "/api/v1/employee/delivery_consents" ]
    ]

    # Success control: an unchanged, unlocked link passes the same reload.
    send_employee_request(guarded.first, path: guarded.first.last, headers: headers, body: payload_for(guarded.first))
    expect(response).to have_http_status(:ok), response.body
    emp_a.update_columns(phone: "+16715550100")

    locked_at_reload = 0
    allow_any_instance_of(EmployeeAccountLink).to receive(:lock!).and_wrap_original do |original, *args|
      if original.receiver.id == link_a.id
        locked_at_reload += 1
        EmployeeAccountLink.where(id: link_a.id)
          .update_all(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
      end
      original.call(*args)
    end

    guarded.each do |route|
      unlock.call
      before = employee_write_snapshot(emp_a, link_a)
      expect do
        send_employee_request(route, path: route.last, headers: headers, body: payload_for(route))
      end.to change { locked_at_reload }.by(1)
      expect_empty_not_found("locked at reload #{route.join(' ')}")
      after = employee_write_snapshot(emp_a, link_a)
      expect(after.except(:link)).to eq(before.except(:link)), "#{route.join(' ')} changed state after the reload saw a lock"
      expect(after[:link].except(*lock_columns)).to eq(before[:link].except(*lock_columns))
    end
    expect(consent.reload.withdrawn_at).to be_nil
  end

  # 8. Feature off (404) across EVERY employee endpoint.
  it "returns 404 when the portal or individual feature switch is off across every employee endpoint" do
    require_all_non_link_routes_exercised!(:feature_off) do
    resources_a = seed_employee_resources(emp_a, link_a)
    headers = link_headers(link_a, azp: alpha_origin)
    contractor_headers = link_headers(contractor_link_a, azp: alpha_origin)
    clock_headers = clock_link_headers(clock_link_a)

    # First: portal on, individual sub-features and phone clock module switch off -> every gated endpoint returns 404.
    @alpha_profile.update!(options: {
      "subdomain_enabled" => true,
      "employee_portal" => {
        "features" => { "stubs" => false, "tax_forms" => false, "profile_requests" => false, "delivery_consent" => false }
      }
    })
    TenantScope.with_company(clock_demo_alpha.id) do
      latest = CompanyModuleSwitch.open.find_by!(company: clock_demo_alpha, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(clock_demo_alpha, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff, expected_id: latest.id, reason: "Feature off matrix check")
    end
    TenantSubdomainRegistry.invalidate!

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      next if meta[:feature] == :portal

      path = resolve_path(route, resources_a)
      active_headers = if meta[:demo_only]
        clock_headers
      elsif meta[:contractor_only]
        contractor_headers
      else
        headers
      end
      send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
      if meta[:feature] == :phone_clock
        expect(response).to have_http_status(:not_found), "phone_clock switch off #{route.join(' ')} returned #{response.status}"
        expect(response.parsed_body).to eq("code" => "module_switched_off")
        expect(response.headers["Cache-Control"]).to eq(expected_cache_control(route.join(" ")))
      else
        expect_empty_not_found("sub-feature off #{route.join(' ')}")
      end
    end
    expect_time_only_grant_refused!(:feature_off_switch, time_only_grant_headers(clock_time_only_grant))
    # Back on, so the employee app switch below is what refuses the grant.
    TenantScope.with_company(clock_demo_alpha.id) do
      latest_id = CompanyModuleSwitch.where(company: clock_demo_alpha, key: Timekeeping::PhoneClock::SWITCH_KEY).maximum(:id)
      ModuleSwitch.turn_on_for_demo!(clock_demo_alpha, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff, expected_id: latest_id)
    end

    # Second: master employee_portal_enabled off -> EVERY link-scoped endpoint returns 404,
    # GET /links hides it, claim/reactivate return 404, activation returns generic 422.
    inv = invite!(create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30)),
      actor: staff, delivery: "code")
    @alpha_profile.update!(employee_portal_enabled: false)
    @clock_alpha_profile.update!(employee_portal_enabled: false)
    TenantSubdomainRegistry.invalidate!

    link_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      path = resolve_path(route, resources_a)
      active_headers = if meta[:demo_only]
        clock_headers
      elsif meta[:contractor_only]
        contractor_headers
      else
        headers
      end
      send_employee_request(route, path: path, headers: active_headers, body: payload_for(route))
      expect_empty_not_found("portal off #{route.join(' ')}")
    end

    exercise_time_only_destinations!(:feature_off, bearer("user_iso_a"))
    expect_time_only_grant_refused!(:feature_off_portal, time_only_grant_headers(clock_time_only_grant))
    get "/api/v1/employee/links", headers: bearer("user_iso_a")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links")).to be_empty

    post "/api/v1/employee/links/claim",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a").merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)

    post "/api/v1/employee/links/reactivate",
      params: activation_params(inv.link.employee, code: inv.code).except(:email).to_json,
      headers: bearer("user_iso_a").merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)

    post_activation(activation_params(inv.link.employee, code: inv.code))
    expect(response).to have_http_status(:unprocessable_content)
    end
  end

  # 9. Demo versus live identity boundary across EVERY employee endpoint.
  it "enforces the demo versus live identity boundary across every employee endpoint" do
    require_all_non_link_routes_exercised!(:demo_boundary) do
    demo = create_demo_company(organization: organization, name: "Demo Diner", subdomain_slug: "demo-iso")
    demo_user = create(:user, company: demo, organization: organization, role: :client,
      email: "demo.worker@demo-iso.example", name: "Jordan Reyes", clerk_id: "user_iso_demo")
    CompanyAssignment.create!(user: demo_user, company: demo)

    # Even if a row linking a demo identity to a live company exists, every link-scoped endpoint refuses it.
    crossing_emp = create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30))
    crossing_link = EmployeeAccountLink.create!(user: demo_user, company: alpha, employee: crossing_emp, status: "active", activated_at: 1.day.ago)
    resources_cross = seed_employee_resources(crossing_emp, crossing_link)
    demo_headers = link_headers(crossing_link, subject: demo_user.clerk_id, azp: alpha_origin, fva: [ 0, 0 ], two_factor_enabled: true)

    link_routes.each do |route|
      path = resolve_path(route, resources_cross)
      send_employee_request(route, path: path, headers: demo_headers, body: payload_for(route))
      expect_empty_not_found("demo-to-live #{route.join(' ')}")
    end

    exercise_time_only_destinations!(:demo_boundary, bearer(demo_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true))
    # A live login holding a demo company's grant (grant! refuses to make
    # one), even from the demo's own subdomain.
    live_contributor = create(:user, company: alpha, organization: organization, role: :portal_employee,
      clerk_id: "user_iso_live_time_only", name: "Robin Live", email: "robin.live@example.net")
    crossing_grant = TenantScope.with_company(clock_demo_alpha.id) do
      TimekeepingTimeOnlyGrant.create!(company: clock_demo_alpha, user: live_contributor, status: "active",
        grant_reason: "Crossing fixture", granted_by_user: staff, granted_at: Time.current)
    end
    expect_time_only_grant_refused!(:demo_boundary, time_only_grant_headers(crossing_grant))
    get "/api/v1/employee/links", headers: bearer(demo_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("links")).to be_empty

    # Demo user cannot claim or reactivate a live invite.
    live_emp = create(:employee, company: alpha, first_name: "Jordan", last_name: "Reyes", date_of_birth: Date.new(1992, 6, 30))
    live_invite = invite!(live_emp, actor: staff, delivery: "code")
    post "/api/v1/employee/links/claim",
      params: activation_params(live_emp, code: live_invite.code).except(:email).to_json,
      headers: bearer(demo_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)
    expect(live_invite.link.reload).to have_attributes(status: "invited", failed_activation_attempts: 0)

    post "/api/v1/employee/links/reactivate",
      params: activation_params(live_emp, code: live_invite.code).except(:email).to_json,
      headers: bearer(demo_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("CONTENT_TYPE" => "application/json")
    expect(response).to have_http_status(:not_found)

    # Activation with the existing demo user's email never creates or attaches a new live login.
    post_activation(activation_params(live_emp, code: live_invite.code, email: demo_user.email))
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["next"]).to eq("sign_in")
    expect(live_invite.link.reload.user_id).to be_nil

    # Since #585 a demo company holds employee links like a live client, for
    # demo logins only. The boundary is the login's home company, checked on
    # every use (EmployeeLinks.demo_boundary_allows? via openable?, Bind,
    # claim), not on the stored row, so a live login's link into a demo
    # company is refused by every endpoint, the same as the reverse above.
    # M4-9d: a demo link opens only behind the demo gate (database RLS
    # enforced, stubbed here) and only from the demo's own subdomain (session
    # and browser Origin), so these requests come from there.
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    demo_origin = "https://demo-iso.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}"
    enable_all_employee_features!(demo)
    demo_worker = create(:user, company: demo, organization: organization, role: :portal_employee,
      email: "demo.employee@demo-iso.example", name: "Kit Wren", clerk_id: "user_iso_demo_employee")
    own_demo_link = EmployeeAccountLink.create!(user: demo_worker, company: demo, employee: create(:employee, company: demo),
      status: "active", activated_at: 1.day.ago)
    get "/api/v1/employee/context",
      headers: link_headers(own_demo_link, azp: demo_origin).merge("Origin" => demo_origin)
    expect(response).to have_http_status(:ok), "demo login's own demo link: #{response.status} #{response.body}"

    demo_emp = create(:employee, company: demo)
    live_into_demo = EmployeeAccountLink.create!(user: worker_a, company: demo, employee: demo_emp, status: "active", activated_at: 1.day.ago)
    resources_live_into_demo = seed_employee_resources(demo_emp, live_into_demo)
    live_into_demo_headers = link_headers(live_into_demo, azp: demo_origin).merge("Origin" => demo_origin)
    link_routes.each do |route|
      path = resolve_path(route, resources_live_into_demo)
      send_employee_request(route, path: path, headers: live_into_demo_headers, body: payload_for(route))
      expect_empty_not_found("live-to-demo #{route.join(' ')}")
    end
    [ bearer(worker_a.clerk_id), bearer(worker_a.clerk_id, azp: demo_origin).merge("Origin" => demo_origin) ].each do |headers|
      get "/api/v1/employee/links", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links").pluck("id")).not_to include(live_into_demo.id)
    end

    expect(EmployeeLinks.demo_boundary_allows?(worker_a, demo)).to be(false)
    expect(EmployeeLinks.demo_boundary_allows?(demo_user, alpha)).to be(false)
    expect(EmployeeLinks.demo_boundary_allows?(demo_worker, demo)).to be(true)

    # A practice copy (non-demo test workspace) still can't hold a link at all.
    practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: alpha, migration_rehearsal_status: "ready")
    expect(EmployeeAccountLink.new(company: practice, employee: create(:employee, company: practice))).not_to be_valid
    end
  end

  # 10. View-only support grant across EVERY employee endpoint (no writes, scoped reads).
  it "enforces view-only support grants across every employee endpoint with zero writes" do
    require_all_non_link_routes_exercised!(:view_only) do
    resources_a = seed_employee_resources(emp_a, link_a)
    resources_b = seed_employee_resources(emp_b, link_b)
    # Seed an active consent so a regression that withdraws before returning 403 is caught.
    active_consent = seed_active_consent!(emp_a, link_a)

    post "/api/v1/auth/view_as",
      params: { target_type: "employee", target_id: emp_a.id, reason: "Verify isolation matrix" }, as: :json,
      headers: bearer(staff.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => alpha.id.to_s)
    expect(response).to have_http_status(:created)
    grant_token = response.parsed_body.fetch("token")
    grant = ViewAsGrant.last

    post "/api/v1/auth/view_as",
      params: { target_type: "employee", target_id: contractor_a.id, reason: "Verify contractor W-9 isolation matrix" }, as: :json,
      headers: bearer(staff.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => alpha.id.to_s)
    expect(response).to have_http_status(:created)
    contractor_grant_token = response.parsed_body.fetch("token")
    contractor_grant = ViewAsGrant.last

    post "/api/v1/auth/view_as",
      params: { target_type: "employee", target_id: clock_emp_a.id, reason: "Verify worker-only phone clock isolation matrix" }, as: :json,
      headers: bearer(staff.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => clock_demo_alpha.id.to_s)
    expect(response).to have_http_status(:created)
    clock_grant_token = response.parsed_body.fetch("token")
    clock_grant = ViewAsGrant.last

    view_headers = bearer(staff.clerk_id, azp: alpha_origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge(ViewAsGrant::HEADER => grant_token)
    contractor_view_headers = bearer(staff.clerk_id, azp: alpha_origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge(ViewAsGrant::HEADER => contractor_grant_token)
    clock_view_headers = bearer(staff.clerk_id, azp: clock_demo_alpha_origin, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge(ViewAsGrant::HEADER => clock_grant_token)
    a_before = employee_write_snapshot(emp_a, link_a)
    b_before = employee_write_snapshot(emp_b, link_b)
    clock_a_before = employee_write_snapshot(clock_emp_a, clock_link_a)

    # Even on an enabled demo company, View As context omits phone_clock while keeping existing support reads working.
    get "/api/v1/employee/context", headers: clock_view_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("features")).not_to have_key("phone_clock")

    self.class.mounted_employee_routes.each do |route|
      meta = ENDPOINT_MANIFEST.fetch(route)
      path = resolve_path(route, resources_a)
      active_view_headers = if meta[:demo_only]
        clock_view_headers
      elsif meta[:contractor_only]
        contractor_view_headers
      else
        view_headers
      end

      if meta[:access] == :write
        expect do
          send_employee_request(route, path: path, headers: active_view_headers, body: payload_for(route))
        end.not_to have_enqueued_job
        expect(response).to have_http_status(:forbidden),
          "view-only write #{route.join(' ')} returned #{response.status}: #{response.body}"
        # A rejected write must not have changed anything before answering 403.
        expect(employee_write_snapshot(emp_a, link_a)).to eq(a_before), "view-only write #{route.join(' ')} changed Employee A"
        expect(employee_write_snapshot(emp_b, link_b)).to eq(b_before), "view-only write #{route.join(' ')} changed Employee B"
        expect(employee_write_snapshot(clock_emp_a, clock_link_a)).to eq(clock_a_before), "view-only write #{route.join(' ')} changed Clock Employee A"
      elsif meta[:kind] == :account || meta[:view_as_denied]
        # GET /api/v1/employee/links and worker-only routes are not part of an employee support view surface.
        send_employee_request(route, path: path, headers: active_view_headers)
        expect(response).to have_http_status(:not_found),
          "view-only denied route #{route.join(' ')} returned #{response.status}"
      else
        # Read endpoint allowed for target employee, and cannot read another employee's resource.
        spoofed_other_link = meta[:contractor_only] ? contractor_link_b : link_b
        send_employee_request(route, path: path, headers: active_view_headers.merge("X-Employee-Link-Id" => spoofed_other_link.id.to_s))
        expect(response).to have_http_status(:ok),
          "view-only read #{route.join(' ')} returned #{response.status}: #{response.body}"
        expect(response.body).not_to include("Casey", "casey.emp@example.net", "200 Oak Ave")
        if route.last == "/api/v1/employee/statements"
          expect(response.parsed_body.fetch("statements").pluck("id")).not_to include(resources_b[:statement].id.to_s)
        elsif route.last == "/api/v1/employee/tax_forms"
          expect(response.parsed_body.fetch("tax_forms").pluck("id")).not_to include(resources_b[:tax_form].id.to_s)
        elsif route.last == "/api/v1/employee/w4"
          expect(response.parsed_body).to include("can_sign" => false, "has_draft" => false)
          expect(response.parsed_body.fetch("signatures").pluck("id")).to eq([ resources_a[:w4_signature].id.to_s ])
        end

        if meta[:resource]
          b_path = resolve_path(route, resources_b)
          send_employee_request(route, path: b_path, headers: active_view_headers)
          expect(response).to have_http_status(:not_found),
            "view-only cross-employee #{route.join(' ')} returned #{response.status}"
        end
      end
    end

    # The workspace list and time entry are no support view surface: refused
    # before the support view replaces the signed-in login.
    [ view_headers, clock_view_headers ].each do |headers|
      [ "/api/v1/employee/workspaces", "/api/v1/employee/time_only", *TIME_ONLY_SUMMARY_PATHS ].each do |path|
        get path, headers: headers.merge("X-Time-Only-Grant-Id" => clock_time_only_grant.id.to_s)
        expect(response).to have_http_status(:not_found), "view-only #{path} returned #{response.status}"
        expect(response.parsed_body).to eq("error" => "This support view is unavailable or has ended.", "code" => "view_as_unavailable")
      end
    end

    expect(DeliveryConsent.count).to eq(1)
    expect(active_consent.reload.withdrawn_at).to be_nil
    expect(PortalNotificationEvent.count).to eq(0)
    expect(AuditLog.where(user_id: worker_a.id)).to be_empty
    expect(AuditLog.where(user_id: clock_worker_a.id)).to be_empty
    expect(AuditLog.where(view_as_grant_id: [ grant.id, contractor_grant.id, clock_grant.id ]).distinct.pluck(:user_id, :real_user_id)).to eq([ [ staff.id, staff.id ] ])
    end
  end

  # docs/TIMEKEEPING_PHONE_CLOCK_GA.md: a real company's clock is its own workers' only,
  # and one real company going live never opens another's.
  describe "a real company that has gone live on Phone clock" do
    let(:go_live_claims) { { "sub" => staff.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

    def go_live!(company)
      TenantScope.with_company(company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: staff, note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: staff, confirmed_at: Time.current,
          notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
        )
        ModuleSwitch.turn_on!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: staff, expected_id: nil,
          checks: ModuleSwitch::CHECKS.fetch(Timekeeping::PhoneClock::SWITCH_KEY).transform_values { "Verified fixture" },
          session_claims: go_live_claims)
      end
    end

    it "serves a worker only their own clock and leaves the other real company's clock dark" do
      [ link_a, link_b, link_bravo ].each(&:reload)
      go_live!(alpha)

      get "/api/v1/employee/clock", headers: link_headers(link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("status" => "clocked_out", "can_clock" => true)

      post "/api/v1/employee/clock/in", params: { action_key: "iso-live-a-in" }.to_json,
        headers: link_headers(link_a).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")

      # A coworker's clock is their own: it neither shows nor accepts worker A's shift.
      get "/api/v1/employee/clock", headers: link_headers(link_b)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("status" => "clocked_out")
      # Compare ids in the parsed payload: the raw body always holds a date like "2026-12-15", which an id can collide with.
      expect(response.parsed_body["active_shift"]).to be_nil
      expect(response.parsed_body.fetch("recent_shifts").pluck("id").map(&:to_s)).not_to include(shift_id.to_s)
      post "/api/v1/employee/clock/out", params: { action_key: "iso-live-b-out", shift_id: shift_id }.to_json,
        headers: link_headers(link_b).merge("CONTENT_TYPE" => "application/json")
      expect(response.status).to be >= 400
      expect(TimekeepingShift.find(shift_id).status).to eq("working")

      # Another login's link id never works with worker A's token.
      get "/api/v1/employee/clock", headers: link_headers(link_b, subject: worker_a.clerk_id)
      expect(response).not_to have_http_status(:ok)

      # The same worker's link at the other real company stays off.
      get "/api/v1/employee/clock", headers: link_headers(link_bravo, azp: bravo_origin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(CompanyModuleSwitch.where(company_id: bravo.id, key: Timekeeping::PhoneClock::SWITCH_KEY)).to be_empty
      expect(TimekeepingShift.where(company_id: bravo.id)).to be_empty
    end

    it "keeps the Phase 3 surfaces off for a live company with only Phone clock on (Cornerstone Tax's shape)" do
      go_live!(alpha)
      expect(Timekeeping::Cutoff.enabled?(alpha)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(alpha)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(alpha)).to be(false)
      expect(WorkerStatements.available?(alpha)).to be(false)

      get "/api/v1/employee/clock/cutoff_notice", headers: link_headers(link_a)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/leave_requests", headers: link_headers(link_a)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      post "/api/v1/employee/leave_requests", params: { leave_type: "vacation", start_date: (PayrollBusinessClock.today + 3).iso8601 }.to_json,
        headers: link_headers(link_a).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(TimekeepingLeaveRequest.where(company_id: alpha.id)).to be_empty
    end

    it "opens leave requests for a live company once cutoff controls are on, and never for another live company" do
      go_live!(alpha)
      TenantScope.with_company(alpha.id) do
        ModuleSwitch.turn_on!(alpha, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: staff, expected_id: nil)
      end
      expect(Timekeeping::LeaveRequests.available?(alpha)).to be(true)
      # Notices follow the time cutoff mode, not this switch.
      expect(Timekeeping::Cutoff.enabled?(alpha)).to be(false)
      set_time_cutoff_mode!(alpha, "remind")
      expect(Timekeeping::Cutoff.enabled?(alpha)).to be(true)

      get "/api/v1/employee/leave_requests", headers: link_headers(link_a)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/employee/leave_requests", params: { leave_type: "vacation", start_date: (PayrollBusinessClock.today + 3).iso8601 }.to_json,
        headers: link_headers(link_a).merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:created), response.body
      expect(TimekeepingLeaveRequest.where(company_id: alpha.id, employee_id: link_a.employee_id).count).to eq(1)
      get "/api/v1/employee/clock/cutoff_notice", headers: link_headers(link_a)
      expect(response).not_to have_http_status(:not_found)

      # The other live company stays dark, phone clock and all.
      get "/api/v1/employee/leave_requests", headers: link_headers(link_bravo, azp: bravo_origin)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("code" => "module_switched_off")
      expect(TimekeepingLeaveRequest.where(company_id: bravo.id)).to be_empty
    end
  end
end
