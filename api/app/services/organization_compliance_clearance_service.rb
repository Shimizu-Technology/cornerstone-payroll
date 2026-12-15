# frozen_string_literal: true

# Grants and revokes organization compliance clearances (#970). Only an
# active platform admin (:manage_platform) acting on their own session, with
# a second factor verified within MfaPolicy::STEP_UP_MAX_AGE_MINUTES whatever
# REQUIRE_MFA says, may do either. Every change writes a security AuditLog.
#
# Lock order matches OrganizationModuleSwitchService.turn_on!: the
# Organization row (FOR NO KEY UPDATE), then the clearance rows. A switch
# activation therefore reads the clearance either before or after a grant or
# revoke commits, never in between.
module OrganizationComplianceClearanceService
  class Error < StandardError; end
  class Forbidden < Error; end
  class Invalid < Error; end
  class Conflict < Error; end
  class StepUpRequired < Error; end

  class << self
    def allowed?(actor)
      actor.present? && actor.active? && StaffRolePolicy.allowed?(actor, :manage_platform)
    end

    def grant!(organization, kind:, actor:, reason:, session_claims:, reference_note: nil)
      authorize!(actor, session_claims)
      kind = validate_kind!(kind)
      reason = normalize_reason!(reason, "reason")
      reference_note = normalize_optional!(reference_note, "reference_note")

      OrganizationComplianceClearance.transaction do
        locked = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        if OrganizationComplianceClearance.active.for_kind(kind).where(organization_id: locked.id).lock.exists?
          raise Conflict, "This organization already has an active #{kind} clearance. Revoke it before recording a new one."
        end

        clearance = OrganizationComplianceClearance.create!(
          organization: locked, kind: kind, granted_by: actor, granted_at: ApplicationRecord.database_now,
          reason: reason, reference_note: reference_note
        )
        record_audit!(locked, actor, clearance, "granted", before: nil)
        clearance
      end
    rescue ActiveRecord::RecordNotUnique
      raise Conflict, "This organization already has an active #{kind} clearance. Revoke it before recording a new one."
    end

    def revoke!(organization, clearance_id:, actor:, reason:, session_claims:)
      authorize!(actor, session_claims)
      reason = normalize_reason!(reason, "revoke_reason")

      OrganizationComplianceClearance.transaction do
        locked = OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
        clearance = OrganizationComplianceClearance.where(organization_id: locked.id).lock.find_by(id: clearance_id)
        raise ActiveRecord::RecordNotFound, "Compliance clearance not found" unless clearance
        raise Conflict, "This compliance clearance is already revoked" unless clearance.active?

        before = snapshot(clearance)
        now = [ ApplicationRecord.database_now, clearance.granted_at ].max
        clearance.update!(revoked_at: now, revoked_by: actor, revoke_reason: reason)
        record_audit!(locked, actor, clearance, "revoked", before: before)
        clearance
      end
    end

    def as_json_for(clearance, names = {})
      {
        id: clearance.id,
        organization_id: clearance.organization_id,
        kind: clearance.kind,
        active: clearance.active?,
        granted_at: clearance.granted_at&.iso8601,
        granted_by_id: clearance.granted_by_id,
        granted_by: names[clearance.granted_by_id],
        reason: clearance.reason,
        reference_note: clearance.reference_note,
        revoked_at: clearance.revoked_at&.iso8601,
        revoked_by_id: clearance.revoked_by_id,
        revoked_by: names[clearance.revoked_by_id],
        revoke_reason: clearance.revoke_reason
      }
    end

    private

    # A Clerk impersonation token ("act") or a View-As session carries someone
    # else's session, never the actor's own second factor.
    def authorize!(actor, session_claims)
      raise Forbidden, "Compliance clearances cannot be changed while viewing as another user." if Current.view_as_grant
      raise Forbidden, StaffRolePolicy.error_message(:manage_platform) unless allowed?(actor)
      return if session_claims.is_a?(Hash) && !session_claims.key?("act") &&
        MfaPolicy.recently_verified_second_factor?(session_claims)

      raise StepUpRequired, "Confirm it's you with your second sign-in step to change compliance clearances."
    end

    def validate_kind!(kind)
      value = kind.to_s
      return value if OrganizationComplianceClearance::KINDS.include?(value)

      raise Invalid, "Unknown compliance clearance kind"
    end

    def normalize_reason!(value, field)
      trimmed = value.is_a?(String) ? value.strip : nil
      return trimmed if trimmed.present? && trimmed.length <= OrganizationComplianceClearance::REASON_MAX_LENGTH

      raise Invalid, "Enter a #{field.tr('_', ' ')} of up to #{OrganizationComplianceClearance::REASON_MAX_LENGTH} characters"
    end

    def normalize_optional!(value, field)
      return nil if value.nil?
      raise Invalid, "#{field.tr('_', ' ').capitalize} must be a string" unless value.is_a?(String)

      trimmed = value.strip
      return nil if trimmed.empty?
      return trimmed if trimmed.length <= OrganizationComplianceClearance::REASON_MAX_LENGTH

      raise Invalid, "Enter a #{field.tr('_', ' ')} of up to #{OrganizationComplianceClearance::REASON_MAX_LENGTH} characters"
    end

    def snapshot(clearance)
      as_json_for(clearance).except(:granted_by, :revoked_by).transform_keys(&:to_s)
    end

    def record_audit!(organization, actor, clearance, event, before:)
      AuditLog.record!(
        user: actor,
        organization_id: organization.id,
        company_id: nil,
        action: "organization_compliance_clearance##{event}",
        record_type: "OrganizationComplianceClearance",
        record_id: clearance.id,
        subject_name: "#{organization.name} (#{clearance.kind})",
        event_category: "security",
        metadata: { "kind" => clearance.kind, "before_values" => before, "after_values" => snapshot(clearance) }.compact
      )
    end
  end
end
