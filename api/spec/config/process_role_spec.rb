# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

RSpec.describe "APP_PROCESS_ROLE" do
  def boot_role(role, forbidden_path)
    code = <<~RUBY_CODE
      session = ActionDispatch::Integration::Session.new(Rails.application)
      queries = []
      capture = ->(*args) { queries << args.last[:name] }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { session.get("/up") }
      puts JSON.generate(
        up: session.response.status,
        up_queries: queries,
        forbidden: session.get(#{forbidden_path.inspect}),
        cable_mount_path: Rails.application.config.action_cable.mount_path,
        paths: Rails.application.routes.routes.map { |route| route.path.spec.to_s }
      )
    RUBY_CODE
    output, error, status = Open3.capture3(
      { "APP_PROCESS_ROLE" => role, "RAILS_ENV" => "test", "TEST_DATABASE_URL" => "postgres://127.0.0.1:1/no_db" },
      "bundle", "exec", "rails", "runner", code, chdir: File.expand_path("../..", __dir__)
    )
    expect(status.success?).to eq(true), error
    JSON.parse(output.lines.last, symbolize_names: true)
  end

  it "mounts only the employee surface and serves /up without SQL" do
    result = boot_role("employee_web", "/api/v1/admin/companies")
    expect(result).to include(up: 200, up_queries: [], forbidden: 404)
    expect(result[:cable_mount_path]).to be_nil
    expect(result[:paths]).to all(match(%r{\A(?:(?:/up|/health/dependencies)\(|/api/v1/(?:employee/|kiosk/|auth/|public/employee_terms(?:/:kind/:version_number)?\z|public/statement_links/(?:lookup|download)\z|public/tenant_branding(?:\z|/(?:logo|icons)/|/manifest(?:\z|/))))}))
    expect(result[:paths]).to include("/api/v1/employee/context(.:format)", "/api/v1/public/employee_terms", "/api/v1/public/employee_terms/:kind/:version_number",
      "/api/v1/public/statement_links/lookup", "/api/v1/public/statement_links/download", "/api/v1/public/tenant_branding",
      "/api/v1/public/tenant_branding/logo/:slug/:file", "/api/v1/public/tenant_branding/icons/:slug/:file",
      "/api/v1/public/tenant_branding/manifest", "/api/v1/public/tenant_branding/manifest/:file", "/health/dependencies(.:format)")
    expect(result[:paths]).to all(match(ProcessRole::EMPLOYEE_WEB_ROUTE_PATTERN))
  end

  it "keeps the employee route allowlist closed to payroll paths" do
    %w[/cable /api/v1/admin/companies(.:format) /api/v1/client/employees(.:format) /api/v1/finance/overview(.:format)
       /api/v1/integrations/aire/x /api/v1/internal/tax_staff_access/verify /rails/active_storage/blobs /api/v1/employee /api/v1/employeex/y
       /api/v1/public/tenant_branding/logo /api/v1/public/tenant_branding/other /api/v1/public/website_forms /api/v1/tax_practice/context
       /api/v1/tax_portal/context /api/v1/public/tax_portal_branding /api/v1/public/legacy_tax_redirect /api/v1/supervisor/context /api/v1/public/tax_intake/submissions
       /api/v1/public/tax_intake/submissions/:submission_id/documents].each do |path|
      expect(ProcessRole::EMPLOYEE_WEB_ROUTE_PATTERN).not_to match(path)
    end
  end

  it "mounts only the payroll surface and excludes employee requests" do
    result = boot_role("payroll_web", "/api/v1/employee/context")
    expect(result).to include(up: 200, up_queries: [], forbidden: 404)
    expect(result[:cable_mount_path]).to eq("/cable")
    expect(result[:paths]).to all(match(%r{\A(?:/cable\z|(?:/up|/health/dependencies)\(|/api/v1/(?:(?:admin|client|supervisor|auth|form_500s|finance|integrations|internal|tax_practice|tax_portal)/|(?:companies|cable_ticket|notification_settings|activity/heartbeat)\(|release_notes(?:\z|/(?:unread_count|mark_read|:id/screenshots/:screenshot_id)\z)|assisted_w4/sessions/(?:redeem|ack|abort|step|sign|cancel)\z|public/(?:w9_invites/(?:exchange|send_otp|verify_otp|not_meant_for_me|step|preview|sign)\z|w4_invites/(?:exchange|send_otp|verify_otp|not_meant_for_me|draft|save_step|confirm|sign)\z|website_forms\z|tax_portal_branding\z|legacy_tax_redirect\z|tenant_branding(?:\z|/(?:logo|icons)/|/manifest(?:\z|/))|tax_intake/submissions(?:/:submission_id/documents)?\z)))}))
    expect(result[:paths]).to include(*ProcessRole::PUBLIC_W9_ROUTES)
    expect(result[:paths]).to include(*ProcessRole::PUBLIC_W4_ROUTES)
    expect(result[:paths]).to include(*ProcessRole::ASSISTED_W4_ROUTES)
    expect(result[:paths]).to include("/cable", "/health/dependencies(.:format)", "/api/v1/public/tenant_branding", "/api/v1/public/website_forms",
      "/api/v1/public/tax_portal_branding", "/api/v1/public/legacy_tax_redirect",
      "/api/v1/admin/companies(.:format)", "/api/v1/auth/me(.:format)", "/api/v1/activity/heartbeat(.:format)",
      "/api/v1/internal/tax_staff_access/verify", "/api/v1/tax_practice/context", "/api/v1/tax_practice/admin_context",
      "/api/v1/tax_portal/context", "/api/v1/tax_portal/profiles", "/api/v1/tax_portal/invitations/redeem",
      "/api/v1/release_notes", "/api/v1/release_notes/unread_count", "/api/v1/release_notes/mark_read",
      "/api/v1/release_notes/:id/screenshots/:screenshot_id", "/api/v1/admin/release_notes",
      "/api/v1/public/tax_intake/submissions", "/api/v1/public/tax_intake/submissions/:submission_id/documents")
  end

  it "passes the employee_web readiness checks with their real probes in a booted employee process" do
    code = <<~RUBY_CODE
      env = { "APP_PROCESS_ROLE" => "employee_web", "DB_POOL_MAX" => "3",
              "RACK_ATTACK_REDIS_URL" => "redis://127.0.0.1:6399", "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.com" }
      readiness = ProductionReadiness.new(env: env, time_sources: -> { [] }, tax_year_readiness: -> { { warnings: [] } })
      puts JSON.generate(readiness.run(live: false).checks.select { |check| check.name.start_with?("employee_web:") }.to_h { |check| [ check.name, check.passed ] })
    RUBY_CODE
    output, error, status = Open3.capture3(
      { "APP_PROCESS_ROLE" => "employee_web", "DB_POOL_MAX" => "3", "RACK_ATTACK_REDIS_URL" => "redis://127.0.0.1:6399",
        "RAILS_ENV" => "test" },
      "bundle", "exec", "rails", "runner", code, chdir: File.expand_path("../..", __dir__)
    )
    expect(status.success?).to eq(true), error
    results = JSON.parse(output.lines.last)
    expect(results.length).to eq(4)
    expect(results).to all(satisfy { |_name, passed| passed })
  end
end
