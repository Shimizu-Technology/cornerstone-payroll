# frozen_string_literal: true

# Records an approved, finalized signing wording for the w9_ceremony:approve
# and w4_ceremony:approve tasks (docs/runbooks/ELECTRONIC_FORM_SIGNING_ACTIVATION.md).
# A preview writes nothing. Approving again after it is recorded changes nothing.
module CeremonyApproval
  class Refused < StandardError; end

  Result = Data.define(:status, :ceremony)

  # Global: one row serves every company. Recording it opens signing at once for
  # every real company that already has Digital W-9 on, so those companies must
  # be named.
  class W9
    AUDIT_ACTION = "w9_ceremony#approved"

    attr_reader :entry

    def initialize(version:, approval_reference: nil, in_house_position_reference: nil)
      @entry = FinalizedSigningText.w9!(version)
      @approval_reference = approval_reference.presence || "in-house finalization 2026-12-20, #{entry.source}"
      @in_house_position_reference = in_house_position_reference.presence || FinalizedSigningText::POSITION_REFERENCE
    end

    def existing
      row = W9CeremonyVersion.find_by(version: entry.version) or return
      return row if row.approved? && row.in_house_position? && row.digest == entry.sha256

      raise Refused, "#{entry.version} is already recorded with different wording or approval. Nothing was changed."
    end

    def attributes
      { version: entry.version, form_revision: entry.form_revision, certification_text: entry.certification_text,
        program_notice: entry.program_notice, status: "approved", approval_reference: @approval_reference,
        in_house_position_reference: @in_house_position_reference }
    end

    # The certification must be the official form's Part II text, word for word.
    def require_form_certification!
      return if entry.certification_text == W9FormEdition.fetch(entry.form_revision).certification_text

      raise Refused, "The certification doesn't match Form W-9 (#{entry.form_revision}) Part II."
    end

    def open_real_companies
      switched_on = Company.where(id: CompanyModuleSwitch.open.where(key: W9Digital::KEY).select(:company_id)).order(:id).to_a
      ids = ModuleSwitch.enabled_company_ids(switched_on, W9Digital::KEY)
      switched_on.select { |company| ids.include?(company.id) && !company.demo? }
    end

    def approve!(actor:, acknowledged_company_ids: [])
      W9CeremonyVersion.transaction do
        # Before any read: a company turning Digital W-9 on right now either
        # finishes first and is listed below, or waits for this to finish.
        ModuleSwitch.lock_w9_signing_wording!
        if (row = existing)
          next Result.new(status: :already_recorded, ceremony: row)
        end

        require_form_certification!
        open_ids = open_real_companies.map(&:id)
        unless acknowledged_company_ids.sort == open_ids
          raise Refused, "Digital W-9 is already on for real companies #{open_ids.inspect}, so this would open signing there at once. " \
            "Turn it off there, or name exactly those companies in OPENS_FOR_COMPANY_IDS."
        end

        now = Time.current
        row = W9CeremonyVersion.create!(**attributes, approved_at: now, in_house_position_at: now)
        AuditLog.record!(actor: actor, company_id: nil, action: AUDIT_ACTION, record_type: "W9CeremonyVersion", record_id: row.id,
          subject_name: row.version, event_category: "compliance",
          metadata: { version: row.version, digest: row.digest, approval_reference: row.approval_reference,
            in_house_position_reference: row.in_house_position_reference, drt_confirmed: false, opens_for_company_ids: open_ids })
        Result.new(status: :recorded, ceremony: row)
      end
    end
  end

  # One company, one signing mode. The row alone opens nothing: W4GoLiveGates
  # still needs the agency position and the company's switches.
  class W4
    AUDIT_ACTION = "w4_ceremony#approved"

    attr_reader :entry, :company

    def initialize(company:, kind:, version:, approval_reference: nil)
      @company = company
      @entry = FinalizedSigningText.w4!(version)
      raise Refused, "#{entry.version} is #{entry.kind} wording, not #{kind}." unless entry.kind == kind
      raise Refused, "Demo and practice companies use draft wording, not approved rows." if company.demo? || company.practice_copy?

      @approval_reference = approval_reference.presence || "in-house finalization 2026-12-20, #{entry.source}"
    end

    def existing
      row = W4CeremonyVersion.find_by(company_id: company.id, version: entry.version) or return
      return row if row.status == "approved" && row.ceremony_kind == entry.kind && row.digest == entry.sha256

      raise Refused, "#{entry.version} is already recorded for this company with different wording or approval. Nothing was changed."
    end

    def attributes
      { version: entry.version, ceremony_kind: entry.kind, text: entry.text, status: "approved", approval_reference: @approval_reference }
    end

    # The wording must carry the jurat of a form year employees can sign today.
    def require_offered_edition!
      edition = W4FormEdition.offered_on.find { |offered| offered.year == entry.edition_year }
      raise Refused, "No final #{entry.edition_year} Form W-4 is offered today." unless edition
      raise Refused, "The wording doesn't carry the #{entry.edition_year} Form W-4 declaration." unless W4CeremonyVersion.valid_text?(entry.text, edition: edition)
    end

    def approve!(actor:)
      W4CeremonyVersion.transaction do
        Company.lock.find(company.id)
        if (row = existing)
          next Result.new(status: :already_recorded, ceremony: row)
        end

        require_offered_edition!
        row = W4CeremonyVersion.create!(company: company, **attributes, approved_at: Time.current)
        AuditLog.record!(actor: actor, company_id: company.id, action: AUDIT_ACTION, record_type: "W4CeremonyVersion", record_id: row.id,
          subject_name: row.version, event_category: "compliance",
          metadata: { version: row.version, kind: row.ceremony_kind, digest: row.digest, approval_reference: row.approval_reference,
            agency_position_basis: W4GoLiveGates.agency_position_basis })
        Result.new(status: :recorded, ceremony: row)
      end
    end
  end
end
