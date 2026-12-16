# frozen_string_literal: true

module TimeTracking
  class SourceConfigurationService
    def initialize(company_id:, actor:, source: nil)
      @company_id = company_id
      @actor = actor
      @source = source || TimeTrackingSource.new(company_id: company_id)
    end

    def save!(attributes)
      source_attributes = attributes.to_h.symbolize_keys
      delegation_token = source_attributes.delete(:delegation_token).to_s.strip.presence

      TimeTrackingSource.transaction do
        source.assign_attributes(source_attributes)
        if activating?
          # Same lock order as ModuleSwitch.turn_on! (Organization -> Company -> the
          # Phone clock advisory lock), so a source can't be connected while Phone
          # clock is being turned on, and the other way around.
          ModuleSwitch.with_phone_clock_family_lock(Company.find(company_id)) { persist! }
        else
          persist!
        end
        save_delegation!(delegation_token) if delegation_token
      end

      source
    end

    def save_delegation!(token)
      normalized_token = token.to_s.strip
      source.errors.add(:base, "Delegation token is required") if normalized_token.blank?
      unless source.supports?(:account_linking)
        source.errors.add(:base, "This source does not support delegated payroll access")
      end
      raise ActiveRecord::RecordInvalid, source if source.errors.any?

      TimeTrackingDelegation.transaction do
        source.lock!
        delegation = TimeTrackingDelegation.find_or_initialize_by(
          company_id: company_id,
          time_tracking_source: source,
          user: actor
        )
        delegation.token = normalized_token
        delegation.save!
        record_delegation_audit!("time_tracking_delegation#saved")
        delegation
      end
    end

    def remove_delegation!
      delegation = source.delegation_for(actor)
      return unless delegation

      TimeTrackingDelegation.transaction do
        delegation.destroy!
        record_delegation_audit!("time_tracking_delegation#removed")
      end
    end

    private

    attr_reader :company_id, :actor, :source

    def activating?
      source.active? && (source.new_record? || source.active_changed?)
    end

    def persist!
      deactivate_other_sources! if source.active?
      source.save!
    end

    def deactivate_other_sources!
      scope = TimeTrackingSource.where(company_id: company_id, active: true)
      scope = scope.where.not(id: source.id) if source.persisted?
      scope.update_all(active: false, updated_at: Time.current)
    end

    def record_delegation_audit!(action)
      AuditLog.record!(
        user: actor,
        company_id: company_id,
        action: action,
        record_type: "TimeTrackingSource",
        record_id: source.id,
        subject_name: source.name,
        event_category: "security",
        metadata: { source_type: source.source_type }
      )
    end
  end
end
