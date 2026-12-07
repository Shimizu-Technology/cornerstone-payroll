# frozen_string_literal: true

module OrganizationConfigDefaults
  # Saves an organization's (firm's) configuration defaults from an effective
  # date onward. A save replaces the timeline from that date: non-superseded
  # versions starting on or after it are superseded, the version before it
  # ends the day before (staying unsuperseded, so committed periods still
  # resolve it), and the new version runs open-ended. Several saves on one day
  # each supersede the last.
  #
  # Lock order (canonical, OrganizationLock):
  #   Organization (FOR NO KEY UPDATE)
  #   -> this organization's non-superseded defaults (FOR UPDATE)
  #   -> inheriting Companies (FOR SHARE, by id)   } only when a pay-calculation
  #   -> their PayPeriods ending on or after the   } default changes
  #      effective date (FOR SHARE, by id)         }
  # Payroll commit, corrective paychecks, exact-line corrections and demo
  # seeding take the Organization FOR SHARE first (ModuleSwitch.with_open_locks),
  # which conflicts with FOR NO KEY UPDATE, so a save and those writers queue
  # behind each other instead of deadlocking.
  #
  # A pay-calculation default (tips, the overtime pair) is refused when a
  # company inheriting it on a pay period's end date has that period
  # calculated, approved, committed, retired, or as a training baseline, and
  # the value it resolves there would change. The refusal names the company
  # and the earliest date that would be safe. Draft periods simply take the
  # new value.
  class UpdateService
    class Error < StandardError; end
    class Invalid < Error; end
    class Forbidden < Error; end
    class Conflict < Error; end

    class Blocked < Invalid
      attr_reader :company, :pay_period, :earliest_safe_effective_on

      def initialize(company:, pay_period:, earliest_safe_effective_on:)
        @company = company
        @pay_period = pay_period
        @earliest_safe_effective_on = earliest_safe_effective_on
        super(
          "#{company.name} has a #{pay_period.training_baseline? ? 'training baseline' : pay_period.status.humanize(capitalize: false)} pay period " \
          "ending #{pay_period.end_date.iso8601} that inherits this setting. Choose an effective date on or after " \
          "#{earliest_safe_effective_on.iso8601}."
        )
      end

      def as_json(*)
        {
          error: message, code: "pay_period_immutable", blocking_company_id: company.id, blocking_company_name: company.name,
          blocking_pay_period_id: pay_period.id, earliest_safe_effective_on: earliest_safe_effective_on.iso8601
        }
      end
    end

    AUDIT_ACTION = "organization_config_default.update"
    IMMUTABLE_STATUSES = %w[calculated approved committed retired_history].freeze

    def initialize(organization:, actor:, effective_on:, options:, reason:, expected_version:)
      @organization = organization
      @actor = actor
      @effective_on = effective_on
      @options = options
      @reason = reason
      @expected_version = expected_version
    end

    def call
      Current.prevent_view_as_side_effects!
      validate_request!
      raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(@organization)

      OrganizationConfigDefault.transaction do
        organization = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        # A role change or deactivation committed while this waited counts.
        @actor = User.uncached { User.find_by(id: @actor&.id) }
        raise Forbidden, StaffRolePolicy.error_message(:manage_organization_modules) unless allowed?(organization)

        rows = organization.organization_config_defaults.current.order(:id).lock.to_a
        latest_version = OrganizationConfigDefault.where(organization_id: organization.id).maximum(:version)
        unless @expected_version == latest_version
          raise Conflict, "The firm defaults changed. Reload them before saving."
        end

        before = rows.find { |row| row.effective_on <= @effective_on && (row.ends_on.nil? || row.ends_on >= @effective_on) }
        if before&.options == @options && rows.none? { |row| row.effective_on > @effective_on }
          raise Invalid, "Change at least one firm default before saving."
        end

        check_inheriting_companies!(organization, rows) if pay_calc_change?(rows)
        write!(organization, rows, before, latest_version)
      end
    end

    private

    def validate_request!
      unless @effective_on.is_a?(String) && @effective_on.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise Invalid, "Enter an effective date in YYYY-MM-DD format."
      end
      @effective_on = Date.iso8601(@effective_on)
      if @effective_on < PayrollBusinessClock.today
        raise Invalid, "Firm defaults start today (#{PayrollBusinessClock.today.iso8601}) or later."
      end
      reason = @reason.is_a?(String) ? @reason.strip : ""
      raise Invalid, "Enter a reason for the change (up to 500 characters)." unless reason.length.between?(1, 500)
      @reason = reason
      unless @expected_version.nil? || (@expected_version.is_a?(Integer) && @expected_version.positive?)
        raise Invalid, "Provide the current firm defaults version."
      end

      errors = PlatformConfigCatalog.validation_errors(@options)
      raise Invalid, errors.to_sentence if errors.any?

      @options = @options.stringify_keys
    rescue Date::Error
      raise Invalid, "Enter a valid effective date."
    end

    def allowed?(organization)
      @actor.present? && organization.present? && StaffRolePolicy.allowed?(@actor, :manage_organization_modules) &&
        @actor.payroll_access_allowed? && (@actor.super_admin? || @actor.organization_id == organization.id)
    end

    # Whether any date from the effective date onward would resolve a
    # different organization-level pay-calculation value. The per-period check
    # below decides; this only skips the company and period locks when no
    # pay-calculation default moves.
    def pay_calc_change?(rows)
      proposed = @options.slice(*PlatformConfigCatalog::PAY_CALC_KEYS)
      overlapping = rows.select { |row| row.ends_on.nil? || row.ends_on >= @effective_on }.sort_by(&:effective_on)
      return true if overlapping.any? { |row| row.options.slice(*PlatformConfigCatalog::PAY_CALC_KEYS) != proposed }

      proposed.any? && !continuous_from_effective_on?(overlapping)
    end

    def continuous_from_effective_on?(rows)
      uncovered = @effective_on
      rows.each do |row|
        return false if row.effective_on > uncovered
        return true if row.ends_on.nil?

        uncovered = [ uncovered, row.ends_on + 1 ].max
      end
      false
    end

    def check_inheriting_companies!(organization, rows)
      company_ids = ClientOperatingProfile.where(company_id: organization.companies.select(:id), legacy_pinned: false)
        .where("ends_on IS NULL OR ends_on >= ?", @effective_on).distinct.pluck(:company_id)
      return if company_ids.empty?

      companies = Company.where(id: company_ids).order(:id).lock("FOR SHARE").to_a.index_by(&:id)
      periods = PayPeriod.where(company_id: company_ids, end_date: @effective_on..).order(:id).lock("FOR SHARE").to_a
      profiles = ClientOperatingProfile.where(company_id: company_ids).order(:effective_on, :version).to_a.group_by(&:company_id)
      proposed = OrganizationConfigDefault.new(organization: organization, options: @options)

      check_overtime_pair!(companies, profiles, proposed)

      blocking = periods.filter_map do |period|
        next unless immutable?(period)

        profile = active_profile(profiles.fetch(period.company_id, []), period.end_date)
        next unless profile && resolution_changes?(companies.fetch(period.company_id), profile, period.end_date, rows, proposed)

        period
      end
      return if blocking.empty?

      latest = blocking.max_by { |period| [ period.end_date, period.id ] }
      raise Blocked.new(company: companies.fetch(latest.company_id), pay_period: latest,
        earliest_safe_effective_on: latest.end_date + 1)
    end

    def immutable?(period)
      period.status.in?(IMMUTABLE_STATUSES) || period.training_baseline?
    end

    def active_profile(profiles, date)
      profiles.reverse.find { |profile| profile.effective_on <= date && (profile.ends_on.nil? || profile.ends_on >= date) }
    end

    # Evaluated on the profile version in effect on the period's end date, so
    # a version scheduled to start inheriting later counts from its start.
    def resolution_changes?(company, profile, date, rows, proposed)
      current = rows.find { |row| row.effective_on <= date && (row.ends_on.nil? || row.ends_on >= date) }
      PlatformConfigCatalog::PAY_CALC_KEYS.any? do |key|
        before = PlatformConfigResolver.new(company: company, profile: profile, as_of: date, organization_default: current)
        next false unless before.inherits?(key)

        after = PlatformConfigResolver.new(company: company, profile: profile, as_of: date, organization_default: proposed)
        # The layer counts too: a workbook version with no overtime layer
        # keeps its schedule (EffectiveSettings), so a firm value equal to the
        # platform default still changes what payroll resolves.
        before.inherited(key) != after.inherited(key)
      end
    end

    # 29 CFR 778.104: every inheriting company's resulting overtime pair, on
    # its current and scheduled versions, must stay compatible.
    def check_overtime_pair!(companies, profiles, proposed)
      profiles.each do |company_id, versions|
        versions.each do |profile|
          next unless profile.ends_on.nil? || profile.ends_on >= @effective_on

          date = [ profile.effective_on, @effective_on ].max
          resolver = PlatformConfigResolver.new(company: companies.fetch(company_id), profile: profile, as_of: date,
            organization_default: proposed)
          next unless resolver.inherits?("overtime.mode")

          pair = PlatformConfigCatalog::OVERTIME_PAIR.map { |key| resolver.resolve(key).value }
          next unless PlatformConfigCatalog.incompatible_pair?(*pair)

          raise Invalid, "#{companies.fetch(company_id).name}: #{PlatformConfigCatalog::PAIR_ERROR}"
        end
      end
    end

    def write!(organization, rows, before, latest_version)
      now = Time.current
      superseded = rows.select { |row| row.effective_on >= @effective_on }
      superseded.each { |row| row.update!(superseded_at: now) }
      closed = rows.find { |row| row.effective_on < @effective_on && (row.ends_on.nil? || row.ends_on >= @effective_on) }
      closed&.update!(ends_on: @effective_on - 1)

      default = organization.organization_config_defaults.create!(
        effective_on: @effective_on, ends_on: nil, version: latest_version.to_i + 1, options: @options,
        changed_by: @actor, reason: @reason
      )
      AuditLog.record!(
        user: @actor, organization_id: organization.id, company_id: nil,
        action: AUDIT_ACTION, record_type: default.class.name, record_id: default.id,
        subject_name: organization.name, event_category: "configuration",
        metadata: {
          version: default.version, effective_on: @effective_on.iso8601, reason: @reason,
          before_options: before&.options || {}, after_options: @options,
          superseded_versions: superseded.map(&:version), closed_version: closed&.version
        }
      )
      default
    end
  end
end
