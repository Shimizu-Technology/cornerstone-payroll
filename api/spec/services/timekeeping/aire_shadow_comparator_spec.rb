# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe Timekeeping::AireShadowComparator do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:actor) { create(:user, company: company, name: "OP-1") }
  let(:period) do
    week = CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0,
      timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: actor, confirmed_at: Time.current, notes: "Synthetic workweek", effective_on: Date.new(2020, 1, 1))
    create(:pay_period, company: company, company_workweek: week, start_date: Date.new(2024, 1, 1),
      end_date: Date.new(2024, 1, 15), pay_date: Date.new(2024, 1, 22))
  end
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let(:employee) do
    # No filing identity is required to exercise the historical calculator.
    row = build(:employee, company: company, department: create(:department, company: company), first_name: "W",
      last_name: "71", ssn_encrypted: nil, address_line1: nil, city: nil, state: nil, zip: nil, pay_rate: 20)
    row.save!(validate: false)
    row
  end
  let(:rate) { employee.employee_wage_rates.create!(label: "Flight Hours", rate: 20, is_primary: true) }
  let(:batch_id) { "AIRE-PAY-TEST-007" }
  let(:line) do
    { "source_time_entry_id" => "41", "line_key" => "L1", "source_time_entry_version" => 2,
      "source_kind" => "current", "original_work_date" => "2024-01-02", "original_week_start" => "2023-12-31",
      "category" => { "key" => "other" }, "total_hours" => 8, "regular_hours" => 8, "overtime_hours" => 0 }
  end
  let(:holds) { [] }
  let(:workers) do
    [ { "source_user_id" => "71", "adjustments" => [ line ], "private_field" => "SENSITIVE_SENTINEL",
      "total_hours" => 8, "regular_hours" => 8, "overtime_hours" => 0 } ]
  end
  let(:payload) do
    cutoff = "2024-01-19T07:00:00Z"
    data = { "schema_version" => "2.0", "source" => "aire_services", "batch_id" => batch_id,
      "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601, "cutoff_at" => cutoff,
      "generated_at" => cutoff, "employees" => workers, "exclusions" => holds,
      "issues" => { "missing_category_count" => 0, "negative_adjustment_count" => 0, "pending_approval_count" => 0,
        "denied_approval_count" => 0, "open_clock_count" => 0,
        "pending_overtime_count" => holds.count { |row| row["reason"] == "pending_overtime" },
        "denied_overtime_count" => holds.count { |row| row["reason"] == "denied_overtime" } },
      "summary" => { "employee_count" => workers.length, "adjustment_count" => workers.size, "exclusion_count" => holds.size,
        "total_hours" => 8 * workers.size, "regular_hours" => 8 * workers.size, "overtime_hours" => 0,
        "current_count" => workers.count { |row| row["adjustments"].first["source_kind"] == "current" },
        "carryover_count" => workers.count { |row| row["adjustments"].first["source_kind"] == "carryover" }, "correction_count" => 0 } }
    data["export"] = { "id" => batch_id, "batch_id" => batch_id, "readiness_status" => "finalized",
      "cutoff_at" => cutoff, "finalized_at" => cutoff, "checksum_algorithm" => "SHA-256",
      "checksum_scope" => "payload_without_export", "checksum" => TimeTracking::CanonicalPayload.checksum(data) }
    data
  end

  def prepare_run(delivered: true)
    ensure_verified_test_tax_years(2024)
    TimeTrackingEmployeeMapping.create!(time_tracking_source: source, company: company, employee: employee, source_user_id: "71")
    TimeTrackingCategoryMapping.create!(company: company, time_tracking_source: source, reviewed_by: actor,
      source_category_key: "other", earning_label: "Regular", fallback_earning_label: "Flight Hours",
      import_enabled: true, reason: "Synthetic mapping", evidence: "Fixture only")
    item = build(:payroll_item, employee: employee, pay_period: period, pay_rate: 20, hours_worked: 8,
      holiday_hours: 1, pto_hours: 2, check_number: "C-1", check_printed_at: period.pay_date)
    item.wage_rate_hours = [ { employee_wage_rate_id: rate.id, label: "SENSITIVE_LABEL", rate: 20, active: true,
      source_bucket_key: "B1", source_lines: [ line.slice(*TimeTracking::SourceEarningsConservation::LINE_KEYS) ],
      regular_hours: 8, overtime_hours: 0, holiday_hours: 1, pto_hours: 2 } ]
    item.calculate!
    period.update_columns(status: "committed", committed_at: period.pay_date)
    CheckEvent.create!(payroll_item: item, event_type: "delivered", check_number: "C-1", effective_on: period.pay_date) if delivered
    import = create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
      status: "applied", raw_payload: payload, external_batch_id: batch_id, source_cutoff_at: Time.iso8601(payload["cutoff_at"]),
      external_batch_checksum: payload.dig("export", "checksum"))
    TimeTracking::EntryAllocationRecorder.new(time_tracking_import: import, payroll_item: item, source_employee: workers.first).call
    item.reload
  end

  def compare(**options)
    described_class.new(company: company, pay_period: period, batch_id: batch_id, **options).call
  end

  it "replays both inputs with exact cents, protected leave, stable digest and no writes or notifications" do
    item = prepare_run
    statements = []
    observer = ->(event) { statements << event.payload[:sql] if event.payload[:sql].match?(/\b(INSERT|UPDATE|DELETE|TRUNCATE)\b/i) }
    report = nil
    expect do
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { report = compare }
    end.not_to change { [ ActiveJob::Base.queue_adapter.enqueued_jobs.size, ActionMailer::Base.deliveries.size ] }
    expect(statements.size).to eq(0)
    expect(report.data["comparisons"].reject { |row| row["classification"] == "exact_match" }).to be_empty
    expect(report).to be_ok
    expect(report.json).to eq(compare(payload: payload).json)
    expect(report.json + report.markdown).not_to include("SENSITIVE")
    expect(report.data["report_sha256"]).to eq(Digest::SHA256.hexdigest(JSON.generate(report.data.except("report_sha256"))))
    expect(report.data["delivery"]["paper_checks"]).to eq(1)
    expect(report.data["delivery"]["issued_net"].to_d).to eq(item.net_pay)
    expect(report.data["comparisons"]).to include(hash_including("other_to_flight_hours" => true))
    expect(item.reload.gross_pay).to eq(220)
  end

  it "rejects wrong ownership, uncommitted periods, wrong batches and tampered payloads without leaking input" do
    prepare_run
    expect { compare(company: create(:company)) }.to raise_error(described_class::Refused)
    expect { compare(batch_id: "SENSITIVE") }.to raise_error(described_class::Refused)
    expect { compare(payload: payload.merge("private" => "SENSITIVE")) }.to raise_error(described_class::Refused) do |error|
      expect(error.message).not_to include("SENSITIVE")
      expect(error.cause).to be_nil
    end
    period.update_columns(status: "draft")
    expect { compare }.to raise_error(described_class::Refused)
  end

  it "does not net away cent differences or excess hours" do
    item = prepare_run
    item.update_columns(net_pay: item.net_pay + "0.01".to_d, withholding_tax: item.withholding_tax + 1,
      total_deductions: item.total_deductions - 1, hours_worked: 9)
    item.payroll_item_earnings.find_by!(category: "regular").update_columns(amount: "160.01")
    report = compare
    expect(report).not_to be_ok
    diffs = report.data["comparisons"].select { |row| row["classification"] == "unexplained_diff" }
    expect(diffs.pluck("code")).to include("hours", "earning", "money", "delivery_totals")
    expect(diffs.find { |row| row["code"] == "money" }.dig("differences", "net_pay", "delta")).to eq("-0.01")
  end

  it "requires a batch-bound audit for an unmapped worker and refuses waivers for pay or delivery" do
    workers << workers.first.merge("source_user_id" => "72", "adjustments" => [ line.merge("source_time_entry_id" => "42") ])
    prepare_run
    report = compare
    gap = report.data["comparisons"].find { |row| row["code"] == "unmapped_worker" }
    expect(gap["classification"]).to eq("unexplained_diff")
    exception = { "worker" => gap.fetch("worker"), "reason" => "unmapped_worker",
      "batch_sha256" => report.data.fetch("batch_sha256"), "audit_id" => 81 }
    reviewed = compare(exceptions: [ exception ])
    expect(reviewed).to be_ok
    expect(reviewed.data["counts"]["explained_diff"]).to eq(1)
    %w[money delivery missing_category_mapping].each do |reason|
      expect { compare(exceptions: [ exception.merge("reason" => reason) ]) }.to raise_error(described_class::Refused)
    end
  end

  it "keeps the original carryover date and detects a worksheet linked to another revision" do
    line.merge!("source_kind" => "carryover", "original_work_date" => "2023-12-28", "original_week_start" => "2023-12-24")
    item = prepare_run
    expect(compare).to be_ok
    worksheet = item.custom_columns_data.deep_dup
    worksheet.fetch("wage_rate_hours").sole.fetch("source_lines").sole["source_time_entry_version"] = 3
    item.update_columns(custom_columns_data: worksheet)
    expect(compare).not_to be_ok
  end

  %w[pending_overtime denied_overtime].each do |reason|
    it "includes #{reason} in projected gross and blocks acceptance" do
      holds << { "reason" => reason, "source_time_entry_id" => "42", "source_user_id" => "71",
        "original_work_date" => "2024-01-05", "held_total_hours" => 2, "held_regular_hours" => 0,
        "held_overtime_hours" => 2, "category" => { "key" => "other" } }
      prepare_run
      report = compare
      expect(report).not_to be_ok
      expect(report.data["comparisons"].pluck("code")).to include("worked_overtime_held")
      money = report.data["comparisons"].find { |row| row["code"] == "money" }
      expect(money.dig("differences", "gross_pay", "delta")).to eq("60.0")
    end
  end

  it "binds interval evidence to the revision and catches a missing meal deduction" do
    prepare_run
    fact = { "source_time_entry_id" => "41", "version" => 2, "line_key" => "L1",
      "in" => "2024-01-02T08:00:00+10:00", "out" => "2024-01-02T16:00:00+10:00",
      "breaks" => [ { "in" => "2024-01-02T12:00:00+10:00", "out" => "2024-01-02T12:30:00+10:00",
        "fully_relieved" => true, "type" => "unpaid_meal" } ] }
    expect(compare(shifts: [ fact ])).not_to be_ok
    fact["breaks"].first["fully_relieved"] = false
    expect(compare(shifts: [ fact ])).to be_ok
    expect { compare(shifts: [ fact.merge("version" => 1) ]) }.to raise_error(described_class::Refused)
  end

  it "does not count a printed, stale, or voided check as issued" do
    item = prepare_run(delivered: false)
    expect(compare.data["delivery"]["paper_checks"]).to eq(0)
    CheckEvent.insert!({ payroll_item_id: item.id, company_id: company.id, event_type: "delivered",
      check_number: "C-0", effective_on: period.pay_date })
    CheckEvent.insert!({ payroll_item_id: item.id, company_id: company.id, event_type: "replaced",
      check_number: "C-1", effective_on: period.pay_date })
    report = compare
    expect(report).not_to be_ok
    expect(report.data["delivery"]).to include("paper_checks" => 0, "replacements" => 1)
    item.update_columns(voided: true)
    expect(compare.data["delivery"]).to include("paper_checks" => 0, "voided" => 1)
  end

  it "requires direct deposit settlement, with no transfer reference in the report" do
    item = prepare_run(delivered: false)
    item.update_columns(check_number: nil, payment_delivery_method: "direct_deposit")
    expect(compare).not_to be_ok
    DirectDepositPaymentConfirmation.insert!({ payroll_item_id: item.id, company_id: company.id, user_id: actor.id,
      settled_on: period.pay_date, bank_reference: "SENSITIVE_REFERENCE" })
    report = compare
    expect(report).to be_ok
    expect(report.data["delivery"]["direct_deposits"]).to eq(1)
    expect(report.json).not_to include("SENSITIVE")
  end

  it "refuses writes and blocks outbound instrumentation before the adapter runs" do
    prepare_run
    expect do
      described_class::ReadOnly.run { PayPeriod.where(id: period.id).update_all(status: "draft") }
    end.to raise_error(ActiveRecord::ReadOnlyError)
    expect(period.reload).to be_committed
    %w[enqueue.active_job enqueue_at.active_job deliver.action_mailer].each do |name|
      sent = false
      expect do
        described_class::ReadOnly.run { ActiveSupport::Notifications.instrument(name) { sent = true } }
      end.to raise_error(described_class::Refused)
      expect(sent).to be(false)
    end
  end

  it "executes each deterministic rehearsal through native policy" do
    results = described_class::Rehearsal.call
    expect(results.size).to eq(9)
    expect(results.values).to all(be(true))
    expect(described_class::Rehearsal.call).to eq(results)
  end

  it "catches a misclassified final hour and resets the threshold on Sunday" do
    sunday = Date.new(2024, 1, 7)
    week = described_class::Policy.week(sunday => 8.to_d, (sunday + 1) => 8.to_d, (sunday + 2) => 8.to_d,
      (sunday + 3) => 8.to_d, (sunday + 4) => 8.to_d, (sunday + 6) => 1.to_d)
    expect(week.fetch(sunday + 6)).to eq(1)
    expect(described_class::Policy.week((sunday + 7) => 8.to_d).values).to eq([ 0 ])
  end

  it "counts only current and timely evidence" do
    item = prepare_run(delivered: false)
    CheckEvent.insert!({ payroll_item_id: item.id, company_id: company.id, event_type: "delivered",
      check_number: "C-1", effective_on: period.pay_date + 1 })
    report = compare
    expect(report).not_to be_ok
    expect(report.data["delivery"]["paper_checks"]).to eq(1)
  end

  it "requires a separately configured double-time rate" do
    line["category"] = { "key" => "double_time" }
    prepare_run
    row = compare.data["comparisons"].find { |entry| entry["code"] == "double_time" }
    expect(row["classification"]).to eq("unexplained_diff")
  end

  describe "an unmatched payroll worker" do
    # Defaults mirror a real salaried, non-clocked paycheck: a schedule item with nominal hours, explicit zero
    # overtime, holiday and PTO hours, no wage-rate buckets and a single salary earning without hours.
    def add_payroll_only_item(trait: :salary, delivered: true, **attributes)
      prepare_run
      other = build(:employee, trait, company: company, department: employee.department, first_name: "SENSITIVE_FIRST",
        last_name: "SENSITIVE_LAST", ssn_encrypted: nil, address_line1: "SENSITIVE_ADDRESS", city: nil, state: nil, zip: nil)
      other.save!(validate: false)
      item = build(:payroll_item, { employee: other, pay_period: period, employment_type: other.employment_type,
        pay_rate: other.pay_rate, hours_worked: 88.0, overtime_hours: 0.0, holiday_hours: 0.0, pto_hours: 0.0,
        timekeeping_source: "schedule", check_number: "C-2", check_printed_at: period.pay_date }.merge(attributes))
      period.update_columns(status: "draft")
      item.calculate!
      period.update_columns(status: "committed", committed_at: period.pay_date)
      if delivered
        CheckEvent.create!(payroll_item: item, event_type: "delivered", check_number: "C-2",
          effective_on: delivered == :late ? period.pay_date + 1 : period.pay_date)
      end
      [ other, item.reload ]
    end

    def finding(report, code)
      report.data["comparisons"].find { |row| row["code"] == code }
    end

    def exception_for(report, row, reason: "salaried_non_clocked_worker", **overrides)
      { "worker" => row.fetch("worker"), "reason" => reason, "batch_sha256" => report.data.fetch("batch_sha256"),
        "audit_id" => 91 }.merge(overrides.transform_keys(&:to_s))
    end

    def expect_payroll_only(other)
      report = compare
      row = finding(report, "payroll_only_worker")
      expect(row).to include("worker" => "P#{other.id}", "classification" => "unexplained_diff")
      expect(finding(report, "salaried_non_clocked_worker")).to be_nil
      expect { compare(exceptions: [ exception_for(report, row) ]) }.to raise_error(described_class::Refused)
      expect { compare(exceptions: [ exception_for(report, row, reason: "payroll_only_worker") ]) }
        .to raise_error(described_class::Refused)
    end

    it "fails closed for the real salaried schedule shape until an audit is declared, without exposing identity" do
      other, item = add_payroll_only_item
      expect(item.hours_worked).to eq(88)
      expect(item.payroll_item_earnings.map { |row| [ row.category, row.hours ] }).to eq([ [ "salary", nil ] ])
      report = compare
      row = finding(report, "salaried_non_clocked_worker")
      expect(row).to include("worker" => "P#{other.id}", "item_id" => item.id, "classification" => "unexplained_diff")
      expect(finding(report, "payroll_only_worker")).to be_nil
      expect(report).not_to be_ok

      reviewed = compare(exceptions: [ exception_for(report, row) ])
      expect(finding(reviewed, "salaried_non_clocked_worker")).to include("classification" => "explained_diff", "audit_id" => 91)
      expect(reviewed.data["counts"]["unexplained_diff"]).to eq(0)
      expect(reviewed).to be_ok
      expect(reviewed.data["workers"]["P#{other.id}"]).to eq("explained_diff")
      [ report, reviewed ].each { |result| expect(result.json + result.markdown).not_to include("SENSITIVE") }
    end

    it "accepts a blank timekeeping source and a salary calculation snapshot" do
      _other, item = add_payroll_only_item(timekeeping_source: nil)
      expect(item.calculation_context_snapshot.dig("employee", "employment_type")).to eq("salary")
      expect(finding(compare, "salaried_non_clocked_worker")).to be_present
    end

    { "missing" => false, "late" => :late }.each do |label, delivered|
      it "still verifies delivery for the salaried worker when delivery is #{label}" do
        add_payroll_only_item(delivered: delivered)
        report = compare
        reviewed = compare(exceptions: [ exception_for(report, finding(report, "salaried_non_clocked_worker")) ])
        expect(reviewed).not_to be_ok
        expect(reviewed.data["comparisons"].select { |row| row["code"] == "delivery" }.pluck("classification"))
          .to include("unexplained_diff")
      end
    end

    it "rejects invalid audit ids and exceptions for another worker or batch" do
      other, = add_payroll_only_item
      report = compare
      row = finding(report, "salaried_non_clocked_worker")
      [ 0, -1, 1.5, "91", nil ].each do |audit|
        expect { compare(exceptions: [ exception_for(report, row, audit_id: audit) ]) }.to raise_error(described_class::Refused)
      end
      expect { compare(exceptions: [ exception_for(report, row, worker: "P#{other.id + 1}") ]) }.to raise_error(described_class::Refused)
      expect { compare(exceptions: [ exception_for(report, row, batch_sha256: "0" * 64) ]) }.to raise_error(described_class::Refused)
      expect { compare(exceptions: [ exception_for(report, row), exception_for(report, row) ]) }.to raise_error(described_class::Refused)
    end

    it "keeps an hourly worker payroll-only and refuses an exception" do
      other, = add_payroll_only_item(trait: :hourly)
      expect_payroll_only(other)
    end

    it "keeps a contractor payroll-only and refuses an exception" do
      other, = add_payroll_only_item(trait: :contractor)
      expect_payroll_only(other)
    end

    it "keeps a salaried worker with an AIRE mapping payroll-only" do
      other, = add_payroll_only_item
      TimeTrackingEmployeeMapping.create!(time_tracking_source: source, company: company, employee: other, source_user_id: "98")
      expect_payroll_only(other)
    end

    context "with an allocation for the worker" do
      def allocate(item, other, source_user_id)
        TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: source,
          time_tracking_import: TimeTrackingEntryAllocation.first.time_tracking_import, pay_period: period, payroll_item: item,
          employee: other, source_user_id: source_user_id, source_time_entry_id: "99", line_key: "L1", source_kind: "current",
          original_work_date: Date.new(2024, 1, 2), total_hours: 8, regular_hours: 8, overtime_hours: 0)
      end

      it "keeps the worker payroll-only through the period allocation guard" do
        other, item = add_payroll_only_item
        allocate(item, other, "98")
        allow(TimeTrackingEntryAllocation).to receive(:exists?).and_call_original
        expect_payroll_only(other)
      end

      it "is caught by the in-memory guard when the database lookup is blind" do
        other, item = add_payroll_only_item
        allocate(item, other, "98")
        allow(TimeTrackingEntryAllocation).to receive(:exists?).and_return(false)
        expect_payroll_only(other)
      end

      it "is caught by the database guard when a matched worker already consumed the allocation" do
        other, item = add_payroll_only_item
        allocate(item, other, "71")
        expect_payroll_only(other)
      end
    end

    describe "contradictory evidence" do
      it "rejects an item that was hourly when committed although the employee is now salaried" do
        other, item = add_payroll_only_item
        item.update_columns(employment_type: "hourly")
        expect_payroll_only(other)
      end

      it "rejects an employee who is no longer salaried" do
        other, = add_payroll_only_item
        other.update_columns(employment_type: "hourly")
        expect_payroll_only(other)
      end

      it "rejects compensation in force at period end that is not salary" do
        other, = add_payroll_only_item
        allow_any_instance_of(Employee).to receive(:payroll_compensation_on).and_return(double(employment_type: "hourly"))
        expect_payroll_only(other)
      end

      it "rejects a conflicting calculation snapshot" do
        other, item = add_payroll_only_item
        snapshot = item.calculation_context_snapshot.deep_merge("employee" => { "employment_type" => "hourly" })
        item.update_columns(calculation_context_snapshot: snapshot)
        expect_payroll_only(other)
      end

      it "rejects a present calculation snapshot without a recorded employment type" do
        other, item = add_payroll_only_item
        snapshot = item.calculation_context_snapshot
        item.update_columns(calculation_context_snapshot: snapshot.merge("employee" => snapshot["employee"].except("employment_type")))
        expect(item.reload.calculation_context_snapshot).to be_present
        expect_payroll_only(other)
      end

      it "rejects a present calculation snapshot with a nil employment type" do
        other, item = add_payroll_only_item
        snapshot = item.calculation_context_snapshot
        item.update_columns(calculation_context_snapshot: snapshot.merge("employee" => snapshot["employee"].merge("employment_type" => nil)))
        expect_payroll_only(other)
      end

      it "qualifies with a present calculation snapshot recording salary" do
        _other, item = add_payroll_only_item
        expect(item.calculation_context_snapshot).to be_present
        expect(item.calculation_context_snapshot.dig("employee", "employment_type")).to eq("salary")
        expect(finding(compare, "salaried_non_clocked_worker")).to be_present
      end

      %w[import manual correction_reference production_backfill native_time].each do |origin|
        it "rejects a #{origin} timekeeping source" do
          other, item = add_payroll_only_item
          item.update_columns(timekeeping_source: origin)
          expect_payroll_only(other)
        end
      end

      { "overtime_hours" => 2, "holiday_hours" => 1, "pto_hours" => 1 }.each do |field, value|
        it "rejects nonzero #{field}" do
          other, item = add_payroll_only_item
          item.update_columns(field => value)
          expect_payroll_only(other)
        end
      end

      %w[overtime_hours holiday_hours pto_hours].each do |field|
        it "rejects missing #{field} instead of treating nil as zero" do
          other, item = add_payroll_only_item
          item.update_columns(field => nil)
          expect_payroll_only(other)
        end
      end

      it "rejects salary overtime pay" do
        other, item = add_payroll_only_item
        item.update_columns(overtime_hours: 0)
        allow_any_instance_of(PayrollItem).to receive(:salary_overtime_pay).and_return(10.to_d)
        expect_payroll_only(other)
      end

      it "rejects wage-rate buckets" do
        other, item = add_payroll_only_item
        bucket = { "label" => "Flight Hours", "rate" => 20, "regular_hours" => 8, "active" => true }
        item.update_columns(custom_columns_data: { "wage_rate_hours" => [ bucket ] })
        expect_payroll_only(other)
      end

      it "rejects an hourly earning category" do
        other, item = add_payroll_only_item
        item.payroll_item_earnings.first.update_columns(category: "regular")
        expect_payroll_only(other)
      end

      it "rejects an earning that carries hours" do
        other, item = add_payroll_only_item
        item.payroll_item_earnings.first.update_columns(hours: 8)
        expect_payroll_only(other)
      end

      it "rejects an item with no earnings" do
        other, item = add_payroll_only_item
        item.payroll_item_earnings.delete_all
        expect_payroll_only(other)
      end
    end
  end

  describe "the compare task" do
    let(:task) { Rake::Task["aire_shadow:compare"] }
    let(:settings) do
      { "TEST_DATABASE_URL" => "postgres://localhost:5432/cornerstone_payroll_test_p318_shadow",
        "COMPANY_ID" => company.id.to_s, "PAY_PERIOD_ID" => period.id.to_s, "BATCH_ID" => batch_id }
    end

    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("aire_shadow:compare")
      # CI uses a different test database. Stub just the target probe.
      config = ActiveRecord::Base.connection_db_config
      allow(config).to receive(:configuration_hash).and_return(config.configuration_hash.merge(
        host: "localhost", port: 5432, database: "cornerstone_payroll_test_p318_shadow"))
      db = ActiveRecord::Base.lease_connection
      allow(db).to receive(:select_value).and_call_original
      allow(db).to receive(:select_value).with("SELECT current_database()").and_return("cornerstone_payroll_test_p318_shadow")
    end

    def invoke(env)
      stub_const("ENV", env)
      task.reenable
      task.invoke
    end

    it "refuses missing arguments, write flags and live mail before replay" do
      expect(described_class).not_to receive(:new)
      expect { invoke(settings.except("BATCH_ID")) }.to raise_error(SystemExit).and output(/BATCH_ID/).to_stderr
      %w[WRITE_ENABLED LIVE_MAIL_ENABLED PORTAL_EMAIL_NOTIFICATIONS_ENABLED].each do |flag|
        expect { invoke(settings.merge(flag => "true")) }.to raise_error(SystemExit).and output(/isolated/).to_stderr
      end
      allow(ActionMailer::Base).to receive(:delivery_method).and_return(:smtp)
      expect { invoke(settings) }.to raise_error(SystemExit).and output(/isolated/).to_stderr
    end

    it "prints only JSON on stdout and exits non-zero on a payment hold" do
      prepare_run(delivered: false)
      expect { invoke(settings) }.to raise_error(SystemExit) { |error| expect(error.status).not_to eq(0) }
        .and output(/\A\{.*"report_sha256".*\}\n\z/).to_stdout
        .and output(/AIRE shadow target localhost:5432.*HOLD.*unexplained differences/m).to_stderr
    end

    it "omits input paths and exception text from failures" do
      expect { invoke(settings.merge("SNAPSHOT" => "SENSITIVE_SENTINEL")) }.to raise_error(SystemExit)
        .and output(/\A(?!.*SENSITIVE).*refused/m).to_stderr
    end
  end

  it "accepts only the delivered successor of a voided check" do
    item = prepare_run(delivered: false)
    item.update_columns(replaced_check_number: "C-0")
    %w[voided replaced delivered].each do |event|
      CheckEvent.insert!({ payroll_item_id: item.id, company_id: company.id, event_type: event,
        check_number: event == "voided" ? "C-0" : "C-1", effective_on: period.pay_date })
    end
    report = compare
    expect(report).to be_ok
    expect(report.data["delivery"]).to include("paper_checks" => 1, "voided" => 1, "replacements" => 1)
  end

  it "never allows a missing mapping waiver to cover a different rate" do
    line["category"] = { "key" => "unconfigured" }
    item = prepare_run
    report = compare
    expect(report).not_to be_ok
    exception = { "worker" => report.data["workers"].keys.sole, "reason" => "missing_category_mapping",
      "batch_sha256" => report.data["batch_sha256"], "audit_id" => 82 }
    expect(compare(exceptions: [ exception ])).to be_ok
    worksheet = item.custom_columns_data.deep_dup
    worksheet.fetch("wage_rate_hours").sole["rate"] = 21
    item.update_columns(custom_columns_data: worksheet)
    expect(compare(exceptions: [ exception ])).not_to be_ok
  end

  it "refuses partial shift evidence and replays the same instance without consuming facts" do
    prepare_run
    expect { compare(shifts: []) }.to raise_error(described_class::Refused)
    facts = [ { "source_time_entry_id" => "41", "version" => 2, "line_key" => "L1", "breaks" => [],
      "in" => "2024-01-02T08:00:00+10:00", "out" => "2024-01-02T16:00:00+10:00" } ]
    replay = described_class.new(company: company, pay_period: period, batch_id: batch_id, shifts: facts)
    expect(replay.call.json).to eq(replay.call.json)
  end

  it "reports even the one hundredth of an hour allowed by the import validator" do
    workers.first["total_hours"] = "8.01"
    prepare_run
    report = compare
    expect(report).not_to be_ok
    expect(report.data["comparisons"]).to include(hash_including("code" => "source_totals", "classification" => "unexplained_diff"))
  end
end
