# frozen_string_literal: true

# Who a super admin can practice as at one demo company, for the Practice as
# list. Each login passes the same rule a session is held to
# (PracticeSession#target), so nobody shown as ready is refused on click.
# Call outside any tenant scope.
class PracticePeople
  LIMIT = 50
  NO_LOGIN = "No login yet"
  REACHES_MORE = "This login isn't for practice only"
  SITE_NOT_READY = "The employee app isn't open at this company's web address yet."

  def initialize(company:, staff:, search: "")
    @company = company
    @staff = staff
    @pattern = "%#{ActiveRecord::Base.sanitize_sql_like(search.to_s.strip.first(100))}%"
  end

  def as_json(*)
    groups = TenantScope.as_system(reason: "List who a super admin can practice as at a demo company") do
      @site_ready = self.class.employee_site_ready?(@company)
      { managers: managers, employees: workers(contractor: false), contractors: workers(contractor: true) }
    end
    hold_back_tax_logins(groups)
    groups.transform_values { |people| people.map { |person| person.except(:login) } }
      .merge(employee_app_note: (SITE_NOT_READY unless @site_ready))
  end

  # The company's address is on and opens the employee app. Call in system scope.
  def self.employee_site_ready?(company)
    return false unless TenantSubdomainRegistry::SLUG_PATTERN.match?(company.subdomain_slug.to_s)

    features = CompanyFeatures.for(company)
    features.employee_portal_enabled? && features.subdomain_enabled? && EmployeeLinks::AppUrl.subdomain_ready?(company)
  end

  private

  def managers
    ids = CompanyAssignment.active_access.where(company_id: @company.id).select(:user_id)
    User.where(role: :client, active: true, id: ids).where("name ILIKE ?", @pattern).order(:name, :id).limit(LIMIT).map do |user|
      person(user.id, "client", user.name, user.client_viewer? ? "View only" : "Manager",
        has_login: !user.awaiting_clerk_binding?, target: target(target_user: user))
    end
  end

  # People with a login first, since only they can be opened.
  def workers(contractor:)
    linked = EmployeeAccountLink.portal_eligible.active.where(company_id: @company.id).pluck(:employee_id).to_set
    scope = Employee.where(company_id: @company.id).where("concat_ws(' ', first_name, last_name) ILIKE ?", @pattern)
    scope = contractor ? scope.where(employment_type: "contractor") : scope.where.not(employment_type: "contractor")
    scope.order(:last_name, :first_name, :id).partition { |employee| linked.include?(employee.id) }.flatten.first(LIMIT).map do |employee|
      has_login = linked.include?(employee.id)
      person(employee.id, "employee", employee.display_name, nil, has_login: has_login,
        target: (target(target_employee: employee) if has_login))
    end
  end

  def person(id, type, name, detail, has_login:, target:)
    available = target.present? && (type == "client" || @site_ready)
    { id: id.to_s, type: type, name: name, detail: detail, available: available, login: target&.user,
      reason: (has_login ? (REACHES_MORE unless target) : NO_LOGIN) }
  end

  def target(**who)
    PracticeSession.new(company: @company, staff_user: @staff, **who).payroll_target
  end

  def hold_back_tax_logins(groups)
    ready = groups.values.flatten.select { |person| person[:available] }
    return if ready.empty?

    linked = LoginReach.tax_link_user_ids(ready.map { |person| person[:login] }.uniq, Organization.order(:id).ids).values.flatten
    ready.each { |person| person.merge!(available: false, reason: REACHES_MORE) if linked.include?(person[:login].id) }
  end
end
