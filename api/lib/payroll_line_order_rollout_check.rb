# frozen_string_literal: true

require "json"

# Read-only gate for the fixed line order (#1334). Deduction and field-entry
# lines now read in id order; before, they read in physical (ctid) order. A
# paycheck whose rows sit out of id order prints its lines, and later YTD rows
# built from it, in a new order after the deploy. This lists every saved
# record that would then disagree with a fresh render:
#
#   reordered     paychecks whose rows in ctid order differ from id order
#   ytd_dependent later paychecks (same company, employee and calendar year,
#                 same-day periods by id) whose YTD rows add those paychecks up
#   posted_stubs  posted employee pay stubs with a stored facts fingerprint,
#                 which the posting sweep would reissue as a correction
#   checks        undelivered checks (delivery matched on the CURRENT check
#                 number) that are printed, prepared or in a check package
#
# Blocking: any posted stub, or any unprinted check in a package or marked
# prepared (Mark delivered re-checks its sealed digest). A printed check is not
# blocking: Mark delivered short-circuits on check_printed_at.
#
# Self-contained (SQL only) so it can run on a server whose deployed code
# predates this file: see docs/runbooks/PAYROLL_LINE_ORDER_ROLLOUT.md.
class PayrollLineOrderRolloutCheck
  NAME = "payroll:line_order_rollout_check"

  # Exit status 1 when anything blocks the deploy.
  def self.cli(io: $stdout)
    report = new.run
    io.puts JSON.pretty_generate(report)
    report[:clean] ? 0 : 1
  end

  def run
    connection = ActiveRecord::Base.connection
    report = nil
    options = connection.transaction_open? ? { requires_new: true } : { isolation: :repeatable_read }
    connection.transaction(**options) do
      connection.execute("SET TRANSACTION READ ONLY")
      raise "#{NAME}: transaction is not read-only" unless connection.select_value("SELECT current_setting('transaction_read_only')") == "on"

      report = build(connection)
      raise ActiveRecord::Rollback
    end
    report
  end

  private

  def build(connection)
    reordered = rows(connection, REORDERED_SQL).group_by { |row| row["payroll_item_id"] }
      .transform_values { |list| list.map { |row| row["source"] }.sort }
    dependents = reordered.empty? ? {} : rows(connection, DEPENDENTS_SQL, reordered.keys)
      .group_by { |row| row["payroll_item_id"] }.transform_values { |list| list.map { |row| row["source_id"] }.sort }
    affected = (reordered.keys | dependents.keys).sort
    items = affected.empty? ? {} : rows(connection, ITEMS_SQL, affected).index_by { |row| row["id"] }
    stubs = affected.empty? ? {} : rows(connection, POSTED_STUBS_SQL, affected).group_by { |row| row["payroll_item_id"] }
      .transform_values { |list| list.map { |row| row["id"] }.sort }
    runs = affected.empty? ? {} : rows(connection, RUNS_SQL, affected).group_by { |row| row["payroll_item_id"] }

    entries = affected.map do |id|
      item = items.fetch(id)
      check = check_state(item, runs.fetch(id, []))
      {
        payroll_item_id: id,
        company_id: item["company_id"],
        pay_period_id: item["pay_period_id"],
        reordered: reordered.fetch(id, []),
        ytd_depends_on: dependents.fetch(id, []),
        posted_stub_document_ids: stubs.fetch(id, []),
        check: check,
        blocking: stubs.key?(id) || !!check&.fetch(:blocking),
        recommendation: recommendation(stubs.fetch(id, []), check)
      }
    end
    blocking = entries.select { |entry| entry[:blocking] }
    {
      check: NAME,
      database: connection.current_database,
      transaction_read_only: true,
      clean: blocking.empty?,
      counts: {
        reordered: reordered.size,
        ytd_dependent: dependents.size,
        posted_stubs: entries.sum { |entry| entry[:posted_stub_document_ids].size },
        undelivered_checks: entries.count { |entry| entry[:check] },
        blocking_checks: entries.count { |entry| entry[:check]&.fetch(:blocking) },
        blocking: blocking.size
      },
      ids: {
        reordered: reordered.keys.sort,
        ytd_dependent: dependents.keys.sort,
        posted_stub_payroll_item_ids: entries.reject { |entry| entry[:posted_stub_document_ids].empty? }.map { |entry| entry[:payroll_item_id] },
        undelivered_check_payroll_item_ids: entries.select { |entry| entry[:check] }.map { |entry| entry[:payroll_item_id] },
        blocking: blocking.map { |entry| entry[:payroll_item_id] }
      },
      items: entries
    }
  end

  # Nil when nothing saved for this paycheck's check depends on its render.
  def check_state(item, runs)
    return if item["check_number"].nil? || item["voided"] || item["delivered"]

    packaged = runs.any? || item["check_prepared_at"]
    return unless item["check_printed_at"] || packaged

    { printed: !item["check_printed_at"].nil?, prepared: !item["check_prepared_at"].nil?,
      packages: runs.map { |run| { check_print_run_id: run["id"], status: run["status"] } },
      blocking: item["check_printed_at"].nil? }
  end

  def recommendation(stub_ids, check)
    steps = []
    if stub_ids.any?
      steps << "Stop: posted stub document #{stub_ids.join(', ')} would be reissued as a correction with an employee notice. " \
        "Do not deploy until the lead decides how to handle it."
    end
    if check&.fetch(:blocking)
      steps << "Stop: this unprinted check is in a package or marked prepared, and Mark delivered would ask for a new package. " \
        "Print and record it before the deploy, or plan to generate a new package for it after the deploy before marking it delivered."
    elsif check
      steps << "No action: printed, not delivered. Mark delivered accepts a printed check without re-checking the package."
    end
    steps << "No action: nothing saved depends on this paycheck's line order." if steps.empty?
    steps.join(" ")
  end

  def rows(connection, sql, ids = nil)
    if ids
      ids = ids.map { |id| Integer(id) }
      sql = sql.gsub(":id_strings", ids.map { |id| "'#{id}'" }.join(",")).gsub(":ids", ids.join(","))
    end
    connection.select_all(sql).to_a
  end

  REORDERED_SQL = <<~SQL
    SELECT payroll_item_id, 'deductions' AS source FROM payroll_item_deductions GROUP BY payroll_item_id
    HAVING array_agg(id ORDER BY ctid) <> array_agg(id ORDER BY id)
    UNION ALL
    SELECT payroll_item_id, 'field_entries' AS source FROM payroll_item_field_entries GROUP BY payroll_item_id
    HAVING array_agg(id ORDER BY ctid) <> array_agg(id ORDER BY id)
  SQL

  # Mirrors PayrollStatementYtdSources#items without its reportable filters, so
  # it can only list more paychecks than a statement adds up, never fewer.
  DEPENDENTS_SQL = <<~SQL
    SELECT DISTINCT later.id AS payroll_item_id, source.id AS source_id
    FROM payroll_items source
    JOIN pay_periods source_period ON source_period.id = source.pay_period_id
    JOIN payroll_items later ON later.company_id = source.company_id AND later.employee_id = source.employee_id
    JOIN pay_periods later_period ON later_period.id = later.pay_period_id
    WHERE source.id IN (:ids) AND source_period.pay_date IS NOT NULL
      AND date_part('year', COALESCE(later_period.pay_date, CURRENT_DATE)) = date_part('year', source_period.pay_date)
      AND (COALESCE(later_period.pay_date, CURRENT_DATE) > source_period.pay_date OR
        (COALESCE(later_period.pay_date, CURRENT_DATE) = source_period.pay_date AND later_period.id > source_period.id))
  SQL

  ITEMS_SQL = <<~SQL
    SELECT pi.id, pi.company_id, pi.pay_period_id, pi.check_number, pi.voided, pi.check_printed_at, pi.check_prepared_at,
      EXISTS (SELECT 1 FROM check_events ce WHERE ce.payroll_item_id = pi.id AND ce.event_type = 'delivered'
        AND ce.check_number = pi.check_number) AS delivered
    FROM payroll_items pi WHERE pi.id IN (:ids)
  SQL

  POSTED_STUBS_SQL = <<~SQL
    SELECT id, payroll_item_id FROM employee_documents
    WHERE payroll_item_id IN (:ids) AND status = 'posted' AND payroll_facts_sha256 IS NOT NULL
  SQL

  RUNS_SQL = <<~SQL
    SELECT DISTINCT r.id, r.status, (e->>'source_id')::bigint AS payroll_item_id
    FROM check_print_runs r CROSS JOIN LATERAL jsonb_array_elements(r.manifest) e
    WHERE e->>'source_type' = 'payroll_item' AND e->>'source_id' IN (:id_strings)
    ORDER BY r.id
  SQL
end
