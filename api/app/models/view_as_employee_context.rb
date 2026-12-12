# frozen_string_literal: true

# The read interface shared with EmployeeAccountLink. A worker without a
# login needs no synthetic database row, even when support views a former job.
class ViewAsEmployeeContext
  attr_reader :employee, :company, :link, :status, :former_access_until, :former_profile_access_until

  delegate :id, :user, to: :link, allow_nil: true
  delegate :id, to: :company, prefix: true
  delegate :id, to: :employee, prefix: true

  def self.resolve(employee, company)
    return unless EmployeeAccountLink.portal_enabled_for?(company)

    links = EmployeeAccountLink.where(company: company, employee: employee)
    now = Time.current
    return if links.where(status: %w[invited active former]).where("activation_locked_until > ?", now).exists?

    link = links.where(status: %w[active former]).order(created_at: :desc, id: :desc).first
    if link
      return if link.former? && !(link.former_access_until && link.former_access_until > now)

      user = link.user
      return unless user&.payroll_access_allowed? && !(user.staff_member? || user.tax_only?) && user.organization_id == company.organization_id
      return unless EmployeeLinks.demo_boundary_allows?(user, company)
    end
    if link.nil? && links.where(status: "revoked").joins(:user).where(users: { invitation_status: "accepted" }).exists?
      return
    end

    context = new(employee, company, link)
    return if context.former? && !(context.former_access_until && context.former_access_until > now)

    context
  end

  def initialize(employee, company, link)
    @employee = employee
    @company = company
    @link = link
    @status = employee.active? && !link&.former? ? "active" : "former"
    @former_access_until = link&.former_access_until
    @former_profile_access_until = link&.former_profile_access_until
    if former? && @former_access_until.nil? && employee.termination_date
      @former_profile_access_until = EmployeeLinks::Close.former_access_deadline(company, employee.termination_date)
      @former_access_until = EmployeeDocuments::TaxFormRetention.access_until(employee, profile_until: @former_profile_access_until)
    end
  end

  def profile_access_open?(now = Time.current)
    return true unless former?

    cutoff = former_profile_access_until || former_access_until
    cutoff.present? && cutoff > now
  end

  def former?
    status == "former"
  end

  def active?
    status == "active"
  end
end
