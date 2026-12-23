# frozen_string_literal: true

module Timekeeping
  # A company's scheduled clocking rules and hours alert thresholds (p3.02,
  # #875, AIRE parity with early_clock_in_buffer_minutes,
  # schedule_required_for_clock_in and the daily and weekly hours review
  # alerts).
  #
  # Every rule is off until someone saves it, so a company without a row
  # clocks exactly as before:
  # - Early clock-in window: blank means each scheduled shift's own window.
  #   A number replaces every shift's window, for opening clock-in and for
  #   on-time grace after the start.
  # - Required schedule: off lets an unscheduled clock-in through for review.
  #   On refuses it, except for a worker with Flexible hours; a reviewer can
  #   still clock the worker in from Team (staff-assisted, with a reason).
  # - Daily and weekly hours alerts: blank means no alert. An alert is
  #   informational. It never changes pay or overtime.
  #
  # The kiosk follows the scheduled clocking rules once either is set.
  # A demo company has all of this with Phone clock. A real company has it
  # only once an admin turns on timekeeping.clock_rules for it (opted_in?);
  # until then, even with Phone clock and cutoff notices open, no rule is
  # enforced and no alert, category switch or review batch is shown, whatever
  # rows exist.
  module ClockRules
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY

    Error = Timekeeping::PhoneClock::Error
    ValidationError = Timekeeping::PhoneClock::ValidationError
    ConflictError = Timekeeping::PhoneClock::ConflictError

    Value = Data.define(:early_clock_in_minutes, :schedule_required, :daily_alert_minutes, :weekly_alert_minutes,
      :auto_approve_ordinary_shifts, :auto_approve_max_minutes, :auto_approve_clock_out_grace_minutes,
      :lock_version, :persisted, :updated_at, :updated_by_name) do
      def scheduled_rules_on?
        !early_clock_in_minutes.nil? || schedule_required
      end

      def hours_alerts_on?
        !daily_alert_minutes.nil? || !weekly_alert_minutes.nil?
      end

      def auto_approval_on?
        auto_approve_ordinary_shifts == true && auto_approve_max_minutes.is_a?(Integer) && auto_approve_max_minutes.positive?
      end

      # Minutes either side of a scheduled end that still count as on time
      # for auto-approval. Blank is 0: only the exact scheduled end.
      def clock_out_grace_minutes
        auto_approve_clock_out_grace_minutes.to_i.clamp(0, TimekeepingClockRule::MAX_CLOCK_OUT_GRACE_MINUTES)
      end
    end

    DEFAULT = Value.new(
      early_clock_in_minutes: nil, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
      auto_approve_ordinary_shifts: false, auto_approve_max_minutes: nil, auto_approve_clock_out_grace_minutes: nil,
      lock_version: 0, persisted: false, updated_at: nil, updated_by_name: nil
    )

    module_function

    OPT_IN_KEY = ModuleSwitch::CLOCK_RULES_KEY

    # Gate (#875, AP-1): an opted-in company (opted_in?) with the phone clock
    # switch open.
    def available?(company)
      opted_in?(company) && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    # A live demo company (demo_gate?), or an active real company running
    # live payroll, not a practice copy, with timekeeping.clock_rules on. A
    # real company with only Phone clock (or Phone clock and cutoff notices)
    # on gets none of it. activations: the company's
    # ModuleSwitch.open_activations when the caller already read them.
    def opted_in?(company, activations: nil)
      return false unless company.is_a?(Company)
      return true if demo_gate?(company)
      return false if company.demo?
      return false unless company.active? && company.operating? && !company.practice_copy?

      activations ? ModuleSwitch.on_among?(company, OPT_IN_KEY, activations) : ModuleSwitch.on?(company, OPT_IN_KEY)
    end

    # Under the caller's transaction and Company lock: a real company also
    # holds its open timekeeping.clock_rules activation FOR SHARE until the
    # transaction ends (after the phone clock activation, parent before
    # child, as ModuleSwitch.with_open_family does), so a switch-off waits
    # for the write and the write never lands after it. Raises
    # ModuleSwitch::Off when the company isn't opted in.
    def hold_opt_in!(locked_company)
      raise ModuleSwitch::Off, "Clock rules are off for this company" unless hold_opt_in?(locked_company)
    end

    # The same lock, answering false instead of raising, for paths (like
    # auto-approval at clock-out) that skip quietly when the gate is closed.
    def hold_opt_in?(locked_company)
      return false unless opted_in?(locked_company)
      return true if demo_gate?(locked_company)

      held = false
      ModuleSwitch.with_open_or_skip(locked_company, OPT_IN_KEY) { held = true }
      held
    end

    # The demo half of opted_in?.
    # A legacy demo that runs as a migration rehearsal stays on the default rules and legacy bulk review.
    def demo_gate?(company)
      company.is_a?(Company) && company.demo? && company.payroll_environment == "live" &&
        company.active? && company.operating? && !company.practice_copy?
    end

    # The rules in force. Off (DEFAULT) wherever the feature isn't available,
    # so a saved row never changes how a real company clocks.
    def for(company)
      return DEFAULT unless available?(company)

      row = TimekeepingClockRule.includes(:updated_by_user).find_by(company_id: company.id)
      row ? value_of(row) : DEFAULT
    end

    def value_of(row)
      Value.new(
        early_clock_in_minutes: row.early_clock_in_minutes,
        schedule_required: row.schedule_required,
        daily_alert_minutes: row.daily_alert_minutes,
        weekly_alert_minutes: row.weekly_alert_minutes,
        auto_approve_ordinary_shifts: row.auto_approve_ordinary_shifts,
        auto_approve_max_minutes: row.auto_approve_max_minutes,
        auto_approve_clock_out_grace_minutes: row.auto_approve_clock_out_grace_minutes,
        lock_version: row.lock_version,
        persisted: true,
        updated_at: row.updated_at,
        updated_by_name: row.updated_by_user && (row.updated_by_user.name.presence || row.updated_by_user.email)
      )
    end

    def payload(value)
      {
        "early_clock_in_minutes" => value.early_clock_in_minutes,
        "schedule_required" => value.schedule_required,
        "daily_alert_minutes" => value.daily_alert_minutes,
        "weekly_alert_minutes" => value.weekly_alert_minutes,
        "auto_approve_ordinary_shifts" => value.auto_approve_ordinary_shifts,
        "auto_approve_max_minutes" => value.auto_approve_max_minutes,
        "auto_approve_clock_out_grace_minutes" => value.auto_approve_clock_out_grace_minutes,
        "lock_version" => value.lock_version,
        "saved" => value.persisted,
        "updated_at" => value.updated_at&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.iso8601,
        "updated_by_name" => value.updated_by_name,
        "limits" => {
          "max_early_clock_in_minutes" => TimekeepingClockRule::MAX_EARLY_MINUTES,
          "max_daily_alert_minutes" => TimekeepingClockRule::MAX_DAILY_ALERT_MINUTES,
          "max_weekly_alert_minutes" => TimekeepingClockRule::MAX_WEEKLY_ALERT_MINUTES,
          "max_auto_approve_minutes" => TimekeepingClockRule::MAX_AUTO_APPROVE_MINUTES,
          "default_auto_approve_minutes" => TimekeepingClockRule::DEFAULT_AUTO_APPROVE_MINUTES,
          "max_clock_out_grace_minutes" => TimekeepingClockRule::MAX_CLOCK_OUT_GRACE_MINUTES
        }
      }
    end

    # What a worker's clock screen needs: never who changed the rules.
    def worker_payload(value)
      {
        "early_clock_in_minutes" => value.early_clock_in_minutes,
        "schedule_required" => value.schedule_required
      }
    end

    def show_payload(company:)
      require_phone_clock!(company)
      payload(self.for(company))
    end

    # Saves clock rules at once. `expected_lock_version` is the version the
    # editor loaded (0 before the first save), so two people editing at the
    # same time can't silently overwrite each other. `authorize` re-checks the
    # caller's write access on the locked company and returns the fresh actor.
    def update!(company:, actor:, params:, authorize: ->(_locked_company) { actor })
      early = parse_minutes(params, "early_clock_in_minutes", min: 0, max: TimekeepingClockRule::MAX_EARLY_MINUTES,
        message: "Enter an early clock-in window from 0 to #{TimekeepingClockRule::MAX_EARLY_MINUTES} minutes, or leave it blank.")
      required = parse_boolean(params, "schedule_required", message: "Choose whether a scheduled shift is required to clock in.")
      daily = parse_minutes(params, "daily_alert_minutes", min: 1, max: TimekeepingClockRule::MAX_DAILY_ALERT_MINUTES,
        message: "Enter a daily hours alert above 0 and up to 24 hours, or leave it blank.")
      weekly = parse_minutes(params, "weekly_alert_minutes", min: 1, max: TimekeepingClockRule::MAX_WEEKLY_ALERT_MINUTES,
        message: "Enter a weekly hours alert above 0 and up to 168 hours, or leave it blank.")
      auto_approve_provided = params.key?("auto_approve_ordinary_shifts")
      auto_max_provided = params.key?("auto_approve_max_minutes")
      parsed_auto_approve = if auto_approve_provided
        parse_boolean(params, "auto_approve_ordinary_shifts", message: "Choose whether ordinary shifts are approved automatically.")
      end
      parsed_auto_max = if auto_max_provided
        parse_minutes(params, "auto_approve_max_minutes", min: 1, max: TimekeepingClockRule::MAX_AUTO_APPROVE_MINUTES,
          message: "Enter a maximum shift length above 0 and up to 24 hours.")
      end
      grace_provided = params.key?("auto_approve_clock_out_grace_minutes")
      parsed_grace = if grace_provided
        parse_minutes(params, "auto_approve_clock_out_grace_minutes", min: 0, max: TimekeepingClockRule::MAX_CLOCK_OUT_GRACE_MINUTES,
          message: "Enter a clock-out grace from 0 to #{TimekeepingClockRule::MAX_CLOCK_OUT_GRACE_MINUTES} minutes, or leave it blank.")
      end
      expected = parse_lock_version(params)

      TimekeepingClockRule.transaction do
        CompanyFeatures.without_cache do
          locked_company = Timekeeping::TimeOnly.lock_company!(company)
          require_phone_clock!(locked_company)
          # Phone clock FOR SHARE, then (for a real company) clock rules:
          # parent before child, as ModuleSwitch.with_open_family does.
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            hold_opt_in!(locked_company)
            fresh_actor = authorize.call(locked_company)

            existing = TimekeepingClockRule.find_by(company_id: locked_company.id)
            auto_approve = auto_approve_provided ? parsed_auto_approve : (existing&.auto_approve_ordinary_shifts || DEFAULT.auto_approve_ordinary_shifts)
            auto_max = auto_max_provided ? parsed_auto_max : existing&.auto_approve_max_minutes
            # Left out, the grace keeps its saved value, so an older screen never resets it.
            grace = grace_provided ? parsed_grace : existing&.auto_approve_clock_out_grace_minutes
            if auto_approve && auto_max.nil?
              raise ValidationError.new(
                "invalid_auto_approve_max_minutes",
                "Enter a maximum shift length above 0 and up to 24 hours when auto-approval is on."
              )
            end

            # Saving the defaults on a company that never saved anything changes
            # nothing, so it leaves no row behind.
            if expected.zero? && existing.nil? &&
                early == DEFAULT.early_clock_in_minutes && required == DEFAULT.schedule_required &&
                daily == DEFAULT.daily_alert_minutes && weekly == DEFAULT.weekly_alert_minutes &&
                auto_approve == DEFAULT.auto_approve_ordinary_shifts && auto_max == DEFAULT.auto_approve_max_minutes &&
                grace == DEFAULT.auto_approve_clock_out_grace_minutes
              next payload(DEFAULT)
            end

            row = lock_row!(locked_company)
            if row.lock_version != expected
              raise ConflictError.new("clock_rules_changed", "Someone else changed these rules. Reload to see their changes, then save again.",
                details: { "current_lock_version" => row.lock_version })
            end

            # Re-evaluate against the locked row in case another commit raced before lock_row!.
            auto_approve = auto_approve_provided ? parsed_auto_approve : row.auto_approve_ordinary_shifts
            auto_max = auto_max_provided ? parsed_auto_max : row.auto_approve_max_minutes
            grace = grace_provided ? parsed_grace : row.auto_approve_clock_out_grace_minutes
            if auto_approve && auto_max.nil?
              raise ValidationError.new(
                "invalid_auto_approve_max_minutes",
                "Enter a maximum shift length above 0 and up to 24 hours when auto-approval is on."
              )
            end

            before = snapshot(row)
            row.assign_attributes(
              early_clock_in_minutes: early,
              schedule_required: required,
              daily_alert_minutes: daily,
              weekly_alert_minutes: weekly,
              auto_approve_ordinary_shifts: auto_approve,
              auto_approve_max_minutes: auto_max,
              auto_approve_clock_out_grace_minutes: grace,
              updated_by_user: fresh_actor
            )
            after = snapshot(row)
            if before != after
              # lock_version is Rails' optimistic lock column, so save! bumps it.
              row.save!
              AuditLog.record!(
                user: fresh_actor,
                organization_id: locked_company.organization_id,
                company_id: locked_company.id,
                action: "timekeeping_clock_rules#update",
                record_type: "TimekeepingClockRule",
                record_id: row.id,
                metadata: { before: before, after: after, lock_version: row.lock_version }
              )
            end
            payload(value_of(row.reload))
          end
        end
      end
    end

    def require_phone_clock!(company)
      raise ModuleSwitch::Off, "Clock rules are off for this company" unless available?(company)
    end

    def lock_row!(company)
      now = Time.current
      TimekeepingClockRule.connection.exec_insert(
        <<~SQL.squish,
          INSERT INTO timekeeping_clock_rules (company_id, created_at, updated_at)
          VALUES ($1, $2, $3)
          ON CONFLICT (company_id) DO NOTHING
        SQL
        "EnsureTimekeepingClockRule",
        [
          ActiveRecord::Relation::QueryAttribute.new("company_id", company.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("created_at", now, ActiveRecord::Type::DateTime.new),
          ActiveRecord::Relation::QueryAttribute.new("updated_at", now, ActiveRecord::Type::DateTime.new)
        ]
      )
      TimekeepingClockRule.where(company_id: company.id).lock("FOR UPDATE").sole
    end

    def snapshot(row)
      {
        "early_clock_in_minutes" => row.early_clock_in_minutes,
        "schedule_required" => row.schedule_required,
        "daily_alert_minutes" => row.daily_alert_minutes,
        "weekly_alert_minutes" => row.weekly_alert_minutes,
        "auto_approve_ordinary_shifts" => row.auto_approve_ordinary_shifts,
        "auto_approve_max_minutes" => row.auto_approve_max_minutes,
        "auto_approve_clock_out_grace_minutes" => row.auto_approve_clock_out_grace_minutes
      }
    end

    def parse_minutes(params, key, min:, max:, message:)
      raise ValidationError.new("invalid_#{key}", message) unless params.key?(key)

      raw = params[key]
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      value = case raw
      when Integer then raw
      when String then raw.strip.match?(/\A\d{1,5}\z/) ? raw.strip.to_i : nil
      end
      raise ValidationError.new("invalid_#{key}", message) if value.nil? || value < min || value > max

      value
    end

    def parse_boolean(params, key, message: "Choose a valid option.")
      raw = params[key]
      return raw if [ true, false ].include?(raw)

      raise ValidationError.new("invalid_#{key}", message)
    end

    def parse_lock_version(params)
      raw = params["expected_lock_version"]
      return raw if raw.is_a?(Integer) && raw >= 0

      raise ValidationError.new("invalid_expected_lock_version", "Reload the clock rules and save again.")
    end
  end
end
