# frozen_string_literal: true

module TaxPortal
  # Staff Portal Access invitations for one Tax client (#985, p3.04). Runs
  # inside the organization's Tax staff scope and the caller's transaction;
  # the caller audits.
  #
  # An invitation is a TaxClientAccountLink in status invited with a
  # single-use token: the raw token goes back to the caller once and only its
  # SHA-256 digest is stored (TaxClientAccountLink.generate_invite_token, the
  # format TaxPortal::InviteRedemptionService redeems). A non-self link
  # records its authorization basis up front, with what that basis needs:
  #
  # - joint_return_spouse: a spouse, on an individual client filing
  #   married_filing_jointly.
  # - entity_officer: a business owner or authorized representative of a
  #   business client, with the officer's authority document.
  # - form_2848_poa, form_8821: the signed form as the authority document.
  # - sec_7216_disclosure_consent: the client's active portal_third_party_access
  #   Disclosure consent. When the client named whom to share with as they
  #   signed it (a TaxPortalShareRequest, whatever its status), only that
  #   address is invited.
  #
  # An authority document is a clean, undeleted file in the client's Tax
  # Documents Vault.
  #
  # A self invitation takes over the client's staged self link (an invited
  # link with no token, as the Phase 4 migration stages a legacy portal
  # login) rather than adding a second one beside it. With replace:, a self
  # invitation also takes over an earlier invitation in place, so a client
  # never holds two live invitations: :expired replaces one that has
  # expired, and :any (a bulk "resend") one still waiting too. Any other
  # invited self link of the client is revoked as replaced. Each issued
  # invitation stamps last_invited_at.
  class StaffPortalAccessService
    # log_reason: what the audit log says when error names someone.
    Refusal = Data.define(:status, :code, :error, :fields, :log_reason) do
      def initialize(status:, code:, error:, fields: nil, log_reason: nil)
        super
      end
    end
    Invitation = Data.define(:link, :raw_token)

    MAX_INVITE_DAYS = 30
    REPLACE_MODES = [ nil, :expired, :any ].freeze
    REPLACED_REASON = "Replaced by a new invitation"
    DOCUMENT_REQUIRED_BASES = %w[form_2848_poa form_8821 entity_officer].freeze
    BASIS_RELATIONSHIPS = {
      "joint_return_spouse" => %w[spouse],
      "entity_officer" => %w[business_owner authorized_representative]
    }.freeze

    def self.invite_url(organization, raw_token)
      origin = TaxPortalOriginRegistry.portal_origin(organization.portal_host_label)
      # A URL fragment never reaches a server or its request logs.
      origin && "#{origin}/invite#token=#{raw_token}"
    end

    def initialize(organization:, tax_client:, actor:)
      @organization = organization
      @tax_client = tax_client
      @actor = actor
    end

    # An Invitation, or a Refusal naming the fields (never their values).
    # Holds the client FOR NO KEY UPDATE until the caller's transaction ends,
    # so concurrent invitations for one client never both pass the duplicate
    # checks, and the client can't be archived meanwhile. A self invitation
    # also holds the client's waiting self links FOR UPDATE before those
    # checks, so a redemption or revoke of one (which lock the link) either
    # commits first and is seen, or waits until this invitation commits.
    def invite(attributes, replace: nil)
      raise ArgumentError, "replace must be nil, :expired or :any" unless REPLACE_MODES.include?(replace)

      @replace = replace
      @tax_client = TaxClient.for_organization(@organization).lock("FOR NO KEY UPDATE").find(@tax_client.id)
      return refuse(:unprocessable_content, "tax_client_archived", "An archived client can't be invited to the portal") if @tax_client.archived?
      return refuse(:unprocessable_content, "tax_client_internal", "The firm's internal client has no portal") if @tax_client.internal?

      relationship = attributes[:relationship].to_s.strip.downcase
      unless TaxClientAccountLink::RELATIONSHIPS.include?(relationship)
        return refuse(:unprocessable_content, "portal_invite_invalid", "Choose a relationship", %w[relationship])
      end

      email = attributes[:invited_email].is_a?(String) ? attributes[:invited_email].strip.downcase : ""
      unless email.length.between?(3, 320) && email.match?(URI::MailTo::EMAIL_REGEXP)
        return refuse(:unprocessable_content, "portal_invite_invalid", "Enter the invitee's email address", %w[invited_email])
      end

      lifetime = invite_lifetime(attributes[:expires_in_days])
      unless lifetime
        return refuse(:unprocessable_content, "portal_invite_invalid", "expires_in_days must be 1 to #{MAX_INVITE_DAYS}",
          %w[expires_in_days])
      end

      notes = attributes[:authorization_notes]
      unless notes.nil? || notes.is_a?(String)
        return refuse(:unprocessable_content, "portal_invite_invalid", "authorization_notes must be text", %w[authorization_notes])
      end

      basis = attributes[:authorization_basis].to_s.strip.downcase.presence
      basis_refusal, document, consent = relationship == "self" ? self_basis(basis, attributes) : non_self_basis(basis, relationship, attributes)
      return basis_refusal if basis_refusal

      mismatch = consent && share_request_refusal(consent, email)
      return mismatch if mismatch

      lock_invited_self_links! if relationship == "self"
      conflict = duplicate_refusal(relationship, email)
      return conflict if conflict

      raw_token, digest = TaxClientAccountLink.generate_invite_token
      link = (reusable_self_link if relationship == "self") ||
        TaxClientAccountLink.new(organization: @organization, tax_client: @tax_client)
      replaced = relationship == "self" && @replace ? replace_other_invitations!(link) : nil
      return replaced if replaced.is_a?(Refusal)
      # A link reissued in place keeps the token it replaces, so that old link says so.
      link.replaced_invite_token_digest = link.invite_token_digest if link.invite_token_digest.present?
      link.assign_attributes(
        relationship: relationship,
        authorization_basis: relationship == "self" ? "self" : basis, authority_document: document, tax_return_consent: consent,
        authorization_notes: notes.presence,
        notification_preference: attributes[:notification_preference].presence || "email",
        status: "invited", invite_token_digest: digest, invite_expires_at: lifetime.from_now,
        invited_by: @actor, invited_email: email, last_invited_at: Time.current
      )
      return refuse(:unprocessable_content, "portal_invite_invalid", "Validation failed", link.errors.attribute_names.map(&:to_s).uniq.sort) unless link.save

      Invitation.new(link: link, raw_token: raw_token)
    end

    private

    def self_basis(basis, attributes)
      unless basis.nil? || basis == "self"
        return [ refuse(:unprocessable_content, "authorization_basis_invalid", "A self link's basis is self", %w[authorization_basis]) ]
      end
      if attributes[:tax_return_consent_id].present?
        return [ refuse(:unprocessable_content, "portal_invite_invalid", "A self link needs no §7216 consent", %w[tax_return_consent_id]) ]
      end

      document = nil
      if attributes[:authority_document_id].present?
        document = authority_document(attributes[:authority_document_id])
        return [ document_refusal ] unless document
      end
      [ nil, document, nil ]
    end

    def non_self_basis(basis, relationship, attributes)
      unless TaxClientAccountLink::NON_SELF_AUTHORIZATION_BASES.include?(basis)
        return [ refuse(:unprocessable_content, "authorization_basis_required",
          "A non-self link needs a recorded authorization basis", %w[authorization_basis]) ]
      end
      allowed = BASIS_RELATIONSHIPS[basis]
      if allowed && !allowed.include?(relationship)
        return [ refuse(:unprocessable_content, "authorization_basis_invalid",
          "#{basis} needs a #{allowed.join(' or ')} relationship", %w[relationship authorization_basis]) ]
      end
      if basis == "joint_return_spouse" &&
          (@tax_client.client_type != "individual" || @tax_client.filing_status != ActingLinkAuthority::JOINT_FILING_STATUS)
        return [ refuse(:unprocessable_content, "authorization_basis_invalid",
          "A joint return spouse needs an individual client filing married_filing_jointly", %w[authorization_basis]) ]
      end
      if basis == "entity_officer" && @tax_client.client_type != "business"
        return [ refuse(:unprocessable_content, "authorization_basis_invalid",
          "An entity officer needs a business client", %w[authorization_basis]) ]
      end

      document = nil
      if attributes[:authority_document_id].present?
        document = authority_document(attributes[:authority_document_id])
        return [ document_refusal ] unless document
      elsif DOCUMENT_REQUIRED_BASES.include?(basis)
        return [ refuse(:unprocessable_content, "authority_document_required",
          "Attach the signed authority document from the client's Tax Documents Vault", %w[authority_document_id]) ]
      end

      consent = nil
      if basis == "sec_7216_disclosure_consent"
        consent = portal_access_consent(attributes[:tax_return_consent_id])
        unless consent
          return [ refuse(:unprocessable_content, "authorization_consent_required",
            "Choose the client's active portal_third_party_access Disclosure consent", %w[tax_return_consent_id]) ]
        end
      elsif attributes[:tax_return_consent_id].present?
        return [ refuse(:unprocessable_content, "portal_invite_invalid",
          "Only a sec_7216_disclosure_consent link cites a §7216 consent", %w[tax_return_consent_id]) ]
      end
      [ nil, document, consent ]
    end

    # The client's oldest self link staged without a token, or with replace:,
    # the oldest invited self link that may be replaced; nil if none.
    # Locked (lock_invited_self_links! already holds it), and still invited.
    def reusable_self_link
      link = TaxClientAccountLink.uncached { replaceable_self_links.order(:id).lock("FOR UPDATE").first }
      link if link&.invited?
    end

    # FOR UPDATE, in id order, on the client's waiting self links. Rows a
    # concurrent redemption or revoke changed are re-read once it commits.
    def lock_invited_self_links!
      TaxClientAccountLink.uncached { invited_self_links.order(:id).lock("FOR UPDATE").load }
    end

    def invited_self_links
      TaxClientAccountLink.for_organization(@organization).invited.where(tax_client_id: @tax_client.id, relationship: "self")
    end

    def replaceable_self_links
      staged = invited_self_links.where(invite_token_digest: nil, invite_expires_at: nil)
      case @replace
      when :any then invited_self_links
      when :expired then staged.or(invited_self_links.where(TaxClientAccountLink.arel_table[:invite_expires_at].lteq(Time.current)))
      else staged
      end
    end

    # Revokes the client's other replaceable invited self links, so only the
    # one being issued stays live. A Refusal if one can't be revoked.
    def replace_other_invitations!(keep)
      others = TaxClientAccountLink.uncached { replaceable_self_links.where.not(id: keep.id).lock("FOR UPDATE").to_a }
      others.each { |other| other.revoke!(actor: @actor, reason: REPLACED_REASON, replaced: true) }
      nil
    rescue ActiveRecord::RecordInvalid
      refuse(:unprocessable_content, "portal_invite_invalid", "An earlier invitation couldn't be replaced")
    end

    def duplicate_refusal(relationship, email)
      links = TaxClientAccountLink.for_organization(@organization).where(tax_client_id: @tax_client.id)
      if relationship == "self" && TaxClientAccountLink.uncached { links.active.where(relationship: "self").exists? }
        return refuse(:conflict, "portal_self_link_exists", "This client already has an active self link; revoke it first")
      end

      unexpired = links.invited.where(TaxClientAccountLink.arel_table[:invite_expires_at].gt(Time.current))
      # A resend (replace: :any) replaces the client's own waiting taxpayer
      # invitation in place; nothing else replaces a waiting one.
      resend = relationship == "self" && @replace == :any
      pending = unexpired.where(invited_email: email)
      pending = pending.where.not(relationship: "self") if resend
      if TaxClientAccountLink.uncached { pending.exists? }
        return refuse(:conflict, "portal_invite_pending", "An unexpired invitation to this email is pending; revoke it first")
      end

      # One live taxpayer invitation per client, whatever address it went to.
      return unless relationship == "self" && !resend && TaxClientAccountLink.uncached { unexpired.where(relationship: "self").exists? }

      refuse(:conflict, "portal_self_invite_pending", "This client's taxpayer invitation to another address is still waiting; revoke it first")
    end

    def invite_lifetime(value)
      return TaxClientAccountLink::DEFAULT_INVITE_LIFETIME if value.blank?

      days = value.to_s.match?(/\A\d{1,2}\z/) ? value.to_i : nil
      days.days if days&.between?(1, MAX_INVITE_DAYS)
    end

    # Held FOR NO KEY UPDATE so it can't be deleted before the link commits.
    def authority_document(value)
      id = record_id(value)
      document = id && TaxReturnDocument.for_organization(@organization).where(tax_client_id: @tax_client.id).live
        .lock("FOR NO KEY UPDATE").find_by(id: id)
      document if document&.downloadable?
    end

    def document_refusal
      refuse(:unprocessable_content, "authority_document_invalid",
        "The authority document must be a clean, undeleted file in this client's Tax Documents Vault", %w[authority_document_id])
    end

    def portal_access_consent(value)
      id = record_id(value)
      consent = id && TaxReturnConsent.uncached do
        TaxReturnConsent.for_organization(@organization).where(tax_client_id: @tax_client.id, consent_kind: "disclosure",
          purpose_key: "portal_third_party_access").active_at(Time.current).find_by(id: id)
      end
      consent
    end

    # The client signed for one person at one address, so that is the only one
    # the consent ever invites: while their request waits, after it is answered
    # or dismissed, and when an expired invitation is sent again. The request
    # stays locked until the invitation commits.
    def share_request_refusal(consent, email)
      request = TaxPortalShareRequest.uncached do
        TaxPortalShareRequest.for_organization(@organization)
          .where(tax_client_id: @tax_client.id, tax_return_consent_id: consent.id).order(:id).lock.first
      end
      return if request.nil? || request.email == email

      asker = (@tax_client.first_name unless @tax_client.business?).presence || @tax_client.display_name.presence || "Your client"
      Refusal.new(status: :unprocessable_content, code: "share_request_email_mismatch", fields: %w[invited_email],
        error: "#{asker} asked you to invite #{request.email}. " \
          "To invite a different address, revoke this consent under Client consents, then ask them to sign the form " \
          "again in their portal with the new address.",
        log_reason: "The invited address isn't the one in the client's share request")
    end

    def record_id(value)
      id = value.to_s
      id.to_i if id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1
    end

    def refuse(status, code, error, fields = nil)
      Refusal.new(status: status, code: code, error: error, fields: fields)
    end
  end
end
