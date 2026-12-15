# frozen_string_literal: true

module QaAgents
  # Read-only proof that every agent-owned "QA Agent" login can reach only demo
  # companies. The operator passes the email LIKE pattern at run time; it never
  # lives in the repository. The report names users by id and role, never by
  # email. See docs/runbooks/QA_AGENT_ACCOUNTS.md.
  class Guard
    REQUIRED_MARKER = "+qa-"
    ALLOWED_ROLES = %w[client manager portal_employee time_supervisor tax_client].freeze

    Result = Data.define(:lines, :reasons) do
      def ok?
        reasons.empty?
      end
    end

    def self.call(pattern)
      new(pattern).call
    end

    def initialize(pattern)
      @pattern = pattern.to_s.strip
    end

    def call
      reasons = pattern_reasons
      return Result.new(lines: [], reasons: reasons) if reasons.any?

      ActiveRecord::Base.while_preventing_writes do
        users, non_demo_organization_ids = TenantScope.as_system(reason: "QA Agent guard read-only check") do
          [ User.where("LOWER(users.email) LIKE ?", pattern.downcase).order(:id).to_a,
            Organization.where(demo: false).order(:id).pluck(:id) ]
        end
        next Result.new(lines: [], reasons: [ "pattern matches no users" ]) if users.empty?

        # Tax tables sit outside the Payroll scope, so this read runs after it.
        tax_link_organizations = tax_link_organization_ids(users, non_demo_organization_ids)
        TenantScope.as_system(reason: "QA Agent guard read-only check") { check_users(users, tax_link_organizations) }
      end
    end

    private

    attr_reader :pattern

    def pattern_reasons
      return [ "pattern is blank" ] if pattern.empty?
      return [ "pattern must contain #{REQUIRED_MARKER}" ] unless pattern.downcase.include?(REQUIRED_MARKER)

      []
    end

    def check_users(users, tax_link_organizations)
      lines = []
      reasons = []
      users.each do |user|
        company_ids = reachable_company_ids(user)
        lines << "user=#{user.id} role=#{user.role} active=#{user.active? ? 'yes' : 'no'} companies=#{company_ids.join(',').presence || 'none'}"
        user_reasons = user_reasons(user, company_ids)
        if (organization_ids = tax_link_organization_ids_for(tax_link_organizations, user.id)).any?
          user_reasons << "has Tax portal links to non-demo organizations #{organization_ids.join(',')}"
        end
        reasons.concat(user_reasons.map { |reason| "user=#{user.id} #{reason}" })
      end
      Result.new(lines: lines, reasons: reasons)
    end

    # Any Tax Client Portal link that isn't revoked (invited or active) to a
    # non-demo organization, whether or not that organization's portal is on
    # today. An invitation not yet redeemed has no user, so it matches on the
    # invited address (stored stripped and lowercased) instead. Each
    # organization's links are read in its own Tax staff scope, which records
    # nothing (unlike TenantScope.as_tax_system).
    def tax_link_organization_ids(users, organization_ids)
      user_ids_by_email = users.group_by { |user| user.email.to_s.strip.downcase }.transform_values { |group| group.map(&:id) }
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

    def tax_link_organization_ids_for(tax_link_organizations, user_id)
      tax_link_organizations.select { |_organization_id, user_ids| user_ids.include?(user_id) }.keys.sort
    end

    # Every company the login reaches now, plus any it holds an unexpired grant
    # to, so a dormant grant to a real client fails before it can wake up.
    def reachable_company_ids(user)
      ids = user.accessible_company_ids + user.supervisor_company_ids +
        user.company_assignments.active_access.pluck(:company_id) + linked_employee_company_ids(user)
      ids.uniq.sort
    end

    def user_reasons(user, company_ids)
      reasons = []
      reasons << "role #{user.role} is not allowed" unless ALLOWED_ROLES.include?(user.role)
      non_demo = company_ids - Company.where(id: company_ids).demo.pluck(:id)
      reasons << "reaches non-demo companies #{non_demo.join(',')}" if non_demo.any?
      if user.manager? && !user.home_company_fallback_revoked?
        reasons << "manager without explicit company assignments falls back to its home company"
      end
      reasons << "holds an active Tax staff access grant" if TaxStaffAccessGrant.active_for_user?(user)
      reasons
    end

    def linked_employee_company_ids(user)
      EmployeeAccountLink.where(user_id: user.id).where.not(status: "revoked")
        .joins(:employee).distinct.pluck("employees.company_id")
    end
  end
end
