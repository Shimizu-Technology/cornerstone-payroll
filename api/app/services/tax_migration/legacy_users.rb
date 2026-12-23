# frozen_string_literal: true

module TaxMigration
  # Table 23, users (#995). Runner calls bind_staff! before Tables 1-12, so
  # every later table can bind a legacy staff reference to a Payroll login,
  # and stage_clients! after the clients are migrated.
  #
  # Staff (role admin or employee) are bound to a Payroll user only when all
  # of these hold, and are otherwise kept as a historical name only:
  # - employment_status is active and the user was never terminated;
  # - the legacy row names both payroll_user_id and payroll_grant_id (a
  #   payroll_only_* placeholder login from cornerstone-tax PR #80 counts);
  # - neither appears in any legacy user's last_unlinked_payroll_user_id or
  #   unlinked_payroll_grant_ids, so an unlinked identity is never re-bound;
  # - tax_staff_grant_lookup finds that exact grant active for that active
  #   staff user in this organization (never matched by email, never across
  #   organizations).
  # A bound user is recorded once as a tax_user crosswalk entry. A mapped
  # user who no longer passes is left unbound on this run (counted), and a
  # mapping that now points at another Payroll user fails closed.
  #
  # A legacy portal client (role client) becomes an invited, self
  # TaxClientAccountLink on its migrated client: no user, no invite token
  # (staff send a fresh invite), never linked to a Payroll login by email.
  # legacy_portal_login marks it, so its invite says the portal has moved.
  # A client keeps one self link, found again on a rerun, so a changed email
  # updates it instead of adding another; a link staff already activated or
  # sent an invite for is left alone.
  class LegacyUsers
    include TableWriter

    STAFF_ROLES = %w[admin employee].freeze
    TABLE = "users"

    attr_reader :stats, :adjustments

    def initialize(source:, organization:)
      @source = source
      @organization = organization
      @crosswalk = {}
      @stats = TableWriter.empty_stats([ TABLE ])
      @adjustments = Hash.new(0)
      @bound = {}
    end

    # The Payroll user bound to a legacy user ID this run, or nil.
    def user_id(legacy_id)
      legacy_id.nil? ? nil : @bound[Integer(legacy_id)]
    end

    def bind_staff!
      each_row(TABLE) do |row|
        next unless STAFF_ROLES.include?(row["role"])

        mapped_id = mapped("tax_user", row["id"])
        payroll_user_id = eligible_payroll_user_id(row)
        if payroll_user_id.nil?
          @adjustments["tax_user_binding_suspended"] += 1 if mapped_id
          next count(TABLE, "skipped")
        end

        outcome = mapped_id ? "unchanged" : "created"
        map!("tax_user", row["id"], payroll_user_id)
        @bound[Integer(row["id"])] = payroll_user_id
        count(TABLE, outcome)
      end
      self
    end

    def stage_clients!
      links = TaxClientAccountLink.for_organization(@organization).where(relationship: "self").where.not(status: "revoked")
        .order(:id).group_by(&:tax_client_id)
      staged = Set.new
      each_row(TABLE) do |row|
        next if STAFF_ROLES.include?(row["role"])

        tax_client_id = mapped("tax_client", row["client_id"])
        unless row["role"] == "client" && tax_client_id
          @adjustments["client_users_without_client"] += 1
          next count(TABLE, "skipped")
        end
        # One self link per client: a second legacy login for the same client
        # would only flip its email back and forth between runs.
        unless staged.add?(tax_client_id)
          @adjustments["client_users_sharing_client"] += 1
          next count(TABLE, "skipped")
        end

        existing = links.fetch(tax_client_id, [])
        link = existing.find(&:active?) || existing.first || new_record(TaxClientAccountLink)
        # Staff may already have linked the client or sent an invite in
        # Payroll; that link is theirs and stays as it is.
        next count(TABLE, "unchanged") unless link.new_record? || (link.invited? && link.invite_token_digest.nil?)

        assign(TABLE, row, link, tax_client_id: tax_client_id, relationship: "self", status: "invited", user_id: nil,
          authorization_basis: "self", invited_email: self.class.invited_email(row["email"]), legacy_portal_login: true)
        link.assign_attributes(created_at: row["created_at"], updated_at: row["updated_at"]) if link.new_record?
        write(TABLE, link)
      end
      self
    end

    # A legacy client's email as an invite address: lowercased, or nil when
    # it isn't one.
    def self.invited_email(value)
      email = value.to_s.strip.downcase
      email.match?(URI::MailTo::EMAIL_REGEXP) && email.length <= 320 ? email : nil
    end

    # Grant and user IDs any legacy user was unlinked from.
    def self.unlinked(source)
      rows = source.rows(TABLE)
      [ rows.filter_map { |row| row["last_unlinked_payroll_user_id"]&.then { |id| Integer(id) } }.to_set,
        rows.flat_map { |row| Array(row["unlinked_payroll_grant_ids"]).map { |id| Integer(id) } }.to_set ]
    end

    # The Payroll user ID a legacy staff row may bind to, or nil. Parity asks
    # the same question.
    def self.eligible_payroll_user_id(row, organization:, unlinked:)
      return nil unless STAFF_ROLES.include?(row["role"]) && row["employment_status"] == "active" && row["terminated_at"].nil?

      user_id = row["payroll_user_id"] && Integer(row["payroll_user_id"])
      grant_id = row["payroll_grant_id"] && Integer(row["payroll_grant_id"])
      return nil unless user_id && grant_id

      unlinked_users, unlinked_grants = unlinked
      return nil if unlinked_users.include?(user_id) || unlinked_grants.include?(grant_id)

      grant = TaxStaffAccessGrant.lookup_active(user_id: user_id, organization_id: organization.id)
      grant && grant.id == grant_id ? user_id : nil
    end

    private

    def eligible_payroll_user_id(row)
      @unlinked ||= self.class.unlinked(@source)
      self.class.eligible_payroll_user_id(row, organization: @organization, unlinked: @unlinked)
    end
  end
end
