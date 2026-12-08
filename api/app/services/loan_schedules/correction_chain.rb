# frozen_string_literal: true

module LoanSchedules
  # A correction run's source_pay_period_id chain (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
  # §4.1, §4.2 step 3). Reopening a correction run makes a correction of a
  # correction, so the run a chain stands in for is its root: the first
  # ancestor with no source. Each walk is bounded by MAX_DEPTH, stays in the
  # run's company and stops at a repeated run, so a damaged chain ends instead
  # of looping; a chain that doesn't reach a root has none.
  module CorrectionChain
    MAX_DEPTH = 25

    module_function

    # The run's ancestors, nearest first (its source, that run's source, ...).
    def ancestor_ids(pay_period)
      return [] unless pay_period.source_pay_period_id

      sql = <<~SQL.squish
        WITH RECURSIVE chain(id, source_id, depth, path) AS (
          SELECT p.id, p.source_pay_period_id, 1, ARRAY[:run_id::bigint, p.id]
            FROM pay_periods p WHERE p.id = :source_id AND p.id <> :run_id AND p.company_id = :company_id
          UNION ALL
          SELECT p.id, p.source_pay_period_id, c.depth + 1, c.path || p.id
            FROM chain c JOIN pay_periods p ON p.id = c.source_id AND p.company_id = :company_id
            WHERE c.depth < :max_depth AND NOT p.id = ANY(c.path)
        )
        SELECT id FROM chain ORDER BY depth
      SQL
      PayPeriod.connection.select_values(PayPeriod.sanitize_sql_array([
        sql, { run_id: pay_period.id || 0, source_id: pay_period.source_pay_period_id, company_id: pay_period.company_id,
               max_depth: MAX_DEPTH }
      ])).map(&:to_i)
    end

    # The root run of one correction run, or nil.
    def root(pay_period)
      return unless pay_period.correction_status == "correction"

      roots(pay_period.company_id, ids: [ pay_period.id ])[pay_period.id]
    end

    # { correction run id => root PayPeriod } for the company's correction
    # runs (or the ids given). A chain without a root within MAX_DEPTH, or
    # with a repeated run, is left out.
    def roots(company_id, ids: nil)
      filter = ids ? "AND p.id IN (:ids)" : ""
      sql = <<~SQL.squish
        WITH RECURSIVE chain(id, ancestor_id, depth, path) AS (
          SELECT p.id, p.source_pay_period_id, 1, ARRAY[p.id]
            FROM pay_periods p
            WHERE p.company_id = :company_id AND p.correction_status = 'correction'
              AND p.source_pay_period_id IS NOT NULL #{filter}
          UNION ALL
          SELECT c.id, a.source_pay_period_id, c.depth + 1, c.path || a.id
            FROM chain c JOIN pay_periods a ON a.id = c.ancestor_id AND a.company_id = :company_id
            WHERE a.source_pay_period_id IS NOT NULL AND c.depth < :max_depth AND NOT a.id = ANY(c.path)
        )
        SELECT DISTINCT ON (c.id) c.id, c.ancestor_id
          FROM chain c
          ORDER BY c.id, c.depth DESC
      SQL
      pairs = PayPeriod.connection.select_rows(PayPeriod.sanitize_sql_array([
        sql, { company_id: company_id, ids: Array(ids).presence || [ 0 ], max_depth: MAX_DEPTH }
      ])).map { |id, ancestor_id| [ id.to_i, ancestor_id&.to_i ] }
      runs = PayPeriod.where(company_id: company_id, id: pairs.map(&:last).compact).index_by(&:id)
      pairs.each_with_object({}) do |(id, ancestor_id), result|
        root = runs[ancestor_id]
        # The deepest row reached a run with no source, or the walk stopped.
        result[id] = root if root && root.source_pay_period_id.nil?
      end
    end
  end
end
