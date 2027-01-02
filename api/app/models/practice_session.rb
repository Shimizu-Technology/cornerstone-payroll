# frozen_string_literal: true

# "Practice as" (docs/runbooks/PRACTICE_AS.md): a super admin works as one
# person at a practice (demo) company, without that person's sign-in.
#
# The practice tab holds only a practice pass: a random token whose digest is
# stored here. It is never the super admin's own sign-in, so nothing that
# doesn't know a pass can run as them; it just sees an invalid token. Where
# the staff API and the employee portal verify a bearer token
# (PracticePassSignIn), a pass signs the request in as the practice person,
# under that person's own roles and company rules.
#
# Every rule in #admit is read from the database again on every request.
class PracticeSession < ApplicationRecord
  # Something in the session tried to change a real sign-in.
  class SignInChangeRefused < StandardError
    def initialize(message = SIGN_IN_MESSAGE)
      super
    end
  end

  PASS_PREFIX = "practice_"
  PASS_PATTERN = /\Apractice_[A-Za-z0-9_-]{43}\z/
  LIFETIME = 8.hours
  STARTED_ACTION = "practice_session#started"
  ENDED_ACTION = "practice_session#ended"
  ENDED_MESSAGE = "This practice session has ended."
  SIGN_IN_MESSAGE = "You're practicing, so this person's sign-in, email and phone can't be changed here."

  # Who the requests run as. link is the person's employee app link, and nil
  # for someone who uses the client site.
  Target = Data.define(:user, :name, :link)
  Admission = Data.define(:session, :target, :claims)

  belongs_to :company
  belongs_to :staff_user, class_name: "User"
  belongs_to :target_user, class_name: "User", optional: true
  belongs_to :target_employee, class_name: "Employee", optional: true

  class << self
    def pass?(token)
      token.to_s.start_with?(PASS_PREFIX)
    end

    def generate_pass
      "#{PASS_PREFIX}#{SecureRandom.urlsafe_base64(32)}"
    end

    def digest(pass)
      Digest::SHA256.hexdigest(pass)
    end

    def ready?
      return true unless Rails.env.production?

      RlsContextGuard.mode == "raise" && ENV["CLERK_AUTHORIZED_PARTIES"].present?
    end

    def permitted_staff?(user)
      user.is_a?(User) && user.super_admin? && user.active? && user.payroll_access_allowed?
    end

    # The rule that keeps every real client out, never answered from a record
    # loaded earlier.
    def demo_company(id)
      company = Company.uncached { Company.demo.active.includes(:organization).find_by(id: id) }
      company if company&.demo? && !company.practice_copy? && company.organization&.active?
    end

    # The session a pass signs in to, who it runs as and the claims of their
    # sign-in; or nil. Call outside any tenant scope.
    def admit(pass, origin:)
      return unless ready? && PASS_PATTERN.match?(pass.to_s)

      session = TenantScope.as_system(reason: "Find the practice session a pass belongs to") do
        found = find_by(token_digest: digest(pass))
        found if found&.still_open?
      end
      return unless session&.origin_allowed?(origin)

      target = session.target
      Admission.new(session: session, target: target, claims: session.claims_for(target, origin)) if target
    end

    # { id, staff_user_id } of the session this request or job belongs to.
    def running
      session = Current.practice_session
      return { "id" => session.id, "staff_user_id" => session.staff_user_id } if session

      Current.audit_origin.to_h["practice_session"].presence
    end

    def refuse_sign_in_change!
      raise SignInChangeRefused if running
    end
  end

  # Not stopped, not run out, started by someone who may still do it, at a
  # company that is still a demo.
  def still_open?
    open = self.class.uncached { self.class.where(id: id, ended_at: nil).where("expires_at > clock_timestamp()").exists? }
    return false unless open && self.class.permitted_staff?(User.uncached { User.find_by(id: staff_user_id) })

    company = self.class.demo_company(company_id)
    association(:company).target = company if company
    company.present?
  end

  def employee_app?
    target_employee_id.present?
  end

  # The staff site for someone who uses the client site, and the company's own
  # address for the employee app.
  def origin_allowed?(origin)
    return false unless origin.is_a?(String) && origin.present?
    return TenantSubdomainRegistry.enabled_origin_company_id(origin) == company_id if employee_app?

    !TenantSubdomainRegistry.client_origin?(origin) && !TaxPortalOriginRegistry.portal_origin?(origin) &&
      ClerkTokenVerifier.new.authorized_party?(origin)
  end

  # The person, or nil when they can't be practiced as (any more): an active
  # login that reaches this company and nothing else. Call outside any tenant
  # scope, because it has to see what else the login reaches.
  def target
    found = TenantScope.as_system(reason: "Check who a practice session runs as") { payroll_target }
    return unless found

    found if LoginReach.tax_link_user_ids([ found.user ], Organization.order(:id).ids).empty?
  end

  # The person's login here, before the Tax portal check. Call in system scope.
  def payroll_target
    employee_app? ? employee_target : client_target
  end

  # Shaped like the person's own session, just verified, so every later check
  # (MfaPolicy, step-up, signatures, the session fence) reads it as usual. The
  # session reference is stored by digest with what they sign.
  def claims_for(target, origin)
    now = Time.current.to_i
    { "sub" => target.user.clerk_id, "sid" => session_ref, "azp" => origin, "iat" => now, "nbf" => now - MfaPolicy::MAX_CLOCK_SKEW_SECONDS,
      "exp" => expires_at.to_i, "fva" => [ 0, 0 ], MfaPolicy::ENROLLMENT_CLAIM => true }
  end

  # Clerk's own ids have no second underscore, so this never names a real one.
  def session_ref
    "sess_practice_#{id}"
  end

  def employee_origin
    TenantSubdomainRegistry.tenant_origin(company.subdomain_slug)
  end

  private

  def client_target
    user = User.find_by(id: target_user_id)
    return unless user&.client? && practice_login?(user) && user.can_access_company?(company_id)

    Target.new(user: user, name: user.name, link: nil)
  end

  def employee_target
    employee = Employee.find_by(id: target_employee_id, company_id: company_id)
    return unless employee

    link = EmployeeAccountLink.portal_eligible.active.where(company_id: company_id, employee_id: employee.id).order(id: :desc).first
    user = link&.user
    return unless user&.portal_employee? && practice_login?(user) && link.portal_enabled? &&
      EmployeeLinks.demo_boundary_allows?(user, company) && EmployeeLinks.demo_address_listed?(user, company)

    Target.new(user: user, name: employee.display_name, link: link)
  end

  def practice_login?(user)
    user.active? && user.payroll_access_allowed?(deactivate_closed_practice: false) && user.practice_company_id.nil? &&
      user.clerk_id.present? && !user.clerk_id.start_with?("pending_") &&
      user.company_id == company_id && user.organization_id == company.organization_id &&
      !TaxStaffAccessGrant.active_for_user?(user) && (LoginReach.company_ids(user) - [ company_id ]).empty?
  end
end
