# frozen_string_literal: true

# Where one Payroll login may go (p2.01): its own employee app, the Payroll
# staff console and time entry for costing. Each URL is only a menu entry;
# every destination checks its own permission again on each request.
module WorkspaceDestinations
  TIME_ENTRY_PATH = "/time"
  STAFF_CONSOLE_PATH = "/app"

  module_function

  def staff_console_url(user)
    return unless user.is_a?(User) && StaffRolePolicy.allowed?(user, :staff_workspace) &&
      user.payroll_access_allowed?(deactivate_closed_practice: false)

    origin = staff_origin
    "#{origin}#{STAFF_CONSOLE_PATH}" if origin
  end

  # The destination may be the only origin where the link opens (for a demo),
  # so this looks past the current request's origin.
  def employee_app_url(user)
    companies = user.employee_account_links.portal_eligible.active.includes(company: :organization).filter_map do |link|
      link.company if link.portal_enabled? && EmployeeLinks.demo_boundary_allows?(user, link.company)
    end.uniq
    EmployeeLinks::AppUrl.origin_for(companies.first) if companies.one?
  end

  # Time entry lives in the employee app of the granting company. Like the
  # employee app link, this looks past the current request's origin.
  def time_entry_url(user)
    grants = Timekeeping::TimeOnly.destination_grants(user)
    origins = grants.filter_map { |grant| EmployeeLinks::AppUrl.origin_for(grant.company) }.uniq
    "#{origins.first}#{TIME_ENTRY_PATH}" if origins.one?
  end

  # Scheme, host and port only: ViewAsGrantsController compares it with a
  # request's origin.
  def staff_origin
    uri = URI.parse(ENV["FRONTEND_URL"].to_s.strip)
    "#{uri.scheme}://#{uri.authority}" if uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?
  rescue URI::InvalidURIError
    nil
  end
end
