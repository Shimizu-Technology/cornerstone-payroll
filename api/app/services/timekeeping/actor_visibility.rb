# frozen_string_literal: true

module Timekeeping
  # Who made a time-lock change (a locked or unlocked date range, a cutoff
  # change), as each viewer may see it. Firm staff see every name and reason.
  # Anyone else (client managers, and any audience added later) sees
  # "Cornerstone" with no name or reason for a change made by the firm, and
  # names and reasons only for changes made by their own company's team.
  module ActorVisibility
    CORNERSTONE = "cornerstone"
    OWN_TEAM = "your_team"
    CORNERSTONE_LABEL = "Cornerstone"

    module_function

    def full_detail?(audience)
      audience == :staff
    end

    # Ids of the given users who belong to this company's own team: client
    # logins of the company, or once assigned to it. One query.
    def own_team_ids(company_id, users)
      clients = users.compact.uniq.select(&:client?)
      return Set.new if clients.empty?

      assigned = CompanyAssignment.where(company_id: company_id, user_id: clients.map(&:id)).pluck(:user_id).to_set
      clients.select { |user| user.company_id == company_id || assigned.include?(user.id) }.to_set(&:id)
    end

    # "cornerstone" or "your_team": a change with no user (carried from
    # another system) counts as the firm's.
    def kind(user_id, own_team_ids)
      user_id && own_team_ids.include?(user_id) ? OWN_TEAM : CORNERSTONE
    end

    # Whether this viewer may see the name and reason written with a change.
    def detail_visible?(audience, user_id, own_team_ids)
      full_detail?(audience) || kind(user_id, own_team_ids) == OWN_TEAM
    end
  end
end
