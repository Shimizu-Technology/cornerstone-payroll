# frozen_string_literal: true

module LocalProd
  # Pre-recording check for a walkthrough video (ops/local-prod/walkthrough_check.sh):
  # the pay run the video uses must not be on a payment release hold. Read-only:
  # each read runs in a READ ONLY transaction that always rolls back, inside
  # the tenant scope, through the existing PayrollSourceFreshness.release_blocker.
  #
  # The run is the company's latest (or the given pay date's) reportable
  # committed regular payroll: regular cycle, regular purpose, not a parallel
  # run, never voided. Prints one RUN line and, when a run is found, one HOLD
  # line. Returns 0 when the run is not held, 1 when it is held or missing.
  class WalkthroughCheck
    def initialize(company_key:, pay_date: nil, out: $stdout)
      @company_key = company_key
      @pay_date = pay_date
      @out = out
    end

    def call
      company = TenantScope.as_system(reason: "Find the walkthrough company") do
        read_only { Company.demo.find_by("test_workspace_manifest ->> 'demo_fixture_key' = ?", @company_key) }
      end
      unless company
        @out.puts "RUN missing company=#{@company_key}"
        return 1
      end

      TenantScope.with_company(company.id) { read_only { check(company) } }
    end

    private

    def check(company)
      period = runs(company).order(:pay_date, :id).last
      unless period
        @out.puts "RUN missing company=#{@company_key} pay_date=#{@pay_date || 'latest'} (no committed regular pay run)"
        return 1
      end

      paper = period.payroll_items.financially_reportable.not_voided
        .where(payment_delivery_method: "paper_check").where("net_pay > 0").count
      @out.puts "RUN company=#{@company_key} company_id=#{company.id} pay_period=#{period.id} " \
                "period=#{period.start_date}..#{period.end_date} pay_date=#{period.pay_date} paper_checks=#{paper}"
      blocker = PayrollSourceFreshness.release_blocker(period)
      @out.puts "HOLD #{blocker || 'none'}"
      blocker ? 1 : 0
    end

    def runs(company)
      scope = PayPeriod.reportable_committed.regular_cycle
        .where(company_id: company.id, run_purpose: "regular", parallel_run: false)
      @pay_date ? scope.where(pay_date: @pay_date) : scope
    end

    # A READ ONLY transaction that always rolls back. Inside an already open
    # transaction (a spec), a savepoint can't change the access mode, so it
    # only rolls back.
    def read_only
      result = nil
      outermost = !ActiveRecord::Base.connection.transaction_open?
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY") if outermost
        result = yield
        raise ActiveRecord::Rollback
      end
      result
    end
  end
end
