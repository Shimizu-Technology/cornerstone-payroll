# frozen_string_literal: true

require "rails_helper"

# AP-8: proof that rehearsing a real company's final pay never writes payroll.
# The full lifecycle runs while every SQL statement is recorded, PostgreSQL's
# own per-table write counters are compared (so a write made by a trigger would
# show too), and the final payroll is compared before and after.
RSpec.describe Timekeeping::FinalPayRehearsal, "on a real company, writes no payroll" do
  include NativeTimePayFixture
  include FinalPayRealCompanyHelpers
  include ActiveSupport::Testing::TimeHelpers

  REHEARSAL_WRITE_TABLES = %w[audit_logs timekeeping_final_pay_rehearsal_events timekeeping_final_pay_rehearsals].freeze
  # Named on purpose; the rest of the payroll and disbursement tables are
  # covered by the only-these-tables checks.
  PAYROLL_TABLES = %w[pay_periods payroll_items checks non_employee_checks payments direct_deposits payroll_time_allocations
    payroll_item_earnings payroll_item_deductions check_events direct_deposit_payment_confirmations payroll_liability_entries
    employee_ytd_totals company_ytd_totals employee_loans loan_transactions daily_time_records timekeeping_shifts employees].freeze
  WRITE_SQL = /\b(?:INSERT\s+INTO|UPDATE(?!\s+OF\b)|DELETE\s+FROM|TRUNCATE(?:\s+TABLE)?|MERGE\s+INTO|COPY)\s+(?:ONLY\s+)?(?:"?public"?\.)?"?([a-z_0-9]+)"?/i

  let(:connection) { ActiveRecord::Base.connection }
  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) { real_final_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  around do |example|
    travel_to(guam.local(2026, 12, 20, 9)) { example.run }
  end

  before { ensure_verified_test_tax_years(2026) }

  # Row locks aren't writes, so "FOR UPDATE" is dropped before matching.
  def written_tables(statements)
    statements.flat_map { |sql| sql.gsub(/\bFOR\s+(?:NO\s+KEY\s+)?UPDATE\b/i, "").scan(WRITE_SQL).flatten }.map(&:downcase).uniq.sort
  end

  def write_counters
    connection.select_rows("SELECT relname, n_tup_ins + n_tup_upd + n_tup_del FROM pg_stat_xact_user_tables").to_h
  end

  # The exact stored text of each row plus its physical address, which moves on any UPDATE.
  def stored_rows(table, scope)
    connection.select_rows("SELECT ctid::text, to_jsonb(t)::text FROM #{table} t WHERE #{scope} ORDER BY id")
  end

  it "recognises a payroll write when there is one" do
    expect(written_tables([ 'UPDATE "pay_periods" SET "status" = $1', "INSERT INTO public.checks (id) VALUES (1)", "SELECT 1 FROM payroll_items FOR UPDATE",
      'SELECT * FROM "pay_periods" LIMIT 1 FOR NO KEY UPDATE' ])).to eq(%w[checks pay_periods])
  end

  it "runs preview, create, delivery, dispute, both notices, conceded payment and resolution without touching payroll" do
    turn_real_phone_clock_on!(company, admin)
    turn_module_on!(company, admin, ModuleSwitch::CUTOFF_CONTROLS_KEY)
    turn_module_on!(company, admin)
    (ana, ben), run = separated_workers_on_final_run!(company, admin, %w[Ana Ben])
    expect(company).not_to be_demo

    snapshot = lambda do
      { pay_period: run.class.find(run.id).attributes, items: PayrollItem.where(pay_period_id: run.id).order(:id).map(&:attributes),
        stored_period: stored_rows("pay_periods", "company_id = #{company.id}"), stored_items: stored_rows("payroll_items", "company_id = #{company.id}"),
        stored_allocations: stored_rows("payroll_time_allocations", "company_id = #{company.id}") }
    end
    statements = []
    recorder = ->(*, payload) { statements << payload[:sql] }
    service = described_class.new(company: company, actor: admin)
    at = guam.local(2026, 12, 14, 10).iso8601
    steps = []

    TenantScope.with_company(company.id) do
      before = ActiveRecord::Base.uncached { snapshot.call }
      expect(before[:items].size).to eq(2)
      expect(before[:stored_allocations].size).to eq(10)
      counters = write_counters

      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        steps << service.preview(employee_id: ana.id, effective_date: "2026-12-11", separation_kind: "discharge")["rehearsal_only"]
        anas = service.create!(employee_id: ana.id, pay_period_id: run.id, separation_kind: "discharge").rehearsal
        steps << anas.status
        steps << service.record_delivery!(rehearsal_id: anas.id, employee_id: ana.id, method: "paper_check", delivered_at: at, reference: "CHK-1042").status

        bens = service.create!(employee_id: ben.id, pay_period_id: run.id, separation_kind: "discharge").rehearsal
        target = { rehearsal_id: bens.id, employee_id: ben.id }
        steps << service.open_dispute!(**target, total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true).status
        %w[worker director_of_labor].each { |recipient| service.record_notice!(**target, recipient: recipient, recorded_at: at, reference: "Letter #{recipient}") }
        service.record_conceded_payment!(**target, amount_cents: 80_000, method: "direct_deposit", delivered_at: at, reference: "DD-2001", unconditional: true)
        steps << service.resolve!(**target, resolution_kind: "paid_in_full", note: "Remaining wages paid after review", reference: "Case 55").status
      end

      after = ActiveRecord::Base.uncached { snapshot.call }
      expect(steps).to eq([ true, "calculated", "delivered", "disputed_open", "resolved" ])
      expect(TimekeepingFinalPayRehearsalEvent.where(company_id: company.id).count).to eq(8)

      # 1. Statements the application sent.
      expect(statements.size).to be > 50
      expect(written_tables(statements) & PAYROLL_TABLES).to eq([])
      expect(written_tables(statements)).to eq(REHEARSAL_WRITE_TABLES)
      # 2. Rows PostgreSQL wrote, triggers included.
      changed = write_counters.reject { |table, count| counters.fetch(table, 0) == count }.keys.sort
      expect(changed).to eq(REHEARSAL_WRITE_TABLES)
      # 3. The payroll itself, updated_at and lock_version included, byte for byte.
      expect(after).to eq(before)
    end
  end
end
