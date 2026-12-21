# frozen_string_literal: true

module Timekeeping
  # Who made a time-lock change (a locked or unlocked date range, a cutoff
  # change), as each viewer may see it. Firm staff see every name and reason.
  # Anyone else (client managers, and any audience added later) sees
  # "Cornerstone" with no name or reason for a change made by the firm, and
  # names and reasons only for changes made by their own company's team.
  #
  # Which side made a change is recorded with it when it is written, never
  # read from the actor's current role or assignments: a staff login that
  # later becomes a client must not expose the firm's notes, and a removed
  # assignment must not relabel the team's changes. A row with no recorded
  # kind reads as the firm's.
  module ActorVisibility
    CORNERSTONE = "cornerstone"
    OWN_TEAM = "your_team"
    KINDS = [ CORNERSTONE, OWN_TEAM ].freeze
    CORNERSTONE_LABEL = "Cornerstone"

    module_function

    def full_detail?(audience)
      audience == :staff
    end

    # The kind to record for a change being written now. Only a client login
    # acting through the client portal is the company's own team; the write
    # itself has already checked that they may act for this company.
    def kind_for_write(audience:, user:)
      audience == :client && user.is_a?(User) && user.client? ? OWN_TEAM : CORNERSTONE
    end

    # A stored kind, failing closed: anything but "your_team" is the firm's.
    def stored(kind)
      kind == OWN_TEAM ? OWN_TEAM : CORNERSTONE
    end

    # Whether this viewer may see the name and reason written with a change.
    def detail_visible?(audience, stored_kind)
      full_detail?(audience) || stored(stored_kind) == OWN_TEAM
    end
  end
end
