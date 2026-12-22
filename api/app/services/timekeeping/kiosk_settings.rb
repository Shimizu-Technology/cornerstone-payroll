# frozen_string_literal: true

module Timekeeping
  # A company's kiosk identification setting (spec 6.1, 8.1 M1). A company
  # without a settings row reads the defaults: PIN only up to the PIN-only
  # limit of active credentials, worker number + PIN above it.
  module KioskSettings
    PIN_ONLY_LIMIT = 100
    # Payroll warns from here that the company is close to the limit (6.2).
    PIN_ONLY_WARNING_AT = 90
    WORKER_PIN_MIN = 4
    WORKER_PIN_MAX = 8
    WORKER_CODE_MAX = 24

    Value = Data.define(:identification_mode, :pin_length, :break_types, :pairing_duration_days, :persisted) do
      def pin_only?
        identification_mode == "pin_only"
      end

      # What the tablet needs to draw its keypad steps (spec 8.2). PIN only
      # adds pin_min and pin_max while AIRE PINs, 4 to 8 digits, can sign in
      # (KioskLegacyPins.variable_length?); the tablet then waits for
      # Continue instead of a fixed length. pin_length stays for older tablets.
      def identification_payload(variable_length: false)
        if pin_only?
          payload = { "mode" => identification_mode, "pin_length" => pin_length }
          return payload unless variable_length

          payload.merge("pin_min" => KioskLegacyPins::PIN_MIN, "pin_max" => KioskLegacyPins::PIN_MAX)
        else
          {
            "mode" => identification_mode,
            "pin_min" => WORKER_PIN_MIN,
            "pin_max" => WORKER_PIN_MAX,
            "code_max" => WORKER_CODE_MAX,
            "code_digits_only" => true
          }
        end
      end
    end

    module_function

    def for(company)
      row = TimekeepingKioskSetting.find_by(company_id: company.id)
      return value_of(row) if row

      Value.new(
        identification_mode: default_mode(company.id),
        pin_length: TimekeepingKioskSetting::PIN_LENGTH,
        break_types: TimekeepingKioskSetting::BREAK_TYPES.dup,
        pairing_duration_days: TimekeepingKioskSetting::DEFAULT_PAIRING_DURATION_DAYS,
        persisted: false
      )
    end

    def value_of(row)
      Value.new(
        identification_mode: row.identification_mode,
        pin_length: row.pin_length,
        break_types: row.break_types,
        pairing_duration_days: row.pairing_duration_days,
        persisted: true
      )
    end

    def default_mode(company_id)
      active_credential_count(company_id) <= PIN_ONLY_LIMIT ? "pin_only" : "worker_code_and_pin"
    end

    def active_credential_count(company_id)
      TimekeepingKioskWorkerCredential.active.where(company_id: company_id).count
    end

    # Locks the company's settings row, creating it with the defaults first,
    # so mode switches and PIN-only activations serialize on it (spec 6.2,
    # "The limit holds under concurrency"). The caller holds the company's
    # kiosk advisory lock, which orders this before any worker row.
    def lock!(company)
      now = Time.current
      TimekeepingKioskSetting.connection.exec_insert(
        <<~SQL.squish,
          INSERT INTO timekeeping_kiosk_settings (company_id, identification_mode, created_at, updated_at)
          VALUES ($1, $2, $3, $4)
          ON CONFLICT (company_id) DO NOTHING
        SQL
        "EnsureTimekeepingKioskSetting",
        [
          ActiveRecord::Relation::QueryAttribute.new("company_id", company.id, ActiveRecord::Type::Integer.new(limit: 8)),
          ActiveRecord::Relation::QueryAttribute.new("identification_mode", default_mode(company.id), ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new("created_at", now, ActiveRecord::Type::DateTime.new),
          ActiveRecord::Relation::QueryAttribute.new("updated_at", now, ActiveRecord::Type::DateTime.new)
        ]
      )
      TimekeepingKioskSetting.where(company_id: company.id).lock("FOR UPDATE").sole
    end

    # Ensures a demo fixture company starts in PIN-only mode (default for <= 100
    # workers). Creates the row as pin_only when absent, and upgrades an untouched
    # worker_code_and_pin backfill row when no active credentials would be stranded.
    def ensure_demo_pin_only!(company)
      raise ArgumentError, "Company must be a demo company" unless company.demo?

      ActiveRecord::Base.transaction do
        KioskLockout.acquire!(company.id)
        existed = TimekeepingKioskSetting.exists?(company_id: company.id)
        setting = lock!(company)
        return :created if !existed && setting.pin_only?
        return :already_pin_only if setting.pin_only?
        return :kept_operator_choice if setting.updated_by_user_id.present?

        active = TimekeepingKioskWorkerCredential.active.where(company_id: company.id)
        return :skipped_limit if active.count > PIN_ONLY_LIMIT
        return :skipped_missing_digests if active.where(pin_lookup_digest: nil).exists?

        duplicates = active.group(:pin_lookup_key_version, :pin_lookup_digest).having("count(*) > 1").exists?
        return :skipped_duplicate_digests if duplicates

        setting.update!(identification_mode: "pin_only")
        :updated_to_pin_only
      end
    end
  end
end
