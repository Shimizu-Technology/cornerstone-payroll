# frozen_string_literal: true

module Timekeeping
  # The breaks a company offers (W-B, plan v3): one "Lunch" by default, and
  # any company-defined types Cornerstone staff or client managers add, each
  # with a name, paid or unpaid, and a length.
  #
  # A company with no timekeeping_break_types rows reads built-in offerings
  # from its kiosk break_types and policy lengths, exactly as before. Its first
  # save writes rows for the whole list; from then on the active rows are the
  # offerings and the kiosk break_types column follows their kinds, so older
  # clients that send only break_type keep working.
  #
  # Saves are versioned with the timekeeping policy (one shared version, a 409
  # on a stale one) and audited in the same transaction.
  module BreakTypes
    Error = PolicySettings::Error

    Option = Data.define(:id, :company_break_type_id, :built_in_key, :name, :kind, :paid, :expected_minutes,
      :minimum_unpaid_minutes, :sort_order) do
      def minimum_unpaid_meal_seconds
        minimum_unpaid_minutes && minimum_unpaid_minutes * 60
      end

      def as_json(*)
        {
          "id" => id,
          "company_break_type_id" => company_break_type_id&.to_s,
          "built_in_key" => built_in_key,
          "name" => name,
          "kind" => kind,
          "paid" => paid,
          "expected_minutes" => expected_minutes,
          "minimum_unpaid_minutes" => minimum_unpaid_minutes
        }
      end
    end

    # What a break start records: the kind (TimekeepingBreak::BREAK_TYPES),
    # the unpaid minimum in seconds (never under 30 minutes) and, for a
    # company-defined type, its row and name.
    Start = Data.define(:break_type, :minimum_unpaid_meal_seconds, :company_break_type_id, :label)

    FIELDS = %w[id name kind expected_minutes minimum_unpaid_minutes].freeze
    PAID_KINDS = %w[paid_rest on_duty_meal].freeze

    module_function

    def custom?(company)
      TimekeepingBreakType.where(company_id: company_id_of(company)).exists?
    end

    # The active offerings, in order. Built-ins carry ids like
    # "built_in:unpaid_meal" so a client can send either form back.
    def options(company, policy: PolicySettings.for(company))
      rows = TimekeepingBreakType.where(company_id: company_id_of(company)).active.ordered.to_a
      return rows.map { |row| option_of(row) } if rows.any? || custom?(company)

      built_in_options(PolicySettings.break_types_for(company), policy)
    end

    def built_in_options(kinds, policy)
      TimekeepingBreak::BREAK_TYPES.select { |kind| kinds.include?(kind) }.each_with_index.map do |kind, index|
        Option.new(
          id: "built_in:#{kind}", company_break_type_id: nil, built_in_key: kind,
          name: TimekeepingBreakType::BUILT_IN_NAMES.fetch(kind), kind: kind, paid: kind != "unpaid_meal",
          expected_minutes: built_in_expected_minutes(kind, policy),
          minimum_unpaid_minutes: kind == "unpaid_meal" ? policy.minimum_unpaid_meal_minutes : nil,
          sort_order: index
        )
      end
    end

    def built_in_expected_minutes(kind, policy)
      kind == "paid_rest" ? policy.rest_break_minutes : policy.minimum_unpaid_meal_minutes
    end

    def option_of(row)
      Option.new(
        id: row.id.to_s, company_break_type_id: row.id, built_in_key: row.built_in_key, name: row.name, kind: row.kind,
        paid: row.paid, expected_minutes: row.expected_minutes, minimum_unpaid_minutes: row.minimum_unpaid_minutes,
        sort_order: row.sort_order
      )
    end

    # Resolves a break start under the caller's company lock. A
    # company_break_type_id must name an active type of this company (read
    # FOR SHARE, so an archive in flight waits). A bare break_type, from an
    # older client, must be an offered kind; with company types it takes the
    # first active type of that kind. error_class builds the caller's error.
    def resolve_start!(company:, break_type:, company_break_type_id:, policy:, error_class:)
      if company_break_type_id.present?
        id = parse_id(company_break_type_id)
        row = id && TimekeepingBreakType.where(company_id: company.id, id: id).active.lock("FOR SHARE").first
        raise error_class.new("break_type_not_allowed", "This break type isn't offered at this time clock.") unless row
        if break_type.present? && break_type != row.kind
          raise error_class.new("break_type_mismatch", "The break type doesn't match the chosen break.")
        end

        return start_of(row)
      end

      rows = TimekeepingBreakType.where(company_id: company.id).active.ordered.lock("FOR SHARE").to_a
      if rows.any? || custom?(company)
        row = rows.find { |candidate| candidate.kind == break_type }
        raise error_class.new("break_type_not_allowed", "This break type isn't offered at this time clock.") unless row

        return start_of(row)
      end

      unless PolicySettings.break_types_for(company).include?(break_type)
        raise error_class.new("break_type_not_allowed", "This break type isn't offered at this time clock.")
      end

      Start.new(break_type: break_type, minimum_unpaid_meal_seconds: policy.minimum_unpaid_meal_seconds,
        company_break_type_id: nil, label: nil)
    end

    def start_of(row)
      minimum = row.unpaid? ? row.minimum_unpaid_meal_seconds : TimekeepingBreak::QUALIFYING_UNPAID_MEAL_SECONDS
      Start.new(break_type: row.kind, minimum_unpaid_meal_seconds: [ minimum, TimekeepingBreak::QUALIFYING_UNPAID_MEAL_SECONDS ].max,
        company_break_type_id: row.id, label: row.name)
    end

    # Replaces the company's offerings with the list sent: an item with an id
    # updates that type, one without creates a type, and an active type left
    # out is archived (never deleted, so old breaks keep their name). Returns
    # the client-safe break settings.
    def save!(company:, break_types:, expected_version:, authorize:)
      items = normalize_items!(break_types)
      expected = PolicySettings.parse_version!(expected_version)

      PolicySettings.with_locked_row(company, actor: nil, authorize: authorize) do |locked_company, row, acting|
        PolicySettings.assert_version!(row, expected)
        KioskLockout.acquire!(locked_company.id)
        policy = row ? PolicySettings.value_of(row) : PolicySettings.default
        before = options(locked_company, policy: policy).map(&:as_json)
        existing = TimekeepingBreakType.where(company_id: locked_company.id).lock("FOR UPDATE").index_by(&:id)
        now = Time.current

        # Every id the list names is checked before anything is written.
        plans = items.map { |item| [ item, item["id"] && kept_type!(existing, item) ] }
        kept_ids = plans.filter_map { |_item, type| type&.id }

        # Archive what was left out first, so a removed "Lunch" (or built-in)
        # frees its name and built-in slot for a new one in the same save.
        existing.each_value do |type|
          next if kept_ids.include?(type.id) || !type.active?

          type.update!(status: "archived", archived_at: now, archived_by_user: acting, updated_by_user: acting)
        end

        # Kept types that change name step aside first, so two of them can
        # swap names and a new type can take a renamed one's old name.
        plans.each do |item, type|
          next unless type && type.name.strip.downcase != item["name"].downcase

          type.update_columns(name: "renaming-#{type.id}-#{SecureRandom.hex(6)}")
        end

        plans.each_with_index do |(item, kept), index|
          type = kept || TimekeepingBreakType.new(company: locked_company, created_by_user: acting, built_in_key: item["built_in_key"])
          type.assign_attributes(
            name: item["name"], kind: item["kind"], paid: item["kind"] != "unpaid_meal",
            expected_minutes: item["expected_minutes"], minimum_unpaid_minutes: item["minimum_unpaid_minutes"],
            sort_order: index, updated_by_user: acting
          )
          check_thresholds!(type, policy)
          save_type!(type)
        end

        kinds = TimekeepingBreakType.where(company_id: locked_company.id).active.distinct.pluck(:kind)
        ordered_kinds = TimekeepingBreak::BREAK_TYPES.select { |kind| kinds.include?(kind) }
        KioskSettings.lock!(locked_company).update!(break_types: ordered_kinds, updated_by_user: acting)

        row ||= TimekeepingPolicySetting.new(company: locked_company)
        row.assign_attributes("updated_by_user" => acting, "version" => expected + 1)
        PolicySettings.save_row!(row)

        after = options(locked_company, policy: PolicySettings.value_of(row)).map(&:as_json)
        AuditLog.record!(
          user: acting,
          organization_id: locked_company.organization_id,
          company_id: locked_company.id,
          action: "timekeeping_policy#break_types_updated",
          record_type: "TimekeepingPolicySetting",
          record_id: row.id,
          event_category: "configuration",
          metadata: { break_types: { "from" => before, "to" => after }, version_from: expected, version_to: row.version }
        )
      end
      PolicySettings.break_settings(company)
    end

    # The existing, active, same-kind type an item names.
    def kept_type!(existing, item)
      type = existing[item["id"]]
      raise Error.new("break_type_not_found", "That break type wasn't found. Reload and try again.", status: :not_found) unless type
      raise Error.new("break_type_archived", "#{type.name} was archived. Add it again as a new break.") unless type.active?
      if type.kind != item["kind"]
        raise Error.new("break_type_kind_locked",
          "#{type.name} can't switch between paid and unpaid. Archive it and add a new break instead.")
      end

      type
    end

    # The legacy break_types list (kiosk settings, policy break_types) for a
    # company with its own types: archive the kinds removed, add a built-in
    # type for a kind added. Called inside the caller's locked transaction,
    # with the policy values being saved (a new Lunch takes the minimum sent
    # in the same request). Refuses, before writing, a list that would leave
    # more than MAX_ACTIVE types active. Returns whether any type changed.
    def sync_kinds!(company:, kinds:, actor:, policy:)
      rows = TimekeepingBreakType.where(company_id: company.id).lock("FOR UPDATE").to_a
      return false if rows.empty?

      removed = rows.select { |row| row.active? && !kinds.include?(row.kind) }
      active = rows.select(&:active?) - removed
      added_kinds = kinds - active.map(&:kind)
      if active.size + added_kinds.size > TimekeepingBreakType::MAX_ACTIVE
        raise Error.new("invalid_break_types",
          "Offer at most #{TimekeepingBreakType::MAX_ACTIVE} breaks. Archive a break in the break list first.")
      end

      now = Time.current
      removed.each do |row|
        row.update!(status: "archived", archived_at: now, archived_by_user: actor, updated_by_user: actor)
      end
      taken = active.map { |row| row.name.strip.downcase }
      next_order = ((active.map(&:sort_order).max || -1) + 1).clamp(0, 1000)
      added_kinds.each do |kind|
        option = built_in_options([ kind ], policy).first
        name = available_name(option.name, taken)
        taken << name.downcase
        save_type!(TimekeepingBreakType.new(
          company: company, built_in_key: nil, name: name, kind: kind, paid: option.paid,
          expected_minutes: option.expected_minutes, minimum_unpaid_minutes: option.minimum_unpaid_minutes,
          sort_order: next_order, created_by_user: actor, updated_by_user: actor
        ))
        next_order = (next_order + 1).clamp(0, 1000)
      end
      removed.any? || added_kinds.any?
    end

    # The built-in name, or "Lunch 2", "Lunch 3"... when an active type of
    # another kind already uses it.
    def available_name(base, taken)
      return base unless taken.include?(base.downcase)

      (2..).lazy.map { |n| "#{base} #{n}" }.find { |name| !taken.include?(name.downcase) }
    end

    def check_thresholds!(type, policy)
      if type.kind == "paid_rest" && type.expected_minutes.to_i > policy.long_rest_threshold_minutes
        raise Error.new("invalid_break_type",
          "#{type.name}: a paid rest break can be at most #{policy.long_rest_threshold_minutes} minutes, the long-break limit.")
      end
      if type.unpaid? && type.minimum_unpaid_minutes.to_i > policy.long_meal_threshold_minutes
        raise Error.new("invalid_break_type",
          "#{type.name}: the unpaid minimum can be at most #{policy.long_meal_threshold_minutes} minutes, the long-meal limit.")
      end
    end

    def save_type!(type)
      unless type.valid?
        raise Error.new("invalid_break_type", "#{type.name.presence || 'Break'}: #{type.errors.full_messages.join(' ')}",
          details: { "errors" => type.errors.to_hash.transform_keys(&:to_s) })
      end

      TimekeepingBreakType.transaction(requires_new: true) { type.save! }
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("duplicate_break_type", "Each break needs its own name. #{type.name} is already offered.")
    end

    def normalize_items!(raw)
      unless raw.is_a?(Array) && raw.any?
        raise Error.new("invalid_break_types", "Offer at least one break.")
      end
      if raw.size > TimekeepingBreakType::MAX_ACTIVE
        raise Error.new("invalid_break_types", "Offer at most #{TimekeepingBreakType::MAX_ACTIVE} breaks.")
      end

      items = raw.map do |item|
        raise Error.new("invalid_break_types", "Send each break as an object.") unless item.is_a?(Hash)

        item = item.transform_keys(&:to_s)
        unknown = item.keys - FIELDS - [ "built_in_key", "paid" ]
        raise Error.new("invalid_break_types", "Unknown break fields: #{unknown.sort.join(', ')}.") if unknown.any?

        normalize_item!(item)
      end
      names = items.map { |item| item["name"].downcase }
      raise Error.new("duplicate_break_type", "Each break needs its own name.") unless names.uniq.size == names.size

      ids = items.filter_map { |item| item["id"] }
      raise Error.new("invalid_break_types", "Each break can be listed once.") unless ids.uniq.size == ids.size

      items
    end

    def normalize_item!(item)
      kind = item["kind"]
      unless TimekeepingBreak::BREAK_TYPES.include?(kind)
        raise Error.new("invalid_break_types", "Choose unpaid meal, paid rest or on-duty meal for each break.")
      end
      unless item["paid"].nil? || item["paid"] == (kind != "unpaid_meal")
        raise Error.new("unpaid_break_not_allowed",
          "Only a meal break of at least 30 minutes can be unpaid. Short breaks (about 5 to 20 minutes) must be paid under " \
          "federal rules (29 CFR 785.18), and rest and on-duty breaks are always paid.")
      end
      name = item["name"].is_a?(String) ? item["name"].squish : ""
      raise Error.new("invalid_break_types", "Give each break a name.") if name.empty?
      raise Error.new("invalid_break_types", "Keep break names to #{TimekeepingBreakType::NAME_MAX} characters.") if name.length > TimekeepingBreakType::NAME_MAX

      expected = item["expected_minutes"]
      raise Error.new("invalid_break_types", "#{name}: enter its length in whole minutes.") unless expected.is_a?(Integer)

      minimum = item["minimum_unpaid_minutes"]
      if kind == "unpaid_meal"
        unless minimum.is_a?(Integer) && TimekeepingBreakType::MINIMUM_UNPAID_MINUTES.cover?(minimum)
          raise Error.new("unpaid_break_too_short",
            "#{name}: an unpaid break needs a minimum of 30 to 180 minutes. Federal rules (29 CFR 785.18, 785.19) pay " \
            "any break shorter than 30 minutes, and a break ended before its minimum is paid automatically.")
        end
      elsif !minimum.nil?
        raise Error.new("invalid_break_types", "#{name}: a paid break has no unpaid minimum.")
      end

      built_in = item["built_in_key"]
      unless built_in.nil? || built_in == kind
        raise Error.new("invalid_break_types", "#{name}: a built-in break keeps its kind.")
      end

      raw_id = item["id"]
      raw_id = nil if raw_id.is_a?(String) && raw_id.start_with?("built_in:")
      {
        "id" => raw_id.nil? ? nil : (parse_id(raw_id) || raise(Error.new("invalid_break_types", "#{name}: unknown break id."))),
        "built_in_key" => built_in,
        "name" => name,
        "kind" => kind,
        "expected_minutes" => expected,
        "minimum_unpaid_minutes" => minimum
      }
    end

    def parse_id(raw)
      value = Integer(raw.to_s, 10, exception: false)
      value if value&.positive? && value <= 2**63 - 1
    end

    def company_id_of(company)
      company.is_a?(Company) ? company.id : company
    end
  end
end
