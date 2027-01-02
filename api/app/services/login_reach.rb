# frozen_string_literal: true

# Everything one login can reach, for the two rules that must be sure it is
# only a demo's: the QA Agent guard and Practice as. Read fresh each time.
module LoginReach
  module_function

  # Every company the login reaches now, plus any it holds an unexpired grant,
  # invitation or time-only permission to, so a dormant one counts before it
  # can wake up. Call in system scope.
  def company_ids(user)
    links = EmployeeAccountLink.where(user_id: user.id).or(EmployeeAccountLink.where(claim_user_id: user.id))
      .where.not(status: "revoked").joins(:employee).distinct.pluck("employees.company_id")
    # An invitation nobody has claimed names no login, only an email on file. A
    # phone login has no email, and people with none on file aren't all it.
    email = user.email.to_s.strip.downcase
    invited = email.empty? ? [] : EmployeeAccountLink.invited.where(user_id: nil).joins(:employee)
      .where("LOWER(BTRIM(employees.email)) = ?", email).distinct.pluck("employees.company_id")
    ids = user.accessible_company_ids + user.supervisor_company_ids + user.company_assignments.active_access.pluck(:company_id) +
      links + invited + TimekeepingTimeOnlyGrant.active.where(user_id: user.id).pluck(:company_id)
    ids.uniq.sort
  end

  # { organization_id => [user ids] } for any Tax Client Portal link that isn't
  # revoked (invited or active), whether or not that organization's portal is
  # on today. An invitation not yet redeemed has no user, so it matches on the
  # invited address (stored stripped and lowercased) instead, for the logins
  # that have one. Each
  # organization's links are read in its own Tax staff scope, which records
  # nothing (unlike TenantScope.as_tax_system) and can't run inside a Payroll
  # scope.
  def tax_link_user_ids(users, organization_ids)
    user_ids_by_email = users.group_by { |user| user.email.to_s.strip.downcase }.except("").transform_values { |group| group.map(&:id) }
    organization_ids.each_with_object({}) do |organization_id, found|
      rows = TenantScope.with_tax_staff(organization_id) do
        links = TaxClientAccountLink.where(organization_id: organization_id).where.not(status: "revoked")
        links.where(user_id: users.map(&:id))
          .or(links.where(user_id: nil).where("LOWER(BTRIM(tax_client_account_links.invited_email)) IN (?)", user_ids_by_email.keys))
          .distinct.pluck(:user_id, :invited_email)
      end
      linked_user_ids = rows.flat_map do |user_id, invited_email|
        user_id ? [ user_id ] : user_ids_by_email.fetch(invited_email.to_s.strip.downcase, [])
      end
      found[organization_id] = linked_user_ids.uniq if linked_user_ids.any?
    end
  end
end
