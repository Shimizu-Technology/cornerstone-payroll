# frozen_string_literal: true

module TaxStaffAccess
  class GrantService
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code:, status: :unprocessable_content)
        super(message)
        @code = code
        @status = status
      end
    end

    def initialize(actor:)
      @actor = actor
    end

    def grant!(organization_id:, user_id:, tax_role:, tax_user_id: nil, metadata: {})
      with_canonical_locks(organization_id: organization_id, user_id: user_id) do |organization, target_user, existing_grants|
        if existing_grants.any?(&:active?)
          raise Error.new(
            "User already has an active Tax staff access grant in this organization",
            code: "active_grant_exists",
            status: :conflict
          )
        end

        grant = TaxStaffAccessGrant.create!(
          organization: organization,
          user: target_user,
          tax_role: tax_role,
          tax_user_id: tax_user_id,
          status: "active",
          granted_by: @actor,
          granted_at: ApplicationRecord.database_now,
          metadata: normalized_metadata(metadata)
        )

        record_audit!(
          action: "tax_staff_access_grants#granted",
          grant: grant,
          target_user: target_user,
          before_values: {},
          after_values: audit_snapshot(grant)
        )

        grant
      end
    end

    def update!(grant_id:, organization_id:, tax_role: :unset, tax_user_id: :unset, metadata: :unset)
      target = TaxStaffAccessGrant.find_by(id: grant_id)
      raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless target

      if target.organization_id != organization_id.to_i
        raise Error.new("Grant does not belong to the selected organization", code: "cross_organization_forbidden", status: :forbidden)
      end

      with_canonical_locks(organization_id: target.organization_id, user_id: target.user_id) do |_organization, target_user, existing_grants|
        grant = existing_grants.find { |row| row.id == target.id }
        raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless grant

        unless grant.active?
          raise Error.new("Cannot update a revoked Tax staff access grant", code: "grant_revoked", status: :unprocessable_content)
        end

        before_values = audit_snapshot(grant)
        updates = {}
        updates[:tax_role] = tax_role unless tax_role == :unset
        updates[:tax_user_id] = tax_user_id unless tax_user_id == :unset
        updates[:metadata] = normalized_metadata(metadata) unless metadata == :unset

        grant.update!(updates) if updates.any?

        record_audit!(
          action: "tax_staff_access_grants#updated",
          grant: grant,
          target_user: target_user,
          before_values: before_values,
          after_values: audit_snapshot(grant)
        )

        grant
      end
    end

    def revoke!(grant_id:, organization_id:, reason: nil)
      target = TaxStaffAccessGrant.find_by(id: grant_id)
      raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless target

      if target.organization_id != organization_id.to_i
        raise Error.new("Grant does not belong to the selected organization", code: "cross_organization_forbidden", status: :forbidden)
      end

      with_canonical_locks(organization_id: target.organization_id, user_id: target.user_id) do |_organization, target_user, existing_grants|
        grant = existing_grants.find { |row| row.id == target.id }
        raise ActiveRecord::RecordNotFound, "Tax staff access grant not found" unless grant

        unless grant.active?
          raise Error.new("Tax staff access grant is already revoked", code: "grant_already_revoked", status: :unprocessable_content)
        end

        before_values = audit_snapshot(grant)
        grant.update!(
          status: "revoked",
          revoked_by: @actor,
          revoked_at: ApplicationRecord.database_now,
          revocation_reason: reason.to_s.strip.presence
        )

        record_audit!(
          action: "tax_staff_access_grants#revoked",
          grant: grant,
          target_user: target_user,
          before_values: before_values,
          after_values: audit_snapshot(grant)
        )

        grant
      end
    end

    private

    # Canonical lock order: Organization -> User -> TaxStaffAccessGrant.
    def with_canonical_locks(organization_id:, user_id:)
      ActiveRecord::Base.transaction do
        organization = Organization.lock.find(organization_id)
        unless @actor.super_admin? || @actor.organization_id == organization.id
          raise Error.new("You do not have access to this organization", code: "organization_forbidden", status: :forbidden)
        end

        target_user = User.lock.find(user_id)
        if target_user.organization_id != organization.id
          raise Error.new(
            "User does not belong to the target organization",
            code: "cross_organization_user",
            status: :unprocessable_content
          )
        end

        existing_grants = TaxStaffAccessGrant
          .where(organization_id: organization.id, user_id: target_user.id)
          .order(:id)
          .lock
          .to_a

        yield organization, target_user, existing_grants
      end
    end

    def normalized_metadata(value)
      value.is_a?(Hash) ? value.deep_stringify_keys : {}
    end

    def audit_snapshot(grant)
      {
        "organization_id" => grant.organization_id,
        "user_id" => grant.user_id,
        "tax_role" => grant.tax_role,
        "tax_user_id" => grant.tax_user_id,
        "status" => grant.status,
        "granted_by_id" => grant.granted_by_id,
        "granted_at" => grant.granted_at&.iso8601,
        "revoked_by_id" => grant.revoked_by_id,
        "revoked_at" => grant.revoked_at&.iso8601,
        "revocation_reason" => grant.revocation_reason
      }
    end

    def record_audit!(action:, grant:, target_user:, before_values:, after_values:)
      AuditLog.record!(
        user: @actor,
        organization_id: grant.organization_id,
        company_id: nil,
        action: action,
        record_type: "tax_staff_access_grants",
        record_id: grant.id,
        subject_name: target_user.name,
        metadata: {
          "before_values" => before_values,
          "after_values" => after_values
        },
        event_category: "security"
      )
    end
  end
end
