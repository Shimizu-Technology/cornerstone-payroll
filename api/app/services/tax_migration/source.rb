# frozen_string_literal: true

module TaxMigration
  # The read-only view of a cornerstone-tax database snapshot that the
  # migration reads (#994). An adapter only ever answers rows; it has no write
  # method, and the migrator never asks for one. Tests and rehearsals feed
  # MemorySource (the synthetic fixture); the p4.07 rehearsal plugs in a
  # read-only PostgreSQL snapshot behind the same two methods.
  #
  # Rows are frozen Hashes with String keys, in id order.
  class Source
    # The 23 cornerstone-tax tables Phase 4 migrates (spec section 6): Tables
    # 1-12 are TablesOneToTwelve's, 13-22 TablesThirteenToTwentyTwo's and
    # users LegacyUsers'.
    MIGRATED_TABLES = %w[
      clients client_contacts dependents service_types service_tasks client_service_types workflow_stages tax_returns
      income_sources workflow_events documents intake_submissions
      operation_templates operation_template_tasks client_operation_assignments operation_cycles operation_tasks
      daily_tasks transmittals notifications settings audit_logs users
    ].freeze
    # The other 8 belong to payroll-timekeeping-aire-move and are never
    # migrated here; a snapshot may still carry them.
    TIMEKEEPING_TABLES = %w[
      report_exports schedule_time_presets schedules time_categories time_entries time_entry_allocations
      time_entry_breaks time_period_locks
    ].freeze
    TABLES = (MIGRATED_TABLES + TIMEKEEPING_TABLES).freeze

    def rows(_table)
      raise NotImplementedError
    end

    # Whether the snapshot has the table at all (rows answers none for a
    # missing timekeeping table).
    def table?(_table)
      raise NotImplementedError
    end

    # The row with this id, or nil.
    def find(table, id)
      return nil if id.nil?

      (@indexes ||= {})[table] ||= rows(table).index_by { |row| row.fetch("id") }
      @indexes[table][Integer(id)]
    end

    def count(table)
      rows(table).size
    end

    private

    def known_table!(table)
      raise SourceError, "Unknown cornerstone-tax table: #{table}" unless TABLES.include?(table.to_s)

      table.to_s
    end
  end
end
