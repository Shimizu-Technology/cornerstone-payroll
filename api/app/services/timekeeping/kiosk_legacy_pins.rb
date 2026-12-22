# frozen_string_literal: true

require "bcrypt"
require "csv"
require "openssl"

module Timekeeping
  # AIRE kiosk PIN carry-over (Dec 22 decision; runbook
  # docs/runbooks/AIRE_KIOSK_PIN_CARRYOVER.md). AIRE stored each worker's PIN
  # as bcrypt plus OpenSSL::HMAC.hexdigest("SHA256", secret_key_base, pin),
  # with no company prefix. Payroll keeps a copy of both for a limited window
  # (timekeeping_kiosk_legacy_pins) and, on the worker's first good sign-in,
  # turns it into a normal Payroll credential and deletes the copy.
  #
  # AIRE's secret_key_base reaches Payroll only as the AIRE_LEGACY_PIN_LOOKUP_KEY
  # environment variable. This file is the only place that reads it, and the
  # only thing it is used for is the legacy lookup hash below. It is never
  # logged, returned or stored. With the variable unset every legacy path is
  # inert: no lookup, no collision check, and the keypad's length follows the
  # company's own PIN rules (KioskPinLength).
  module KioskLegacyPins
    ENV_NAME = "AIRE_LEGACY_PIN_LOOKUP_KEY"
    # AIRE's secret_key_base is 128 hex characters; anything short is a mistake.
    MIN_KEY_LENGTH = 32
    SOURCE = "aire_services"
    PIN_PATTERN = /\A\d{4,8}\z/
    PIN_MIN = 4
    PIN_MAX = 8
    MAX_WINDOW = 120.days
    IMPORT_HEADERS = %w[aire_user_id kiosk_pin_digest kiosk_pin_lookup_hash].freeze
    # How far back the admin card looks for refused two-worker PINs.
    CONFLICT_LOOKBACK = 120.days
    CONFLICT_ACTION = "timekeeping_kiosk#legacy_pin_conflict"

    class ImportError < StandardError; end

    module_function

    def key_configured?(env: ENV)
      raw_key(env).present?
    end

    # nil when the key is absent or the PIN can't be a legacy PIN.
    def lookup_hash(pin, env: ENV)
      key = raw_key(env)
      return nil unless key && pin.is_a?(String) && PIN_PATTERN.match?(pin)

      OpenSSL::HMAC.hexdigest("SHA256", key, pin)
    end

    # Rows that can still sign in: unexpired, and only while the key is set.
    def live_scope(company_id, now: Time.current, env: ENV)
      return TimekeepingKioskLegacyPin.none unless key_configured?(env: env)

      TimekeepingKioskLegacyPin.where(company_id: company_id).unexpired(now)
    end

    # Live rows whose worker could still sign in with them: active, not
    # terminated, and with no disabled credential or Payroll PIN. Only these
    # hold a PIN-only seat or widen the keypad and lockout (KioskPinLength).
    # An unusable row stays stored until it expires or is expired; sign-in
    # deletes it if its PIN collides with a Payroll worker's.
    def usable_scope(company_id, now: Time.current, env: ENV)
      today = PayrollBusinessClock.date_for(now)
      eligible = Employee.where(company_id: company_id, status: "active")
        .where("employees.termination_date IS NULL OR employees.termination_date > ?", today)
        .select(:id)
      settled = TimekeepingKioskWorkerCredential.where(company_id: company_id)
        .merge(TimekeepingKioskWorkerCredential.disabled.or(TimekeepingKioskWorkerCredential.where.not(pin_lookup_digest: nil)))
        .select(:employee_id)
      live_scope(company_id, now: now, env: env).where(employee_id: eligible).where.not(employee_id: settled)
    end

    def live?(company_id, now: Time.current, env: ENV)
      live_scope(company_id, now: now, env: env).exists?
    end

    def usable?(company_id, now: Time.current, env: ENV)
      usable_scope(company_id, now: now, env: env).exists?
    end

    def find_live(pin, company_id:, now: Time.current, env: ENV)
      digest = lookup_hash(pin, env: env)
      return nil unless digest

      live_scope(company_id, now: now, env: env).find_by(lookup_hash: digest)
    end

    # A new Payroll PIN may not be a PIN an unmoved AIRE worker still uses,
    # or that worker would sign in as someone else. The worker's own row
    # doesn't count against them.
    def taken?(pin, company_id:, except_employee_id: nil, now: Time.current, env: ENV)
      row = find_live(pin, company_id: company_id, now: now, env: env)
      row.present? && row.employee_id != except_employee_id
    end

    # AIRE workers whose PIN is also a Payroll worker's. The time clock
    # refuses that PIN for both until staff give the AIRE worker a Payroll
    # PIN (which deletes the row) or expire the AIRE PINs. Keyed by the
    # refused row, so a re-import (new rows) starts clean, and only rows a
    # worker could still use count: a terminated worker, a disabled
    # credential or a Payroll PIN settles it.
    def conflict_employee_ids(company_id, now: Time.current)
      row_ids = conflict_audits(company_id, now: now)
        .pluck(Arel.sql("metadata ->> 'legacy_pin_id'"))
        .filter_map { |value| Integer(value, exception: false) }
        .uniq
      return [] if row_ids.empty?

      usable_scope(company_id, now: now).where(id: row_ids).distinct.order(:employee_id).pluck(:employee_id)
    end

    def conflict_recorded?(company_id, legacy_pin_id, now: Time.current)
      conflict_audits(company_id, now: now).where("metadata ->> 'legacy_pin_id' = ?", legacy_pin_id.to_s).exists?
    end

    def conflict_audits(company_id, now:)
      AuditLog.where(company_id: company_id, action: CONFLICT_ACTION).where("created_at > ?", now - CONFLICT_LOOKBACK)
    end

    def verify_digest(pin, digest)
      return false unless pin.is_a?(String) && PIN_PATTERN.match?(pin) && digest.is_a?(String)

      BCrypt::Password.new(digest).is_password?(pin)
    rescue BCrypt::Errors::InvalidHash
      false
    end

    # Workers who still hold a PIN-only seat for their AIRE PIN.
    def waiting_employee_ids(company_id, now: Time.current, env: ENV)
      usable_scope(company_id, now: now, env: env).pluck(:employee_id).to_set
    end

    # What the Site kiosks admin card shows. Counts only, never a digest.
    def summary(company_id, now: Time.current, env: ENV)
      all_rows = TimekeepingKioskLegacyPin.where(company_id: company_id)
      waiting = usable_scope(company_id, now: now, env: env)
      {
        key_configured: key_configured?(env: env),
        waiting_count: waiting.count,
        stored_count: all_rows.count,
        expires_at: waiting.maximum(:expires_at)&.iso8601,
        conflict_employee_ids: conflict_employee_ids(company_id, now: now)
      }
    end

    # The admin's "Expire AIRE PINs": deletes every stored row for the company,
    # live or not, so nothing from AIRE stays behind. Workers who hadn't moved
    # get a Payroll PIN the normal way.
    def expire_all!(company:, actor:)
      deleted = TimekeepingKioskLegacyPin.where(company_id: company.id).delete_all
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: "timekeeping_kiosk#legacy_pins_expired",
        record_type: "Company",
        record_id: company.id,
        event_category: "security",
        metadata: { deleted_count: deleted }
      )
      deleted
    end

    # Reads the CSV the read-only AIRE export produces (header
    # aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash) and stores one row
    # per mapped worker. Workers are matched through the company's AIRE
    # time_tracking_employee_mappings. Returns counts and line numbers only.
    def import!(company:, csv:, actor:, expires_at:, source: nil, dry_run: false, now: Time.current)
      raise ImportError, "expires_at must be in the future" unless expires_at.is_a?(Time) || expires_at.is_a?(ActiveSupport::TimeWithZone)
      raise ImportError, "expires_at must be in the future" unless expires_at > now
      raise ImportError, "expires_at must be within #{MAX_WINDOW.in_days.to_i} days" if expires_at > now + MAX_WINDOW
      raise ImportError, "actor must be a user" unless actor.is_a?(User)

      source ||= aire_source_for!(company)
      raise ImportError, "That time tracking source is not this company's AIRE source" unless source.company_id == company.id && source.source_type == SOURCE

      rows = parse_rows(csv)
      mappings = TimeTrackingEmployeeMapping.where(company_id: company.id, time_tracking_source_id: source.id)
        .pluck(:source_user_id, :employee_id).to_h
      today = PayrollBusinessClock.date_for(now)
      eligible = Employee.where(company_id: company.id, id: mappings.values.uniq, status: "active").pluck(:id, :termination_date)
        .filter_map { |id, terminated_on| id unless terminated_on.present? && terminated_on <= today }
        .to_set
      with_payroll_pin = TimekeepingKioskWorkerCredential.active.where(company_id: company.id)
        .where.not(pin_lookup_digest: nil)
        .pluck(:employee_id)
        .to_set
      # A disabled kiosk credential stays disabled: no AIRE PIN reopens it.
      eligible -= TimekeepingKioskWorkerCredential.disabled.where(company_id: company.id).pluck(:employee_id)

      result = { imported: 0, replaced: 0, invalid_lines: [], unmapped: 0, ineligible: 0, has_payroll_pin: 0, duplicate_lines: [],
                 payroll_pin_count: with_payroll_pin.size, dry_run: dry_run }
      seen_users = {}
      seen_hashes = {}
      accepted = []
      rows.each do |line, user_id, digest, lookup|
        unless user_id.match?(/\A[1-9]\d{0,18}\z/) && TimekeepingKioskLegacyPin::DIGEST_PATTERN.match?(digest) &&
            TimekeepingKioskLegacyPin::LOOKUP_PATTERN.match?(lookup)
          result[:invalid_lines] << line
          next
        end
        if seen_users.key?(user_id) || seen_hashes.key?(lookup)
          result[:duplicate_lines] << line
          next
        end
        seen_users[user_id] = seen_hashes[lookup] = true

        employee_id = mappings[user_id]
        if employee_id.nil?
          result[:unmapped] += 1
        elsif !eligible.include?(employee_id)
          result[:ineligible] += 1
        elsif with_payroll_pin.include?(employee_id)
          # Already signs in with a Payroll PIN; nothing to carry over.
          result[:has_payroll_pin] += 1
        else
          accepted << { employee_id: employee_id, source_user_id: user_id, pin_digest: digest, lookup_hash: lookup }
        end
      end
      if accepted.map { |row| row[:employee_id] }.uniq.size != accepted.size
        raise ImportError, "Two AIRE users map to the same Payroll worker. Fix the mappings and run again."
      end

      TimekeepingKioskLegacyPin.transaction do
        KioskLockout.acquire!(company.id)
        # Each waiting AIRE PIN holds a PIN-only seat, so the import can't
        # take the company past the limit. Checked under the kiosk lock,
        # before any row is replaced.
        seated = TimekeepingKioskWorkerCredential.active.where(company_id: company.id).pluck(:employee_id).to_set
        seats = seated.size + accepted.count { |row| !seated.include?(row[:employee_id]) }
        if seats > KioskSettings::PIN_ONLY_LIMIT
          raise ImportError, "This import would give #{seats} workers a time clock PIN; PIN only allows at most " \
            "#{KioskSettings::PIN_ONLY_LIMIT}. Nothing was imported."
        end
        existing = TimekeepingKioskLegacyPin.where(company_id: company.id).lock("FOR UPDATE").to_a
        result[:replaced] = existing.size
        TimekeepingKioskLegacyPin.where(company_id: company.id).delete_all
        accepted.each do |row|
          TimekeepingKioskLegacyPin.create!(row.merge(company_id: company.id, source: SOURCE, expires_at: expires_at,
            imported_by_user: actor))
        end
        result[:imported] = accepted.size

        AuditLog.record!(
          user: actor,
          organization_id: company.organization_id,
          company_id: company.id,
          action: "timekeeping_kiosk#legacy_pins_imported",
          record_type: "Company",
          record_id: company.id,
          event_category: "security",
          metadata: result.except(:invalid_lines, :duplicate_lines).merge(
            invalid_count: result[:invalid_lines].size, duplicate_count: result[:duplicate_lines].size,
            expires_at: expires_at.iso8601, time_tracking_source_id: source.id
          )
        ) unless dry_run
        raise ActiveRecord::Rollback if dry_run
      end
      result
    end

    def aire_source_for!(company)
      sources = TimeTrackingSource.where(company_id: company.id, source_type: SOURCE).to_a
      raise ImportError, "This company has no AIRE time tracking source" if sources.empty?
      raise ImportError, "This company has more than one AIRE source; pass SOURCE_ID" if sources.size > 1

      sources.first
    end

    # [line number, aire_user_id, digest, lookup hash]; the values stay out of
    # every error message.
    def parse_rows(csv)
      table = CSV.parse(csv.to_s, headers: true, header_converters: ->(header) { header.to_s.strip })
      unless table.headers.compact == IMPORT_HEADERS
        raise ImportError, "The file's header must be #{IMPORT_HEADERS.join(',')}"
      end

      table.each_with_index.map do |row, index|
        [ index + 2, row["aire_user_id"].to_s.strip, row["kiosk_pin_digest"].to_s.strip, row["kiosk_pin_lookup_hash"].to_s.strip ]
      end
    rescue CSV::MalformedCSVError => error
      raise ImportError, "The file isn't valid CSV (line #{error.line_number})"
    end

    def raw_key(env)
      value = env[ENV_NAME]
      # Surrounding whitespace means a bad paste; fail closed rather than hash
      # with a key AIRE never used.
      value if value.is_a?(String) && value.length >= MIN_KEY_LENGTH && value == value.strip
    end
    private_class_method :raw_key
  end
end
