# frozen_string_literal: true

module ClientTeamAccess
  class DirectoryQuery
    ACCESS_LEVEL_LABELS = {
      "manager" => "Manager",
      "viewer" => "View-only"
    }.freeze

    STATUS_LABELS = {
      "active" => "Active",
      "invited" => "Invited"
    }.freeze

    ORDER_SQL = <<~SQL.squish
      CASE WHEN users.client_access_level = 'manager' THEN 0 ELSE 1 END ASC,
      CASE WHEN users.invitation_status = 'accepted' THEN 0 ELSE 1 END ASC,
      LOWER(users.name) ASC,
      LOWER(users.email) ASC,
      users.id ASC
    SQL

    def initialize(company:, current_user: nil)
      @company = company
      @current_user = current_user
    end

    def scope
      return User.none if @company.blank? || @company.practice_copy?

      assigned_user_ids = CompanyAssignment.where(company_id: @company.id).active_access.select(:user_id)
      matching_home_company_ids = Company.where(organization_id: @company.organization_id, demo: @company.demo?).select(:id)

      User
        .where(
          role: :client,
          active: true,
          practice_company_id: nil,
          organization_id: @company.organization_id,
          company_id: matching_home_company_ids,
          invitation_status: User::INVITATION_STATUSES,
          id: assigned_user_ids
        )
    end

    def call
      users = scope
        .select(:id, :name, :email, :client_access_level, :invitation_status, :last_login_at)
        .order(Arel.sql(ORDER_SQL))
        .to_a

      members = users.map { |user| serialize_member(user) }

      {
        company: {
          id: @company.id,
          name: @company.name
        },
        members: members,
        counts: {
          total: members.size,
          managers: members.count { |member| member[:access_level] == "manager" },
          viewers: members.count { |member| member[:access_level] == "viewer" },
          active: members.count { |member| member[:status] == "active" },
          invited: members.count { |member| member[:status] == "invited" }
        }
      }
    end

    def serialize_member(user)
      access_level = user.client_access_level == "viewer" ? "viewer" : "manager"
      status = user.invitation_pending? ? "invited" : "active"

      {
        id: user.id,
        name: user.name,
        email: user.email,
        access_level: access_level,
        access_level_label: ACCESS_LEVEL_LABELS.fetch(access_level),
        status: status,
        status_label: STATUS_LABELS.fetch(status),
        last_sign_in_at: user.last_login_at&.iso8601,
        is_current_user: @current_user.present? && user.id == @current_user.id
      }
    end
  end
end
