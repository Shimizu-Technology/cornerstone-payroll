# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Clerk MFA route coverage" do
  it "requires the shared before-action on each application route that uses Clerk", :aggregate_failures do
    non_clerk_controllers = %w[
      rails/health
      health/dependencies
      api/v1/public/tenant_branding
      api/v1/public/tax_portal_branding
      api/v1/public/employee_terms
      api/v1/public/w9_invites
      api/v1/public/w4_invites
      api/v1/public/website_forms
      api/v1/public/tax_intake
      api/v1/public/legacy_tax_redirects
      api/v1/assisted_w4/sessions
      api/v1/employee_portal/activations
      api/v1/employee_portal/phone_sign_ins
      api/v1/kiosk/kiosks
      api/v1/kiosk/cutoff_notices
      api/v1/public/statement_links
      api/v1/finance/access
      api/v1/integrations/aire/events
      api/v1/integrations/aire/cutoff_changes
      api/v1/integrations/aire/worker_statements
      api/v1/integrations/email_events
      api/v1/internal/tax_staff_access
    ]
    # api/v1/public/website_forms takes anonymous visitor posts from a published
    # Website; it resolves the site from the Origin and writes INSERT-only.
    # api/v1/employee_portal/phone_sign_ins runs before any session: it checks a
    # password and answers a ticket, and Clerk still asks for the text code.
    # The shared tablet kiosk authenticates with its own paired-device token
    # and short worker session (PIN), never a Clerk user, so it has no MFA hook.
    # api/v1/internal/tax_staff_access authenticates via X-Shared-Secret and
    # enforces MfaPolicy.verified_second_factor? directly in TaxStaffAccess::Verifier.
    # api/v1/public/tax_intake is anonymous Public Personal Tax Intake (#987): it
    # inherits ActionController::API with no Clerk user, resolves the tenant from
    # the site Origin, and accepts uploads only with its submission-bound token.
    # Its staff review queue (api/v1/tax_practice/intake_submissions) is Clerk + MFA.
    # api/v1/public/legacy_tax_redirects (p4.06) is the anonymous legacy Tax URL
    # redirector: ActionController::API with no Clerk user, it reads only routing
    # fields and redirects to fixed paths on the staff app or the firm's portal.
    # api/v1/public/w4_invites is the login-free emailed W-4 link, like the W-9
    # link: ActionController::API with no Clerk user; the emailed token, then a
    # 6-digit code sent to the email on file, stand in for the sign-in.
    clerk_routes = []

    Rails.application.routes.routes.each do |route|
      controller_path = route.defaults[:controller]
      path = route.path.spec.to_s
      # Rails mounts framework storage and mail routes with their own authentication.
      next if controller_path&.match?(%r{\A(?:active_storage|action_mailbox|rails/conductor)/})
      next if path == "/cable" # Ticket redemption is exercised in the ActionCable connection specs.

      controller = "#{controller_path.camelize}Controller".constantize
      if non_clerk_controllers.include?(controller_path) && !(controller < MfaEnforceable)
        expect(controller < ClerkAuthenticatable).to be_falsey, "#{path} now uses Clerk"
        next
      end

      clerk_routes << path
      label = "#{route.verb} #{path} (#{controller_path}##{route.defaults[:action]})"
      errors = mfa_coverage_errors(controller)
      expect(errors).to be_empty, "#{label}: #{errors.join(', ')}"
    end

    expect(clerk_routes).to include(
      "/api/v1/auth/me(.:format)", "/api/v1/companies(.:format)", "/api/v1/cable_ticket(.:format)",
      "/api/v1/employee/context(.:format)", "/api/v1/employee/links", "/api/v1/employee/links/claim",
      "/api/v1/employee/links/reactivate", "/api/v1/employee/help", "/api/v1/employee/statements",
      "/api/v1/employee/statements/:id", "/api/v1/employee/statements/:id/pdf",
      "/api/v1/employee/tax_forms", "/api/v1/employee/tax_forms/:id", "/api/v1/employee/tax_forms/:id/pdf",
      "/api/v1/tax_portal/context", "/api/v1/tax_portal/invitations/redeem", "/api/v1/tax_portal/returns",
      "/api/v1/tax_portal/returns/:id", "/api/v1/tax_portal/returns/:return_id/documents",
      "/api/v1/tax_portal/returns/:return_id/documents/:id/download", "/api/v1/tax_portal/preferences",
      "/api/v1/tax_portal/consents", "/api/v1/tax_portal/consents/:id", "/api/v1/tax_portal/consents/:id/download",
      "/api/v1/tax_portal/consents/:id/sign", "/api/v1/tax_portal/consents/:id/revoke",
      "/api/v1/tax_portal/account_links", "/api/v1/tax_portal/account_links/:id/revoke",
      "/api/v1/tax_practice/clients/:client_id/portal_access",
      "/api/v1/tax_practice/clients/:client_id/portal_access/invitations",
      "/api/v1/tax_practice/clients/:client_id/portal_access/:id/revoke",
      "/api/v1/tax_practice/intake_submissions", "/api/v1/tax_practice/intake_submissions/:id/approve_new"
    )
    expect(clerk_routes).not_to include("/api/v1/public/tax_intake/submissions")
  end

  it "never lets Tax Practice or Website admin disable Clerk authentication" do
    expect(Api::V1::TaxPractice::BaseController.new.send(:auth_disabled?)).to be(false)
    expect(Api::V1::Admin::Website::BaseController.new.send(:auth_disabled?)).to be(false)
  end

  [
    [ "a conditional Clerk authentication skip", :authenticate_user!, -> { skip_before_action :authenticate_user!, only: :show } ],
    [ "a conditional employee authentication skip", :authenticate_employee_user!, -> { skip_before_action :authenticate_employee_user!, except: :show } ],
    [ "a conditional MFA skip", :enforce_mfa!, -> { skip_before_action :enforce_mfa!, only: :show } ],
    [ "a conditional MFA callback", :enforce_mfa!, -> { before_action :enforce_mfa!, if: :show } ],
    [ "an MFA enforcement override", :enforce_mfa!, -> { define_method(:enforce_mfa!) { nil } } ],
    [ "an MFA response override", :render_mfa_required, -> { define_method(:render_mfa_required) { nil } } ],
    [ "an authentication bypass override", :auth_disabled?, -> { define_method(:auth_disabled?) { true } } ]
  ].each do |scenario, method, change|
    it "detects #{scenario}" do
      base = method == :authenticate_employee_user! ? Api::V1::EmployeePortal::BaseController : ApplicationController
      controller = Class.new(base)
      controller.class_exec(&change)

      expect(mfa_coverage_errors(controller)).to include(a_string_including(method.to_s))
    end
  end

  def mfa_coverage_errors(controller)
    employee_portal = controller <= Api::V1::EmployeePortal::BaseController
    # Tax Client Portal (#983) uses its own independent Clerk verifier and
    # mandatory MfaEnforceable callback with no auth_disabled? bypass.
    tax_portal = controller <= Api::V1::TaxPortal::BaseController
    # Tax Practice (#970) and Website Admin (#986) never run ApplicationController's
    # Payroll context, so each base owns the shared Clerk callbacks and has no auth bypass.
    tax_practice = controller <= Api::V1::TaxPractice::BaseController
    website_admin = controller <= Api::V1::Admin::Website::BaseController
    base = if employee_portal then Api::V1::EmployeePortal::BaseController
    elsif tax_portal then Api::V1::TaxPortal::BaseController
    elsif tax_practice then Api::V1::TaxPractice::BaseController
    elsif website_admin then Api::V1::Admin::Website::BaseController
    else ApplicationController
    end
    authentication = if employee_portal then :authenticate_employee_user!
    elsif tax_portal then :authenticate_portal_user!
    else :authenticate_user!
    end
    methods = [ authentication, :enforce_mfa! ]
    filters = controller._process_action_callbacks.select { |callback| callback.kind == :before }
    base_filters = base._process_action_callbacks.select { |callback| callback.kind == :before }
    errors = methods.filter_map do |method|
      actual = filters.find { |callback| callback.filter == method }
      expected = base_filters.find { |callback| callback.filter == method }
      # Rails clones a callback when a subclass conditionally skips it. The
      # sole permitted condition is the existing development Clerk bypass.
      allowed_unless = (employee_portal || tax_portal) ? [] : [ :auth_disabled? ]
      unless actual && actual.equal?(expected) &&
          actual.instance_variable_get(:@if).empty? && actual.instance_variable_get(:@unless) == allowed_unless
        "#{method} must use the shared callback without additional conditions"
      end
    end

    unless filters.select { |callback| methods.include?(callback.filter) }.map(&:filter) == methods
      errors << "#{authentication} must run before enforce_mfa!"
    end

    owners = {
      authentication => (employee_portal || tax_portal) ? base : ClerkAuthenticatable,
      enforce_mfa!: MfaEnforceable,
      render_mfa_required: controller <= Api::V1::AuthController ? Api::V1::AuthController : MfaEnforceable
    }
    unless employee_portal || tax_portal
      owners[:auth_disabled?] = if tax_practice
        Api::V1::TaxPractice::BaseController
      elsif website_admin
        Api::V1::Admin::Website::BaseController
      else
        ApplicationController
      end
    end
    owners.each do |method, owner|
      errors << "#{method} must be owned by #{owner}" unless controller.instance_method(method).owner == owner
    end
    errors
  end
end
