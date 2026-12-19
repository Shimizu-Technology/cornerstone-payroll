# frozen_string_literal: true

require "rails_helper"

# p2.10 rework: which payroll pays a late-correction plan, when the plan is
# paid, and which plans a recalculation supersedes.
RSpec.describe PayrollSourceFreshness, "late-correction delivery" do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }
  let(:subject_row) { clock_subject!(company, employee) }
  let(:period) do
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    calculated_native_period!(company: company, employee: employee, actor: admin)
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
  end

  def approve!(run = period)
    TenantScope.with_company(company.id) { lifecycle(run.reload, admin).approve! }
  end

  def commit!(run = period)
    TenantScope.with_company(company.id) { lifecycle(run.reload, admin).commit! }
  end

  def change_time!(work_date = Date.new(2026, 11, 12))
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: work_date)
  end

  def service(run = period)
    described_class.new(run.reload)
  end

  def status(run = period)
    TenantScope.with_company(company.id) { service(run).status_payload }
  end

  def record_plan!(run = period, path: "next_regular_payroll", deliver_by: Date.new(2026, 12, 4), target: nil)
    TenantScope.with_company(company.id) do
      service(run).record_disposition!(actor: admin, expected_source_digest: status(run).fetch("expected_source_digest"),
        paying_path: path, deliver_by: deliver_by.iso8601, reason: "Pay the late Thursday shift on the next payroll",
        target_pay_period_id: target&.id)
    end
  end

  def link!(disposition, target, run = period)
    TenantScope.with_company(company.id) do
      service(run).link_delivery!(actor: admin, disposition_id: disposition.id, target_pay_period_id: target.id)
    end
  end

  def next_regular!(**attributes)
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 18), end_date: Date.new(2026, 12, 1),
        pay_date: Date.new(2026, 12, 4), status: "draft", **attributes)
    end
  end

  def corrective_for!(run = period, employee_on_check: employee)
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: run.start_date, end_date: run.end_date, pay_date: Date.new(2026, 11, 25),
        status: "draft", cycle: "supplemental", run_purpose: "correction", run_purpose_source: "system_correction",
        corrects_pay_period_id: run.id).tap do |supplemental|
        supplemental.payroll_items.create!(company: company, employee: employee_on_check, employment_type: "hourly",
          pay_rate: 20, hours_worked: 8)
        supplemental.update_columns(status: "committed", committed_at: Time.current)
      end
    end
  end

  def awaiting(run = period)
    status(run).fetch("accepted_corrections_awaiting_delivery").select { |row| row["source"] == "native_late_correction" }
  end

  describe "choosing the paying payroll" do
    it "offers the next uncommitted regular payroll and committed corrective paychecks for this run" do
      approve!
      change_time!
      regular = next_regular!
      corrective = corrective_for!
      next_regular!(start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 16))
      next_regular!(start_date: Date.new(2026, 12, 2), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 18),
        parallel_run: true)

      targets = status.fetch("eligible_target_pay_periods")

      expect(targets.map { |row| row["id"] }).to eq([ regular.id, corrective.id ])
      expect(targets.first).to include("paying_path" => "next_regular_payroll", "pay_date" => "2026-12-04", "committed" => false)
      expect(targets.last).to include("paying_path" => "corrective_paycheck", "committed" => true)
      expect(status["today"]).to eq("2026-11-18")
    end

    it "records the chosen next regular payroll, and the plan is paid once that payroll commits" do
      approve!
      change_time!
      target = next_regular!

      disposition = record_plan!(target: target)

      expect(disposition.target_pay_period_id).to eq(target.id)
      expect(disposition).not_to be_delivered
      expect(awaiting.first).to include("disposition_id" => disposition.id, "overdue" => false,
        "target_pay_period" => include("id" => target.id, "committed" => false))

      target.update_columns(status: "committed", committed_at: Time.current)

      expect(disposition.reload).to be_delivered
      expect(awaiting).to be_empty
      expect(status["dispositions"].first).to include("delivered" => true, "superseded" => false)
    end

    it "is owed again when the paying payroll is voided" do
      approve!
      change_time!
      target = next_regular!
      disposition = record_plan!(target: target)
      target.update_columns(status: "committed", committed_at: Time.current)
      expect(disposition.reload).to be_delivered

      target.update_columns(correction_status: "voided")

      expect(disposition.reload).not_to be_delivered
      expect(awaiting.map { |row| row["disposition_id"] }).to eq([ disposition.id ])
    end

    # The database refuses to commit a parallel run; the model still never
    # counts one as paid if that guard is ever bypassed.
    it "never counts a parallel-run payroll as paid" do
      approve!
      change_time!
      target = next_regular!
      disposition = record_plan!(target: target)
      target.update_columns(status: "committed")
      allow_any_instance_of(PayPeriod).to receive(:parallel_run?).and_wrap_original do |original|
        original.receiver.id == target.id || original.call
      end

      expect(disposition.reload).not_to be_delivered
    end

    # Training baselines and retired history need full lineage rows, so the
    # guard is exercised on the predicate each one reports.
    { "a parallel run" => :parallel_run?, "a training baseline" => :training_baseline?,
      "retired history" => :retired_history? }.each do |label, predicate|
      it "refuses #{label} as the paying payroll" do
        approve!
        change_time!
        target = next_regular!
        allow_any_instance_of(PayPeriod).to receive(predicate).and_wrap_original do |original|
          original.receiver.id == target.id || original.call
        end

        expect { record_plan!(target: target) }
          .to raise_error(described_class::InvalidDisposition, /Voided, parallel-run, training and retired payrolls cannot pay/)
      end
    end

    it "keeps a stored parallel-run payroll out of the choices and refuses it" do
      approve!
      change_time!
      target = next_regular!(parallel_run: true)

      expect(status["eligible_target_pay_periods"]).to be_empty
      expect { record_plan!(target: target) }.to raise_error(described_class::InvalidDisposition, /parallel-run/)
    end

    it "refuses an earlier, committed or same payroll" do
      approve!
      change_time!
      earlier = next_regular!(start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 16))
      committed = next_regular!
      committed.update_columns(status: "committed")

      expect { record_plan!(target: earlier) }.to raise_error(described_class::InvalidDisposition, /next regular payroll after this one/)
      expect { record_plan!(target: committed) }.to raise_error(described_class::InvalidDisposition, /not been committed yet/)
      expect { record_plan!(target: period) }.to raise_error(described_class::InvalidDisposition, /Choose a payroll for this client/)
    end

    it "refuses a corrective paycheck for another worker or another payroll" do
      approve!
      change_time!
      other = native_employee!(company, first_name: "Lani", last_name: "Other")
      wrong_worker = corrective_for!(employee_on_check: other)
      regular = next_regular!

      expect { record_plan!(path: "corrective_paycheck", target: wrong_worker) }
        .to raise_error(described_class::InvalidDisposition, /pays every worker in this plan/)
      expect { record_plan!(path: "corrective_paycheck", target: regular) }
        .to raise_error(described_class::InvalidDisposition, /corrective paycheck issued for this payroll/)
    end
  end

  describe "hardening corrective-paycheck targets" do
    def corrective_error(message)
      raise_error(described_class::InvalidDisposition, message)
    end

    it "refuses a one-worker corrective paycheck for a two-worker plan" do
      approve!
      other = native_employee!(company, first_name: "Lani", last_name: "Other")
      native_shift!(company: company, subject: clock_subject!(company, other), activation: activation, work_date: Date.new(2026, 11, 12))
      change_time!
      expect(status.fetch("changes").filter_map { |row| row["employee_id"] }.uniq.size).to eq(2)
      one_worker = corrective_for!

      expect { record_plan!(path: "corrective_paycheck", target: one_worker) }.to corrective_error(/pays every worker in this plan/)

      both = corrective_for!
      TenantScope.with_company(company.id) do
        both.payroll_items.create!(company: company, employee: other, employment_type: "hourly", pay_rate: 20, hours_worked: 8)
      end
      expect(record_plan!(path: "corrective_paycheck", target: both).target_pay_period_id).to eq(both.id)
    end

    it "refuses a corrective paycheck whose pay was voided or reversed" do
      approve!
      change_time!
      voided = corrective_for!
      voided.payroll_items.update_all(voided: true)
      reversed = corrective_for!
      reversed.payroll_items.update_all(payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id,
        payroll_reversal_reason: "Reversed for the test")

      expect { record_plan!(path: "corrective_paycheck", target: voided) }.to corrective_error(/pays every worker in this plan/)
      expect { record_plan!(path: "corrective_paycheck", target: reversed) }.to corrective_error(/pays every worker in this plan/)
      expect(status.fetch("eligible_target_pay_periods").map { |row| row["id"] }).not_to include(voided.id, reversed.id)
    end

    it "refuses a corrective paycheck for a company-wide change with no single worker" do
      workweek = TenantScope.with_company(company.id) do
        CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current,
          notes: "Verified test workweek")
      end
      approve!
      workweek.update_columns(weekly_overtime_threshold_hours: 36, updated_at: Time.current)
      expect(status.fetch("changes")).to contain_exactly(include("kind" => "workweek", "employee_id" => nil))
      corrective = corrective_for!

      expect { record_plan!(path: "corrective_paycheck", target: corrective) }.to corrective_error(/company-wide change/)
      expect { record_plan!(path: "corrective_paycheck") }.to corrective_error(/company-wide change/)
      expect(record_plan!(path: "next_regular_payroll")).to be_persisted
    end

    it "refuses a corrective paycheck committed before a change only an older version 2 seal counts" do
      employee
      TenantScope.with_company(company.id) do
        create(:employee_work_profile, employee: employee, company: company, confirmed_by: admin,
          mixed_rate_pay_basis: "weighted_average_778_115")
      end
      other = native_employee!(company, first_name: "Noa", last_name: "Hourly")
      other_subject = clock_subject!(company, other)
      approve!
      # The approval seal as the code before evidence version 3 wrote it: it
      # counts every worker's time after the period end.
      TenantScope.with_company(company.id) do
        legacy = service.evidence.as_of(2)
        PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "staff_approval",
          payable_revision_digest: legacy.payable_revision_digest, source_digest: legacy.source_digest,
          native_manifest_digest: legacy.native_manifest_digest, source_watermark_at: legacy.source_watermark_at,
          spanning_started_on: legacy.spanning_started_on, spanning_ended_on: legacy.spanning_ended_on,
          material_ended_on: legacy.material_ended_on, sealed_by: admin, sealed_at: period.reload.approved_at,
          evidence: { "version" => 2, "entries" => legacy.entries })
      end
      early = travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 10)) { corrective_for!(employee_on_check: other) }
      travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 11)
      # Thursday Nov 19 is after the period end: only the version 2 seal counts it.
      native_shift!(company: company, subject: other_subject, activation: activation, work_date: Date.new(2026, 11, 19))

      expect(status.fetch("changes")).to contain_exactly(include("employee_id" => other.id, "work_date" => "2026-11-19"))
      expect(status.fetch("current_watermark_at")).to eq(Time.current.utc.iso8601(6))
      # The picker leaves it out for the same reason plan submission refuses it.
      expect(status.fetch("eligible_target_pay_periods").map { |row| row["id"] }).not_to include(early.id)
      expect { record_plan!(path: "corrective_paycheck", target: early) }.to corrective_error(/issued before this change was found/)
    end

    it "refuses a corrective paycheck committed before the change was found" do
      approve!
      early = travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 8)) { corrective_for! }
      change_time!

      expect { record_plan!(path: "corrective_paycheck", target: early) }.to corrective_error(/issued before this change was found/)
      expect(status.fetch("eligible_target_pay_periods").map { |row| row["id"] }).not_to include(early.id)

      disposition = record_plan!(path: "corrective_paycheck")
      expect { link!(disposition, early) }.to corrective_error(/issued before this change was found/)
    end

    it "refuses a corrective paycheck that already pays another plan on this payroll" do
      approve!
      change_time!
      corrective = corrective_for!
      first = record_plan!(path: "corrective_paycheck", target: corrective)
      expect(first.effective_target_pay_period).to eq(corrective)
      commit_target = status.fetch("eligible_target_pay_periods").map { |row| row["id"] }
      expect(commit_target).not_to include(corrective.id)

      change_time!(Date.new(2026, 11, 13))
      expect { record_plan!(path: "corrective_paycheck", target: corrective) }.to corrective_error(/already pays another plan/)

      second = record_plan!(path: "corrective_paycheck")
      expect { link!(second, corrective) }.to corrective_error(/already pays another plan/)
      expect(link!(second, corrective_for!)).to be_present
    end
  end

  describe "linking the paying payroll later" do
    it "links a payroll created after the plan, and the plan is paid when it commits" do
      approve!
      change_time!
      disposition = record_plan!
      expect(awaiting.first).to include("target_pay_period" => nil)

      target = next_regular!
      delivery = link!(disposition, target)

      expect(delivery).to have_attributes(target_pay_period_id: target.id, linked_by_id: admin.id)
      expect(disposition.reload.effective_target_pay_period).to eq(target)
      expect(AuditLog.where(action: "payroll_source.late_correction_delivery", record_id: delivery.id)).to exist
      expect(awaiting.first.dig("target_pay_period", "id")).to eq(target.id)

      target.update_columns(status: "committed", committed_at: Time.current)
      expect(awaiting).to be_empty
    end

    it "re-links a voided paying payroll to a replacement" do
      approve!
      change_time!
      first = next_regular!
      disposition = record_plan!(target: first)
      first.update_columns(status: "committed", correction_status: "voided")
      replacement = next_regular!(start_date: Date.new(2026, 11, 19))

      link!(disposition, replacement)

      expect(disposition.reload.effective_target_pay_period).to eq(replacement)
      replacement.update_columns(status: "committed")
      expect(disposition.reload).to be_delivered
    end

    it "links a corrective paycheck issued after the plan" do
      approve!
      change_time!
      disposition = record_plan!(path: "corrective_paycheck")
      corrective = corrective_for!

      link!(disposition, corrective)

      expect(disposition.reload).to be_delivered
      expect(awaiting).to be_empty
    end

    it "refuses to re-link a plan a committed payroll already pays" do
      approve!
      change_time!
      target = next_regular!
      disposition = record_plan!(target: target)
      target.update_columns(status: "committed")

      expect { link!(disposition, next_regular!(start_date: Date.new(2026, 11, 19))) }
        .to raise_error(described_class::InvalidDisposition, /already pays this plan/)
    end

    it "flags an overdue plan and still lets it be linked to a later payroll" do
      approve!
      change_time!
      disposition = record_plan!(deliver_by: Date.new(2026, 11, 20))
      late = next_regular!

      travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 23, 9) do
        expect(awaiting.first).to include("overdue" => true)
        expect(status["dispositions"].first).to include("overdue" => true)
        link!(disposition, late)
        expect(disposition.reload.effective_target_pay_period).to eq(late)
      end
    end

    it "requires a timely payroll while the plan is not overdue" do
      approve!
      change_time!
      disposition = record_plan!(deliver_by: Date.new(2026, 11, 20))

      expect { link!(disposition, next_regular!) }.to raise_error(described_class::InvalidDisposition, /pays after the date you chose/)
    end

    it "refuses staff without approval authority and Sign in as sessions" do
      approve!
      change_time!
      disposition = record_plan!
      target = next_regular!
      accountant = create(:user, company: company, organization: organization, role: "accountant")

      expect {
        TenantScope.with_company(company.id) do
          service.link_delivery!(actor: accountant, disposition_id: disposition.id, target_pay_period_id: target.id)
        end
      }.to raise_error(described_class::InvalidDisposition, /Admin access required to link the paying payroll/)

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant))
      expect { link!(disposition, target) }.to raise_error(described_class::InvalidDisposition, /Exit Sign in as/)
      expect(PayrollLateCorrectionDelivery.count).to eq(0)
    end

    it "keeps delivery links append-only" do
      approve!
      change_time!
      delivery = link!(record_plan!, next_regular!)

      expect { delivery.update!(linked_at: 1.day.ago) }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute("DELETE FROM payroll_late_correction_deliveries WHERE id = #{delivery.id}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end
  end

  describe "plans superseded by recalculation" do
    it "owes nothing for a plan recorded before payroll was unapproved, recalculated and approved again" do
      approve!
      change_time!
      first_seal = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "staff_approval")
      plan = record_plan!
      expect(plan.payroll_source_seal_id).to eq(first_seal.id)
      expect(awaiting.size).to eq(1)

      TenantScope.with_company(company.id) { lifecycle(period.reload, admin).unapprove!(reason: "Absorb the late shift in pay") }
      expect(awaiting).to be_empty
      recalculate!(period, admin)
      approve!
      commit!

      expect(PayrollSourceSeal.where(pay_period_id: period.id).order(:id).pluck(:stage)).to eq(%w[staff_approval staff_approval commit])
      payload = status
      expect(payload).to include("state" => "fresh", "awaiting_delivery_count" => 0, "accepted_corrections_awaiting_delivery" => [])
      expect(payload["dispositions"]).to contain_exactly(include("id" => plan.id, "superseded" => true, "delivered" => false))

      expect { link!(plan, next_regular!) }.to raise_error(described_class::InvalidDisposition, /replaced when payroll was approved again/)
    end
  end
end
