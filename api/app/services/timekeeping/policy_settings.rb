# frozen_string_literal: true

module Timekeeping
  # A company's timekeeping policy (p1.08 B5, defaults-policy-research-memo
  # 3). A company without a row reads the researched defaults, and reading
  # never writes one. The meal minimum is captured at break start. Other rules
  # read the setting at the break end or clock-out they
  # are evaluating and record the threshold they used, so a later change never
  # rewrites history (memo 3.4).
  module PolicySettings
    # Revision 7 (W-B): lunch is the only break offered by default; the
    # after-lunch "I did no work" question is off by default (opt-in per
    # company), so a lunch that meets its minimum counts as unpaid by company
    # policy; and the worker can report "I worked during lunch" (phone and
    # kiosk) for a supervisor to mark the lunch paid (29 CFR 785.19). Revision
    # 6 (complete relief from duty wording) and earlier approvals need
    # re-approval.
    KIOSK_WORDING_REVISION = "revision-7"
    # Real companies can't turn on the kiosk or phone clock until a staff
    # member records the client's wording confirmation (memo 5.2, 6).
    KIOSK_WORDING_APPROVAL_BLOCKER =
      "Record the client's approval of the time clock rules and worker wording in Timekeeping policy before turning on Phone clock."

    BREAK_FIELDS = %w[rest_break_minutes minimum_unpaid_meal_minutes break_types meal_relief_question].freeze
    UNITS = {
      "rest_break_minutes" => "minutes",
      "minimum_unpaid_meal_minutes" => "minutes",
      "long_meal_threshold_minutes" => "minutes",
      "long_rest_threshold_minutes" => "minutes",
      "stale_shift_hours" => "hours",
      "stale_shift_post_schedule_hours" => "hours",
      "unscheduled_long_shift_hours" => "hours",
      "late_delivery_review_seconds" => "seconds"
    }.freeze
    STRING_FIELDS = %w[long_break_pay_policy meal_pay_reporting_mode].freeze
    BOOLEAN_FIELDS = %w[meal_relief_question].freeze

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_entity, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    Value = Data.define(
      *TimekeepingPolicySetting::SETTING_FIELDS.map(&:to_sym),
      :version, :persisted, :kiosk_wording_approved_at, :kiosk_wording_approved_by_user_id,
      :kiosk_wording_approved_revision, :kiosk_wording_approval_note, :updated_by_user_id, :updated_at
    ) do
      def minimum_unpaid_meal_seconds
        minimum_unpaid_meal_minutes * 60
      end

      # What every clock surface reads: the offered kinds, the resolved
      # offerings (company types or built-ins) and whether the after-lunch
      # question is asked. company is needed for the offerings.
      def break_configuration(types, company: nil)
        config = {
          "break_types" => types,
          "rest_break_minutes" => rest_break_minutes,
          "minimum_unpaid_meal_minutes" => minimum_unpaid_meal_minutes,
          "meal_relief_question" => meal_relief_question
        }
        return config unless company

        config.merge("break_options" => BreakTypes.options(company, policy: self).map(&:as_json))
      end

      # The long-break limit for a break type (memo 3.3). Meals share one.
      def break_limit_seconds(break_type)
        minutes = {
          "unpaid_meal" => long_meal_threshold_minutes,
          "on_duty_meal" => long_meal_threshold_minutes,
          "paid_rest" => long_rest_threshold_minutes
        }.fetch(break_type)
        minutes * 60
      end

      # An approval is on record, for whichever wording revision it names.
      def kiosk_wording_approval_recorded?
        !kiosk_wording_approved_at.nil?
      end

      # Approved for the wording the kiosk shows now. A changed
      # KIOSK_WORDING_REVISION supersedes an earlier approval until the
      # client confirms the new wording.
      def kiosk_wording_approved?
        kiosk_wording_approval_recorded? && kiosk_wording_approved_revision == KIOSK_WORDING_REVISION
      end

      def settings
        TimekeepingPolicySetting::SETTING_FIELDS.index_with { |field| public_send(field) }
      end
    end

    module_function

    def for(company)
      company_id = company.is_a?(Company) ? company.id : company
      row = TimekeepingPolicySetting.find_by(company_id: company_id)
      row ? value_of(row) : default
    end

    def break_types_for(company)
      TimekeepingKioskSetting.where(company_id: company.id).pick(:break_types) || TimekeepingKioskSetting::BREAK_TYPES
    end

    # The client portal can supply its own locked-company authorizer and expose
    # only these fields, without returning staff notes or approval identities.
    def break_settings(company)
      policy = self.for(company)
      policy.break_configuration(break_types_for(company), company: company).merge(
        "long_rest_threshold_minutes" => policy.long_rest_threshold_minutes,
        "long_meal_threshold_minutes" => policy.long_meal_threshold_minutes,
        "custom_break_types" => BreakTypes.custom?(company),
        "version" => policy.version
      )
    end

    # Company-defined break types (W-B v3), for staff and client managers.
    def update_break_types!(company:, break_types:, expected_version:, authorize:)
      BreakTypes.save!(company: company, break_types: break_types, expected_version: expected_version, authorize: authorize)
    end

    def update_break_settings!(company:, attributes:, expected_version:, authorize:)
      unless attributes.is_a?(Hash) && (attributes.keys.map(&:to_s) - BREAK_FIELDS).empty?
        raise Error.new("invalid_policy_settings", "Send only break settings.")
      end

      update!(company: company, attributes: attributes, expected_version: expected_version, authorize: authorize)
      break_settings(company)
    end

    def default
      Value.new(
        **TimekeepingPolicySetting::DEFAULTS.transform_keys(&:to_sym),
        version: 1, persisted: false, kiosk_wording_approved_at: nil, kiosk_wording_approved_by_user_id: nil,
        kiosk_wording_approved_revision: nil, kiosk_wording_approval_note: nil, updated_by_user_id: nil, updated_at: nil
      )
    end

    def value_of(row)
      Value.new(
        **TimekeepingPolicySetting::SETTING_FIELDS.to_h { |field| [ field.to_sym, row.public_send(field) ] },
        version: row.version, persisted: true, kiosk_wording_approved_at: row.kiosk_wording_approved_at,
        kiosk_wording_approved_by_user_id: row.kiosk_wording_approved_by_user_id,
        kiosk_wording_approved_revision: row.kiosk_wording_approved_revision,
        kiosk_wording_approval_note: row.kiosk_wording_approval_note, updated_by_user_id: row.updated_by_user_id,
        updated_at: row.updated_at
      )
    end

    # The readiness check ModuleSwitch runs under its switch locks. FOR SHARE
    # waits for a revocation in flight, so a switch-on can't pass on an
    # approval that is being withdrawn. Only an approval of the current
    # wording revision counts.
    def kiosk_wording_approved_for_switch_on?(company)
      TimekeepingPolicySetting.where(company_id: company.id, kiosk_wording_approved_revision: KIOSK_WORDING_REVISION)
        .where.not(kiosk_wording_approved_at: nil).lock("FOR SHARE").exists?
    end

    # Changes the company's settings. expected_version is the version the
    # editor loaded; anything else is a 409, so two staff members can't
    # silently overwrite each other. Every changed field goes into one audit
    # entry, old and new, in the same transaction.
    def update!(company:, attributes:, expected_version:, actor: nil, authorize: nil)
      changes = normalize_attributes!(attributes)
      types = changes.delete("break_types")
      expected = parse_version!(expected_version)

      with_locked_row(company, actor: actor, authorize: authorize) do |locked_company, row, acting|
        assert_version!(row, expected)
        before = row ? value_of(row).settings : TimekeepingPolicySetting::DEFAULTS.dup
        if types
          KioskLockout.acquire!(locked_company.id)
          before["break_types"] = break_types_for(locked_company)
          changes["break_types"] = types
        end
        changed = changes.reject { |field, value| before[field] == value }
        next payload(row ? value_of(row) : default, company: locked_company) if changed.empty?

        row ||= TimekeepingPolicySetting.new(company: locked_company)
        row.assign_attributes(changed.except("break_types").merge("updated_by_user" => acting, "version" => expected + 1))
        save_row!(row)
        if changed.key?("break_types")
          KioskSettings.lock!(locked_company).update!(break_types: types, updated_by_user: acting)
          # A newly offered break takes the values this request just saved.
          BreakTypes.sync_kinds!(company: locked_company, kinds: types, actor: acting, policy: value_of(row))
        end

        AuditLog.record!(
          user: acting,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_policy#settings_updated",
          record_type: "TimekeepingPolicySetting",
          record_id: row.id,
          event_category: "configuration",
          metadata: {
            changes: changed.keys.index_with { |field| { "from" => before[field], "to" => changed[field] } },
            version_from: expected,
            version_to: row.version
          }
        )
        payload(value_of(row), company: locked_company)
      end
    end

    # Records, or with approved: false withdraws, the client's confirmation
    # of the defaults and worker wording (memo 5.2). Real companies need it
    # before the kiosk or phone clock is turned on; demo companies don't.
    def record_wording_approval!(company:, expected_version:, expected_wording_revision: nil, note: nil, approved: true, actor: nil, authorize: nil)
      clean_note = normalize_note!(note)
      expected = parse_version!(expected_version)
      unless [ true, false ].include?(approved)
        raise Error.new("invalid_wording_approval", "Choose whether to record or withdraw the approval.")
      end

      with_locked_row(company, actor: actor, authorize: authorize) do |locked_company, row, acting|
        assert_version!(row, expected)
        assert_wording_revision!(expected_wording_revision) if approved
        # A superseded revision's approval can be withdrawn too.
        if !approved && !row&.kiosk_wording_approved?
          raise Error.new("wording_not_approved", "There is no recorded approval to withdraw.")
        end

        previous = row&.kiosk_wording_approved_at
        previous_revision = row&.kiosk_wording_approved_revision
        row ||= TimekeepingPolicySetting.new(company: locked_company)
        row.assign_attributes(
          "kiosk_wording_approved_at" => approved ? Time.current : nil,
          "kiosk_wording_approved_by_user" => approved ? acting : nil,
          "kiosk_wording_approved_revision" => approved ? KIOSK_WORDING_REVISION : nil,
          "kiosk_wording_approval_note" => approved ? clean_note : nil,
          "updated_by_user" => acting,
          "version" => expected + 1
        )
        save_row!(row)

        AuditLog.record!(
          user: acting,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: approved ? "timekeeping_policy#kiosk_wording_approved" : "timekeeping_policy#kiosk_wording_approval_revoked",
          record_type: "TimekeepingPolicySetting",
          record_id: row.id,
          event_category: "configuration",
          metadata: {
            wording_revision: KIOSK_WORDING_REVISION,
            note: clean_note,
            previously_approved_at: previous&.iso8601(6),
            previously_approved_revision: previous_revision,
            settings: value_of(row).settings,
            version_from: expected,
            version_to: row.version
          }
        )
        payload(value_of(row), company: locked_company)
      end
    end

    # What Payroll's settings card draws: every value with its default and
    # range, the version to send back, and whether the wording is approved.
    # approved is for the current wording revision; approved_revision names
    # the revision on record, so the card can say an earlier one was
    # superseded. The controller adds can_manage, whether the caller may
    # record or withdraw the approval.
    def payload(value, company:)
      approver = value.kiosk_wording_approved_by_user_id && User.find_by(id: value.kiosk_wording_approved_by_user_id)
      editor = value.updated_by_user_id && User.find_by(id: value.updated_by_user_id)
      {
        settings: value.settings,
        defaults: TimekeepingPolicySetting::DEFAULTS,
        bounds: TimekeepingPolicySetting::BOUNDS.to_h do |field, range|
          [ field, { min: range.min, max: range.max, unit: UNITS.fetch(field) } ]
        end,
        long_break_pay_policy_options: TimekeepingPolicySetting::LONG_BREAK_PAY_POLICIES.map do |option|
          available = TimekeepingPolicySetting::ENABLED_LONG_BREAK_PAY_POLICIES.include?(option)
          {
            value: option,
            available: available,
            unavailable_reason: available ? nil : TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE
          }
        end,
        meal_pay_reporting_modes: TimekeepingPolicySetting::MEAL_PAY_REPORTING_MODES,
        version: value.version,
        persisted: value.persisted,
        updated_at: value.updated_at&.iso8601,
        updated_by: editor && { id: editor.id, name: editor.name },
        kiosk_wording: {
          approved: value.kiosk_wording_approved?,
          approved_at: value.kiosk_wording_approved_at&.iso8601,
          approved_by: approver && { id: approver.id, name: approver.name },
          approved_revision: value.kiosk_wording_approved_revision,
          note: value.kiosk_wording_approval_note,
          revision: KIOSK_WORDING_REVISION,
          # Practice copies can't turn any module on, so nothing waits on it.
          required_for_switch_on: !company.demo? && !company.practice_copy?
        }
      }
    end

    # Canonical lock order:
    #   Organization (FOR SHARE) -> Company (FOR SHARE)
    #   -> authorize.call(locked_company) -> TimekeepingPolicySetting (FOR UPDATE)
    # A first save inserts the row; two first saves at once meet the unique
    # index, and the loser gets the same 409 as a stale version.
    def with_locked_row(company, actor:, authorize:)
      Current.prevent_view_as_side_effects!
      raise Error.new("policy_settings_forbidden", "You can't change this company's timekeeping policy.", status: :forbidden) unless company.is_a?(Company)

      TimekeepingPolicySetting.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_org.id && !locked_company.practice_copy?
              raise Error.new("policy_settings_unavailable", "Timekeeping policy can't be changed for this company.", status: :not_found)
            end

            acting = authorize ? authorize.call(locked_company) : actor
            unless acting.is_a?(User)
              raise Error.new("policy_settings_forbidden", "You can't change this company's timekeeping policy.", status: :forbidden)
            end

            row = TimekeepingPolicySetting.where(company_id: locked_company.id).lock("FOR UPDATE").first
            yield locked_company, row, acting
          end
        end
      end
    end

    def assert_version!(row, expected)
      raise conflict_error unless (row&.version || 1) == expected
    end

    def assert_wording_revision!(expected_revision)
      return if expected_revision.is_a?(String) && expected_revision.strip == KIOSK_WORDING_REVISION

      raise Error.new(
        "wording_revision_changed",
        "The time clock wording changed before your approval was saved. Reload the timekeeping policy, confirm the current wording with the client, and try again.",
        status: :conflict
      )
    end

    def conflict_error
      Error.new("policy_settings_conflict", "Someone else changed the timekeeping policy. Reload it and try again.",
        status: :conflict)
    end

    # Two first saves at once meet the unique company index; the loser's
    # insert is the only place that can raise RecordNotUnique, so only the
    # insert is rescued (never the audit write after it).
    def save_row!(row)
      return save_or_conflict!(row) if row.valid?

      if row.errors[:minimum_unpaid_meal_minutes].any?
        range = TimekeepingPolicySetting::BOUNDS.fetch("minimum_unpaid_meal_minutes")
        threshold = row.long_meal_threshold_minutes
        threshold_range = TimekeepingPolicySetting::BOUNDS.fetch("long_meal_threshold_minutes")
        ceiling = threshold_range.cover?(threshold) ? [ range.max, threshold ].min : range.max
        row.errors.delete(:minimum_unpaid_meal_minutes)
        row.errors.add(:minimum_unpaid_meal_minutes, "must be between #{range.min} and #{ceiling} minutes.")
      end

      raise Error.new(
        row.errors.added?(:long_break_pay_policy, TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE) ? "long_break_pay_policy_unavailable" : "invalid_policy_settings",
        row.errors.full_messages.join(" "),
        details: { "errors" => row.errors.to_hash.transform_keys(&:to_s) }
      )
    end

    def save_or_conflict!(row)
      row.save!
    rescue ActiveRecord::RecordNotUnique
      raise conflict_error
    end

    def normalize_attributes!(attributes)
      unless attributes.is_a?(Hash) && attributes.any?
        raise Error.new("invalid_policy_settings", "Send at least one timekeeping policy setting.")
      end

      attributes = attributes.transform_keys(&:to_s)
      unknown = attributes.keys - TimekeepingPolicySetting::SETTING_FIELDS - [ "break_types" ]
      if unknown.any?
        raise Error.new("unknown_policy_setting", "These aren't timekeeping policy settings: #{unknown.sort.join(', ')}.")
      end

      attributes.each do |field, value|
        if field == "break_types"
          next if value.is_a?(Array) && value.uniq == value && (value - TimekeepingBreak::BREAK_TYPES).empty?

          raise Error.new("invalid_break_types", "Choose each offered break type at most once.")
        end
        valid_type = if BOOLEAN_FIELDS.include?(field)
          value == true || value == false
        elsif STRING_FIELDS.include?(field)
          value.is_a?(String)
        else
          value.is_a?(Integer)
        end
        next if valid_type

        expected = if BOOLEAN_FIELDS.include?(field)
          "true or false"
        else
          STRING_FIELDS.include?(field) ? "text" : "a whole number"
        end
        raise Error.new("invalid_policy_settings", "#{field.humanize} must be #{expected}.",
          details: { "errors" => { field => [ "has the wrong type" ] } })
      end
      # Refused before any lock: the policy isn't offered yet (memo 2.3, 2.4).
      if attributes["long_break_pay_policy"] == "unpaid_until_reviewed"
        raise Error.new("long_break_pay_policy_unavailable", TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE,
          details: { "errors" => { "long_break_pay_policy" => [ TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE ] } })
      end
      attributes
    end

    def normalize_note!(note)
      return nil if note.nil?
      raise Error.new("invalid_wording_note", "The note must be text.") unless note.is_a?(String)

      clean = note.strip
      if clean.length > TimekeepingPolicySetting::WORDING_NOTE_MAX
        raise Error.new("invalid_wording_note", "Keep the note to #{TimekeepingPolicySetting::WORDING_NOTE_MAX} characters.")
      end
      clean.presence
    end

    def parse_version!(raw)
      version = raw.is_a?(String) && raw.match?(/\A[1-9]\d{0,8}\z/) ? raw.to_i : raw
      return version if version.is_a?(Integer) && version.positive?

      raise Error.new("invalid_version", "Reload the timekeeping policy and try again.")
    end
  end
end
