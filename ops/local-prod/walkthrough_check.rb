# frozen_string_literal: true

# Pre-recording check for a walkthrough video: the pay run it uses must not be
# on a payment release hold. Read-only (a READ ONLY transaction, rolled back),
# read as payroll_app in the company's tenant context through the existing
# PayrollSourceFreshness.release_blocker. walkthrough_check.sh runs it with
# staff.env. Prints one RUN line and one HOLD line; exits 1 when the run is
# held, missing or not committed.
#
#   rails runner walkthrough_check.rb [COMPANY_FIXTURE_KEY] [PAY_DATE]
#
# COMPANY_FIXTURE_KEY defaults to fixtures.json's timekeeping company
# (harbor-finch-kitchen); PAY_DATE (YYYY-MM-DD) defaults to its latest
# committed regular pay run.
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read).fetch("timekeeping")
key = ARGV[0].presence || fixtures.fetch("company")
pay_date = ARGV[1].presence && Date.iso8601(ARGV[1])

# Inside the tenant scope, a READ ONLY transaction that always rolls back.
read_only = lambda do |&block|
  result = nil
  ActiveRecord::Base.transaction do
    ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
    result = block.call
    raise ActiveRecord::Rollback
  end
  result
end

company = TenantScope.as_system(reason: "Find the walkthrough company") do
  read_only.call { Company.demo.find_by("test_workspace_manifest ->> 'demo_fixture_key' = ?", key) }
end
abort "RUN missing company=#{key}" unless company

held = TenantScope.with_company(company.id) do
  read_only.call do
    runs = PayPeriod.where(company_id: company.id, status: "committed", run_purpose: "regular")
    runs = runs.where(pay_date: pay_date) if pay_date
    period = runs.order(:pay_date, :id).last
    if period.nil?
      puts "RUN missing company=#{key} pay_date=#{pay_date || 'latest'} (no committed regular pay run)"
      next true
    end

    paper = period.payroll_items.where(payment_delivery_method: "paper_check").where("net_pay > 0").count
    puts "RUN company=#{key} company_id=#{company.id} pay_period=#{period.id} " \
         "period=#{period.start_date}..#{period.end_date} pay_date=#{period.pay_date} paper_checks=#{paper}"
    blocker = PayrollSourceFreshness.release_blocker(period)
    puts "HOLD #{blocker || 'none'}"
    blocker.present?
  end
end
exit(held ? 1 : 0)
