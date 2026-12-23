# frozen_string_literal: true

module TaxPortal
  # Each Tax client's portal status, for the client list and bulk invites:
  #
  # - joined: someone has active portal access to the client (any link).
  # - invited: not joined, and an invitation is waiting (unexpired token).
  # - expired: not joined or invited, and an invitation expired unused.
  # - not_invited: none of those (no link, only revoked ones, or a link the
  #   Phase 4 migration staged that nobody has invited yet).
  #
  # filter narrows a TaxClient relation in SQL, so the list pages and counts
  # stay right at any size. Call both inside the organization's Tax staff
  # scope.
  module ClientPortalStatus
    STATUSES = %w[not_invited invited expired joined].freeze

    LINKS = "SELECT 1 FROM tax_client_account_links portal_links " \
      "WHERE portal_links.organization_id = tax_clients.organization_id AND portal_links.tax_client_id = tax_clients.id"
    JOINED = "EXISTS (#{LINKS} AND portal_links.status = 'active')".freeze
    PENDING = "EXISTS (#{LINKS} AND portal_links.status = 'invited' AND portal_links.invite_token_digest IS NOT NULL " \
      "AND portal_links.invite_expires_at > now())".freeze
    EXPIRED = "EXISTS (#{LINKS} AND portal_links.status = 'invited' AND portal_links.invite_token_digest IS NOT NULL " \
      "AND portal_links.invite_expires_at <= now())".freeze
    CONDITIONS = {
      "joined" => JOINED,
      "invited" => "NOT #{JOINED} AND #{PENDING}",
      "expired" => "NOT #{JOINED} AND NOT #{PENDING} AND #{EXPIRED}",
      "not_invited" => "NOT #{JOINED} AND NOT #{PENDING} AND NOT #{EXPIRED}"
    }.freeze

    module_function

    def valid?(value)
      STATUSES.include?(value)
    end

    # relation narrowed to clients in that status; relation itself for nil.
    def filter(relation, status)
      return relation if status.nil?
      raise ArgumentError, "Unknown portal status" unless valid?(status)

      relation.where(Arel.sql(CONDITIONS.fetch(status)))
    end

    # Clients nobody has portal access to yet.
    def without_access(relation)
      relation.where(Arel.sql("NOT #{JOINED}"))
    end

    # { client_id => { status:, invited_at:, invite_expires_at:, joined_at: } }
    # for these clients. invited_at and invite_expires_at describe the newest
    # waiting (or else expired) invitation.
    def for_clients(organization, client_ids)
      ids = Array(client_ids).uniq
      return {} if ids.empty?

      links = TaxClientAccountLink.uncached do
        TaxClientAccountLink.for_organization(organization).where(tax_client_id: ids).where.not(status: "revoked")
          .pluck(:tax_client_id, :status, :invite_token_digest, :invite_expires_at, :last_invited_at, :updated_at, :accepted_at)
      end
      now = Time.current
      grouped = links.group_by(&:first)
      ids.to_h { |id| [ id, summarize(grouped.fetch(id, []), now) ] }
    end

    def summarize(rows, now)
      active = rows.select { |row| row[1] == "active" }
      if active.any?
        return { status: "joined", invited_at: nil, invite_expires_at: nil,
                 joined_at: active.filter_map { |row| row[6] }.min&.iso8601 }
      end

      tokens = rows.select { |row| row[1] == "invited" && row[2].present? && row[3] }
      pending = tokens.select { |row| row[3] > now }
      chosen = (pending.presence || tokens).max_by { |row| row[3] }
      return { status: "not_invited", invited_at: nil, invite_expires_at: nil, joined_at: nil } unless chosen

      { status: pending.any? ? "invited" : "expired", invited_at: (chosen[4] || chosen[5])&.iso8601,
        invite_expires_at: chosen[3].iso8601, joined_at: nil }
    end
    private_class_method :summarize
  end
end
