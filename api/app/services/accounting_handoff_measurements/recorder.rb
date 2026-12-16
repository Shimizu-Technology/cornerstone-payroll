# frozen_string_literal: true

module AccountingHandoffMeasurements
  # Logs and removes re-keying sessions. Every write takes the canonical chain
  # (Organization FOR KEY SHARE -> Company -> open payroll.register_import
  # activation FOR SHARE) and re-checks the actor's access to the company
  # inside it, so a concurrent switch-off, access change or company move can't
  # slip a write through.
  class Recorder
    class Error < StandardError; end
    class NotFound < Error; end
    class AccessChanged < Error; end

    class SwitchOff < Error
      def initialize(message = "Register import across tax years is turned off for this client. " \
        "Logged sessions stay visible, but new sessions can't be logged until it is turned back on.")
        super
      end
    end

    ID_PATTERN = /\A[1-9]\d{0,18}\z/
    MAX_BIGINT = (2**63) - 1

    def self.write_access_allowed?(actor:, company:)
      return false unless actor && company

      ApplicationRecord.uncached do
        actor.active? && actor.payroll_access_allowed? && actor.practice_company_id.nil? &&
          !company.practice_copy? && !company.legacy_demo? &&
          company.active? && company.organization&.active? &&
          company.organization_id == actor.organization_id &&
          StaffRolePolicy.allowed?(actor, :manage_filing_review, company: company) &&
          CompanyStaffAccess.active_staff_for_company?(user_id: actor.id, company: company, capability: :manage_filing_review)
      end
    end

    # A positive bigint id from a scalar param, or nil. Arrays, hashes and
    # ids above the bigint range never reach a query.
    def self.parse_id(raw)
      return nil unless raw.is_a?(String) || raw.is_a?(Integer)

      id = raw.to_s.match?(ID_PATTERN) ? raw.to_s.to_i : nil
      id if id && id <= MAX_BIGINT
    end

    def initialize(actor:, expected_organization_id:, ip_address: nil, user_agent: nil)
      @actor = actor
      @expected_organization_id = expected_organization_id
      @ip_address = ip_address
      @user_agent = user_agent
    end

    def create!(company:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      pay_period_id = parse_optional_pay_period_id!(attrs[:pay_period_id])

      with_write_locks(company) do |locked_company, locked_actor|
        pay_period = nil
        if pay_period_id
          # A run from another client reads as missing, never as a mismatch.
          pay_period = PayPeriod.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: pay_period_id)
          raise NotFound, "Pay period not found" unless pay_period
        end

        measurement = AccountingHandoffMeasurement.create!(
          company: locked_company,
          pay_period: pay_period,
          target_system: attrs[:target_system],
          minutes_spent: attrs[:minutes_spent],
          error_count: attrs[:error_count].presence || 0,
          error_notes: attrs[:error_notes],
          recorded_by: locked_actor,
          recorded_at: Time.current
        )
        audit!(measurement, locked_company, locked_actor, "accounting_handoff_measurements#create")
        measurement
      end
    end

    def destroy!(company:, measurement_id:)
      with_write_locks(company) do |locked_company, locked_actor|
        measurement = AccountingHandoffMeasurement.where(company_id: locked_company.id).lock.find_by(id: measurement_id)
        raise NotFound, "Logged session not found" unless measurement

        measurement.destroy!
        audit!(measurement, locked_company, locked_actor, "accounting_handoff_measurements#destroy")
        measurement
      end
    end

    private

    def with_write_locks(company)
      ModuleSwitch.with_open_locks(
        company,
        [ AccountingHandoffMeasurement::SWITCH_KEY ],
        expected_organization_id: @expected_organization_id,
        company_lock: "FOR NO KEY UPDATE"
      ) do |locked|
        locked_company = locked.fetch(:company)
        locked_actor = ApplicationRecord.uncached { User.includes(:organization).lock("FOR SHARE").find_by(id: @actor&.id) }
        raise AccessChanged unless self.class.write_access_allowed?(actor: locked_actor, company: locked_company)
        raise SwitchOff unless locked.fetch(:activations).key?(AccountingHandoffMeasurement::SWITCH_KEY)

        yield locked_company, locked_actor
      end
    end

    def parse_optional_pay_period_id!(raw)
      return nil if raw.nil? || raw == ""

      self.class.parse_id(raw) || raise(NotFound, "Pay period not found")
    end

    def audit!(measurement, company, actor, action)
      AuditLog.record!(
        user: actor,
        company_id: company.id,
        organization_id: company.organization_id,
        action: action,
        record_type: "accounting_handoff_measurements",
        record_id: measurement.id,
        subject_name: company.name,
        metadata: {
          pay_period_id: measurement.pay_period_id,
          target_system: measurement.target_system,
          minutes_spent: measurement.minutes_spent,
          error_count: measurement.error_count
        },
        ip_address: @ip_address,
        user_agent: @user_agent
      )
    end
  end
end
