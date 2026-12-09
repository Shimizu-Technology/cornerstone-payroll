# frozen_string_literal: true

# Saved hours report exports (p2.05) are evidence: the bytes a reviewer
# downloaded, their checksum and the totals they showed. A later correction
# makes an export stale; it never rewrites or removes it. Installed by the
# migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql.
module TimekeepingHoursReportExportGuards
  TABLES = %w[timekeeping_hours_report_exports].freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_hours_report_exports() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Saved hours report exports are append-only evidence and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_hours_report_exports_append_only ON timekeeping_hours_report_exports;
      CREATE TRIGGER timekeeping_hours_report_exports_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_hours_report_exports
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_hours_report_exports();

      DROP TRIGGER IF EXISTS timekeeping_hours_report_exports_no_truncate ON timekeeping_hours_report_exports;
      CREATE TRIGGER timekeeping_hours_report_exports_no_truncate
        BEFORE TRUNCATE ON timekeeping_hours_report_exports
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_hours_report_exports();
    SQL
  end
end
