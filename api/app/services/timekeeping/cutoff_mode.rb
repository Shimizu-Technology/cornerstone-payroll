# frozen_string_literal: true

module Timekeeping
  # How a company uses the time cutoff (W-D): off, remind or lock. Organization
  # admins only (LockAuthority.can_administer?); a time-lock grant never covers
  # it. Separate from Timekeeping::PolicySettings.update!, which more staff can
  # use, though it shares that row and its version, so either editor's stale
  # save is a 409.
  #
  # "lock" does what "remind" does for now. Holding unapproved time out of a
  # pay run is not built yet, so the payload says so (lock_enforced: false).
  module CutoffMode
    MODES = TimekeepingPolicySetting::TIME_CUTOFF_MODES
    OFF = TimekeepingPolicySetting::TIME_CUTOFF_OFF
    REASON_MAX = 500
    LOCK_ENFORCED = false

    Error = PolicySettings::Error

    module_function

    def for(company)
      TimekeepingPolicySetting.where(company_id: company.id).pick(:time_cutoff_mode) || OFF
    end

    def on?(company)
      self.for(company) != OFF
    end

    def payload(company)
      row = TimekeepingPolicySetting.find_by(company_id: company.id)
      {
        mode: row&.time_cutoff_mode || OFF,
        modes: MODES,
        lock_enforced: LOCK_ENFORCED,
        version: row&.version || 1,
        # Notices also need the time clock on, so a mode can be chosen early.
        clock_on: ModuleSwitch.on?(company, Cutoff::PARENT_KEY)
      }
    end

    # Lock order: Organization -> Company -> User -> TimekeepingPolicySetting,
    # as PolicySettings.with_locked_row takes them. A cutoff change or reminder
    # in flight holds the settings row FOR SHARE, so turning the mode off waits
    # for it.
    def update!(company:, actor:, mode:, reason:, expected_version:)
      raise Error.new("invalid_cutoff_mode", "Choose off, remind or lock.") unless mode.is_a?(String) && MODES.include?(mode)

      clean_reason = reason.is_a?(String) ? reason.strip : ""
      raise Error.new("invalid_reason", "Enter a reason for the change.") if clean_reason.empty?
      raise Error.new("invalid_reason", "Keep the reason under #{REASON_MAX} characters.") if clean_reason.length > REASON_MAX

      expected = PolicySettings.parse_version!(expected_version)
      PolicySettings.with_locked_row(company, actor: nil, authorize: authorizer(actor)) do |locked_company, row, acting|
        PolicySettings.assert_version!(row, expected)
        before = row&.time_cutoff_mode || OFF
        next payload(locked_company) if before == mode

        row ||= TimekeepingPolicySetting.new(company: locked_company)
        row.assign_attributes(time_cutoff_mode: mode, updated_by_user: acting, version: expected + 1)
        PolicySettings.save_row!(row)
        AuditLog.record!(
          user: acting, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "timekeeping_cutoff#mode_changed", record_type: "TimekeepingPolicySetting", record_id: row.id,
          event_category: "configuration",
          metadata: { from: before, to: mode, reason: clean_reason, version_from: expected, version_to: row.version }
        )
        payload(locked_company)
      end
    end

    def authorizer(actor)
      lambda do |locked_company|
        acting = User.lock("FOR SHARE").find_by(id: actor&.id)
        next acting if LockAuthority.can_administer?(user: acting, company: locked_company)

        raise Error.new("cutoff_mode_forbidden", "Only organization admins can change how this company uses the time cutoff.", status: :forbidden)
      end
    end
  end
end
