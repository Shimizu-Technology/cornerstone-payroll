# frozen_string_literal: true

module PlatformEntitlements
  # The shared internal writer for an organization's or company's entitlement
  # row, used by organization and company creation, demo setup and company
  # transfer. Never an API entry point: callers authorize the actor first.
  #
  # Every write takes effect on Guam today. It closes the current row (same
  # day: superseded_at only; prior day: ends_on yesterday and superseded_at),
  # inserts the next version, and appends one audit entry. Practice copies are
  # refused. Organization writes always run under a system tenant scope; the
  # organization row is locked FOR NO KEY UPDATE, and a company write locks
  # Organization FOR SHARE, then Company FOR UPDATE.
  class InitialAssigner
    include Locking

    class Error < StandardError; end
    class PracticeCopyRefused < Error; end

    SYSTEM_REASON = "Assign platform entitlements"

    def initialize(actor:, reason:)
      @actor = actor
      @reason = reason.to_s.strip
    end

    def assign_organization!(organization:, enforcement_mode:, enabled_module_keys: [], limits: {}, seasonal_seats_active_until: nil)
      in_scope do
        ApplicationRecord.transaction do
          locked = lock_organization(organization.id, mode: :for_no_key_update)
          limits = (limits || {}).to_h.stringify_keys
          limits["client_limit"] = locked.client_limit unless limits.key?("client_limit")
          previous = OrganizationEntitlement.current.lock.find_by(organization_id: locked.id)
          today = PayrollBusinessClock.today
          record = OrganizationEntitlement.new(
            organization: locked, enforcement_mode: enforcement_mode, enabled_module_keys: Array(enabled_module_keys).map(&:to_s),
            limits: limits, seasonal_seats_active_until: seasonal_seats_active_until,
            **version_attributes(OrganizationEntitlement.where(organization_id: locked.id), today: today)
          )
          record.validate!
          close!(previous, today: today)
          record.save!
          locked.update!(client_limit: record.limits["client_limit"]) if locked.client_limit != record.limits["client_limit"]
          audit!(record, previous, organization_id: locked.id, company_id: nil)
          record
        end
      end
    end

    def assign_company!(company:, plan_key:, enforcement_mode:, addon_module_keys: [], payer_type: "firm", limits: {})
      raise PracticeCopyRefused, CompanyEntitlement::PRACTICE_COPY_ERROR if company.practice_copy?

      in_scope(company_id: company.id) do
        ApplicationRecord.transaction do
          organization = lock_organization(company.organization_id, mode: :for_share)
          locked = Company.lock("FOR UPDATE").find(company.id)
          raise Error, "Company moved to another organization; try again" unless locked.organization_id == organization.id
          raise PracticeCopyRefused, CompanyEntitlement::PRACTICE_COPY_ERROR if locked.practice_copy?

          previous = CompanyEntitlement.current.lock.find_by(company_id: locked.id)
          today = PayrollBusinessClock.today
          record = CompanyEntitlement.new(
            company: locked, organization: organization, plan_key: plan_key, enforcement_mode: enforcement_mode,
            addon_module_keys: Array(addon_module_keys).map(&:to_s), payer_type: payer_type, limits: (limits || {}).to_h.stringify_keys,
            **version_attributes(CompanyEntitlement.where(company_id: locked.id), today: today)
          )
          record.validate!
          close!(previous, today: today)
          record.save!
          audit!(record, previous, organization_id: organization.id, company_id: locked.id)
          record
        end
      end
    end

    private

    attr_reader :actor, :reason

    def version_attributes(history, today:)
      {
        effective_on: today, ends_on: nil, superseded_at: nil, version: history.maximum(:version).to_i + 1,
        changed_by: (actor if actor.is_a?(User)), reason: reason
      }
    end

    def close!(previous, today:)
      return unless previous

      attributes = { superseded_at: Time.current }
      attributes[:ends_on] = today - 1.day if previous.effective_on < today
      previous.update!(attributes)
    end

    def audit!(record, previous, organization_id:, company_id:)
      table = record.class.table_name
      AuditLog.record!(
        **(actor.is_a?(User) ? { user: actor } : { actor: actor }),
        organization_id: organization_id, company_id: company_id,
        action: "#{table}#assigned", record_type: record.class.name, record_id: record.id,
        event_category: "configuration",
        metadata: { version: record.version, previous_version: previous&.version, reason: reason,
                    before: previous && snapshot(previous), after: snapshot(record) }
      )
    end

    def snapshot(record)
      record.attributes.slice(
        "effective_on", "enforcement_mode", "enabled_module_keys", "limits", "seasonal_seats_active_until",
        "plan_key", "addon_module_keys", "payer_type"
      ).transform_values { |value| value.respond_to?(:iso8601) ? value.iso8601 : value }
    end

    def in_scope(company_id: nil, &block)
      if company_id
        return yield if TenantScope.current&.mode == "system"

        TenantScope.with_company(company_id, &block)
      else
        TenantScope.as_system(reason: SYSTEM_REASON, &block)
      end
    end
  end
end
