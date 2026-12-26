# frozen_string_literal: true

# W-F shadow report (design 5.2): for every approved or committed run of every
# company that has ever had Phone clock on or has a clock subject, the payment
# decision today's rule makes (PAYROLL_SOURCE_HOLD_RULE=off) beside the one the
# new rule would make (on). Read-only: it runs in a rolled-back READ ONLY
# transaction, takes no locks, and reports IDs, codes and counts only.
#
# Committed runs: the release decision (PayrollSourceFreshness#release_gate?
# and #verify_for_release!, unlocked). Approved runs: whether commit would be
# allowed, from the status page decision.
class PayrollSourceHoldRuleShadowReport
  REPORTED_CHANGES = %w[hold_removed hold_added code_changed].freeze

  def initialize(company_ids: nil)
    @company_ids = company_ids&.map { |id| Integer(id.to_s, 10) }
  end

  def call
    report = nil
    ActiveRecord::Base.connection_pool.with_connection do |db|
      nested = db.transaction_open?
      db.transaction(requires_new: true) do
        db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY") unless nested
        ActiveRecord::Base.while_preventing_writes { report = build }
        raise ActiveRecord::Rollback
      end
    end
    report
  end

  private

  def build
    runs = []
    companies.each do |company_id|
      TenantScope.with_company(company_id) do
        PayPeriod.where(company_id: company_id, status: %w[approved committed]).order(:id).each do |run|
          runs << compare(run)
        end
      end
    end
    counts = Hash.new(0)
    runs.each do |row|
      counts[row["change"]] += 1
      counts["on_#{row['on_code']}"] += 1 if row["on_code"]
    end
    {
      "setting" => PayrollSourceFreshness.hold_rule,
      "companies_checked" => companies.size,
      "runs_checked" => runs.size,
      "counts" => counts.sort.to_h,
      # Runs whose decision differs, plus every run the new rule holds for a
      # missing record of native pay (expected: none).
      "runs" => runs.select do |row|
        REPORTED_CHANGES.include?(row["change"]) || row["on_code"] == "payroll_source_missing_seal"
      end
    }
  end

  def companies
    @companies ||= TenantScope.as_system(reason: "payroll_source_hold_rule_shadow_report") do
      switched = CompanyModuleSwitch.where(key: ModuleSwitch::PHONE_CLOCK_KEY).distinct.pluck(:company_id)
      subjects = TimekeepingClockSubject.distinct.pluck(:company_id)
      ids = (switched + subjects).uniq.sort
      @company_ids ? ids & @company_ids : ids
    end
  end

  def compare(run)
    off_code = decide(run, "off")
    on_code = decide(run, "on")
    change = if off_code == on_code then "unchanged"
    elsif on_code.nil? then "hold_removed"
    elsif off_code.nil? then "hold_added"
    else "code_changed"
    end
    {
      "company_id" => run.company_id,
      "pay_period_id" => run.id,
      "status" => run.status,
      "run_purpose" => run.run_purpose,
      "off_code" => off_code,
      "on_code" => on_code,
      "change" => change
    }
  end

  # The code that holds the run under that rule, or nil.
  def decide(run, rule)
    freshness = PayrollSourceFreshness.new(run, hold_rule: rule)
    if run.committed?
      return unless freshness.release_gate?

      freshness.verify_for_release!
      nil
    else
      status = freshness.status_payload
      return if status["applies"] == false || status["commit_allowed"]

      status["code"] || status["state"]
    end
  rescue PayrollSourceFreshness::StaleError => e
    e.code
  end
end
