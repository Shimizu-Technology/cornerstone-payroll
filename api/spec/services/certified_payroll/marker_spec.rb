# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §10 group B: the
# certified-calculated marker (§1.4), its DB backstop and ResetPay.
RSpec.describe "Certified payroll marker and Reset (CP-1.3a §10 B)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:carpenter_week) { (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] } }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:refused_hours) do
    "Regular hours for Joaquin Cruz come from certified hours. Change them on the certified hours grid, or reset certified pay."
  end

  before { open_certified_switch!(company, admin) }

  def reset!(item, reason: "Hours moved to ordinary pay")
    CertifiedPayroll::ResetPay.call!(payroll_item: item, actor: admin, reason: reason)
  end

  def replace_entries!(lines)
    CertifiedPayroll::TimeEntries.replace!(pay_period: run, employee_ids: [ worker.id ], actor: admin, source_type: "manual_entry") do
      lines.map.with_index(1) do |(date, hours), index|
        CertifiedPayroll::TimeEntries::Line.new(line: index, employee_id: worker.id, work_date: date, hours_worked: hours.to_s,
          project_id: j2.fetch(:project).id, classification_id: j2.fetch(:carpenter).id, errors: [], warnings: [])
      end
    end
  end

  describe "B1: delete the last entry (7.16)" do
    it "refuses ordinary calculation and approval until Reset, then pays 600.00 ordinarily and approves" do
      certified_entries!(run, worker, admin, carpenter_week)
      item = certified_calculate!(run, worker)
      expect([ item.gross_pay.to_d, item.hours_worked.to_d ]).to eq([ BigDecimal("749.20"), BigDecimal("40") ])

      replace_entries!([])
      expect(run.reload).to be_draft # Certified hours changed after calculation.
      expect(item.reload.certified_calculated_at).to be_present
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError,
        "Joaquin Cruz's pay on this payroll was calculated from certified hours. Reset certified pay for Joaquin Cruz before paying ordinary hours.")
      run.update!(status: "calculated", calculated_at: Time.current) # Approving the run as last calculated.
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz's certified hours were removed after this paycheck was calculated. Reset certified pay, then enter the hours to pay.")

      item.reload.hours_worked = 38
      expect(item.save).to be(false)
      expect(item.errors.full_messages).to eq([ refused_hours ])
      item.reload.hours_worked = 40
      expect(item.save).to be(true)

      expect { reset!(item) }.to change { AuditLog.where(action: "certified_payroll#reset_pay", record_id: item.id).count }.by(1)
      item.reload
      expect([ item.hours_worked.to_d, item.gross_pay.to_d, item.certified_calculated_at, item.certified_lines.count,
        item.payroll_item_earnings.count ]).to eq([ 0, 0, nil, 0, 0 ])
      expect(item.calculation_context_snapshot).not_to have_key("certified_payroll")
      expect(run.reload).to be_draft

      paid = certified_calculate!(run, worker, hours_worked: 40)
      expect(paid.gross_pay.to_d).to eq(BigDecimal("600"))
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  describe "B2: bucketed holiday-only paycheck (7.17)" do
    it "marks it, refuses a switch-off recalculation and a bucket regular change, and blocks approval with the switch off" do
      certified_entries!(run, worker, admin, (8..11).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
      bucket = [ { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 } ]
      item = certified_calculate!(run, worker, wage_rate_hours: bucket)
      expect([ item.gross_pay.to_d, item.hours_worked.to_d, item.certified_calculated_at.present? ]).to eq([ BigDecimal("719.36"), 32, true ])
      expect(earning_rows(item).map(&:first)).to contain_exactly("holiday", "regular", "prevailing_wage_cash_fringe")

      close_certified_switch!(company, admin)
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError, /Reset certified pay for Joaquin Cruz/)
      item.reload.wage_rate_hours = [ bucket.first.merge("regular_hours" => 32) ]
      expect(item.save).to be(false)
      expect(item.errors.full_messages).to eq([ refused_hours ])
      item.reload.wage_rate_hours = [ bucket.first.merge("holiday_hours" => 4) ]
      expect(item.save).to be(true) # Holiday hours stay editable.

      run.reload.update!(status: "calculated", calculated_at: Time.current)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, "Turn certified payroll back on, or reset certified pay for Joaquin Cruz.")
    end

    it "refuses bucket regular hours a caller hands the calculator, even when they match the certified total (review round 1, GPT 6)" do
      certified_entries!(run, worker, admin, (8..11).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
      bucket = { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 }
      item = certified_calculate!(run, worker, wage_rate_hours: [ bucket ])
      # run_payroll's worksheet apply assigns the buckets, then calculates under the calculator's permission.
      expect { certified_calculate!(run, worker, wage_rate_hours: [ bucket.merge("regular_hours" => 32) ]) }
        .to raise_error(CertifiedPayroll::CalculationError, refused_hours)
      expect(item.reload.wage_rate_hours.sum { |entry| entry["regular_hours"].to_d }).to eq(0)
      expect(certified_calculate!(run, worker, wage_rate_hours: [ bucket.merge("holiday_hours" => 4) ]).holiday_hours.to_d).to eq(4)
    end
  end

  describe "B3: every save path refuses changed marked hours" do
    let!(:item) do
      certified_entries!(run, worker, admin, carpenter_week)
      certified_calculate!(run, worker)
    end

    it "refuses update, update with overtime, and assign-and-save, and accepts an unchanged echo and leave edits" do
      expect(item.update(hours_worked: 39)).to be(false)
      expect(item.reload.update(overtime_hours: 1)).to be(false)
      item.reload.assign_attributes(hours_worked: 41)
      expect(item.save).to be(false)
      expect(item.reload.update(hours_worked: BigDecimal("40.00"), holiday_hours: 4, pto_hours: 2)).to be(true)
    end

    it "leaves scalar hours alone in apply_wage_rate_hours on a marked paycheck" do
      controller = Api::V1::Admin::PayrollItemsController.new
      controller.instance_variable_set(:@pay_period, run)
      bucket = [ { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 } ]
      controller.send(:apply_wage_rate_hours, item.reload, bucket, worker)
      expect(item.hours_worked.to_d).to eq(40)
      expect(item.holiday_hours.to_d).to eq(8)
    end

    it "refuses a recalculation that would pay hours ordinarily or with changed worksheet hours, and a delegated one writes certified hours" do
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError, /Reset certified pay/)
      expect { certified_calculate!(run, worker, hours_worked: 32) }.to raise_error(CertifiedPayroll::CalculationError, refused_hours)
      certified_entries!(run, worker, admin, carpenter_week.first(4))
      # Review round 1 (GPT 6): changed worksheet hours are refused before calculating, not overwritten under the calculator's permission.
      expect { certified_calculate!(run, worker, hours_worked: 99) }.to raise_error(CertifiedPayroll::CalculationError, refused_hours)
      expect(item.reload.hours_worked.to_d).to eq(40)
      expect(certified_calculate!(run, worker).hours_worked.to_d).to eq(32)
    end
  end

  describe "B4, B5, B6: the database backstop" do
    let!(:item) do
      certified_entries!(run, worker, admin, carpenter_week)
      certified_calculate!(run, worker)
    end
    let(:bucketed) do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      certified_calculate!(run, other, wage_rate_hours: [ { "label" => "Field", "rate" => 15, "regular_hours" => 0, "overtime_hours" => 0,
        "holiday_hours" => 0, "pto_hours" => 0 } ])
    end

    def refused(&block)
      expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(ActiveRecord::StatementInvalid, /certified_pay_marker/)
    end

    it "B4 refuses update_columns, update_all and raw SQL on marked scalar hours" do
      refused { item.update_columns(hours_worked: 39) }
      refused { PayrollItem.where(id: item.id).update_all(overtime_hours: 1) }
      refused { ApplicationRecord.connection.execute("UPDATE payroll_items SET hours_worked = 1 WHERE id = #{item.id}") }
      item.update_columns(holiday_hours: 8, hours_worked: 40)
      expect(item.reload.holiday_hours.to_d).to eq(8)
    end

    it "B4 refuses moving a marked paycheck to another payroll run, employee or company (review round 1, GPT 7)" do
      other_run = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      other_worker = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      refused { item.update_columns(pay_period_id: other_run.id) }
      refused { PayrollItem.where(id: item.id).update_all(employee_id: other_worker.id) }
      refused { ApplicationRecord.connection.execute("UPDATE payroll_items SET company_id = company_id + 1 WHERE id = #{item.id}") }
      expect(item.reload.pay_period_id).to eq(run.id)
    end

    it "B4 refuses adding, removing or changing a bucket's worked hours, and allows leave-only bucket changes" do
      data = bucketed.custom_columns_data
      bucket = data.fetch("wage_rate_hours").first
      refused { bucketed.update_columns(custom_columns_data: data.merge("wage_rate_hours" => [ bucket.merge("regular_hours" => 8) ])) }
      refused do
        bucketed.update_columns(custom_columns_data: data.merge("wage_rate_hours" => [ bucket, bucket.merge("label" => "Shop", "overtime_hours" => 2) ]))
      end
      bucketed.update_columns(custom_columns_data: data.merge("wage_rate_hours" => [ bucket.merge("holiday_hours" => 8, "regular_hours" => "0.0") ]))
      with_hours = data.merge("wage_rate_hours" => [ bucket.merge("regular_hours" => 8) ])
      PayrollItem.writing_certified_hours(bucketed) { bucketed.update_columns(custom_columns_data: with_hours) }
      refused { bucketed.update_columns(custom_columns_data: data) }
    end

    it "B5 lets the calculator write only its own paycheck inside one outer transaction" do
      other = bucketed
      ApplicationRecord.transaction do
        PayrollItem.writing_certified_hours(item) { item.update_columns(hours_worked: 40) }
        refused { other.update_columns(hours_worked: 2) }
        PayrollItem.writing_certified_hours(item) do
          refused { other.update_columns(hours_worked: 2) }
        end
        refused { item.update_columns(hours_worked: 39) }
      end
    end

    it "B6 refuses clearing the marker outside Reset, and a Reset that leaves rows, lines, a record or no audit row" do
      refused { item.update_columns(certified_calculated_at: nil, certified_calculated_switch_id: nil) }
      zeroed = CertifiedPayroll::ResetPay::ZEROED_COLUMNS.index_with(0).merge("certified_calculated_at" => nil, "certified_calculated_switch_id" => nil)
      audit = lambda do
        AuditLog.record!(user: admin, company_id: company.id, action: CertifiedPayroll::ResetPay::ACTION, record_type: "PayrollItem",
          record_id: item.id, metadata: { reason: "Spec" })
      end
      # Rows and lines still there.
      refused { audit.call; PayrollItem.where(id: item.id).update_all(zeroed) }
      refused do
        audit.call
        PayrollItemEarning.where(payroll_item_id: item.id).delete_all
        PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
        PayrollItem.where(id: item.id).update_all(zeroed) # The certified record is still in the snapshot.
      end
      refused do
        PayrollItemEarning.where(payroll_item_id: item.id).delete_all
        PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
        PayrollItem.where(id: item.id).update_all(zeroed.merge("calculation_context_snapshot" => {})) # No audit row.
      end
    end

    it "B6 refuses clearing the marker or changing marked hours on a committed run" do
      certified_commit!(run, admin)
      refused { item.update_columns(hours_worked: 39) }
      expect { reset!(item) }.to raise_error(CertifiedPayroll::ResetPay::Invalid, /This payroll is final/)
      refused do
        AuditLog.record!(user: admin, company_id: company.id, action: CertifiedPayroll::ResetPay::ACTION, record_type: "PayrollItem",
          record_id: item.id, metadata: { reason: "Spec" })
        PayrollItem.where(id: item.id).update_all(certified_calculated_at: nil, certified_calculated_switch_id: nil)
      end
    end

    it "B6a accepts an audit row written in a savepoint, and refuses one from another, committed transaction" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.transaction(requires_new: true) do
          PayrollItemEarning.where(payroll_item_id: item.id).delete_all
          PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
          AuditLog.record!(user: admin, company_id: company.id, action: CertifiedPayroll::ResetPay::ACTION, record_type: "PayrollItem",
            record_id: item.id, metadata: { reason: "Savepoint" })
        end
        PayrollItem.where(id: item.id).update_all(CertifiedPayroll::ResetPay::ZEROED_COLUMNS.index_with(0)
          .merge("certified_calculated_at" => nil, "certified_calculated_switch_id" => nil, "calculation_context_snapshot" => {}))
        raise ActiveRecord::Rollback
      end
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.transaction(requires_new: true) do
          AuditLog.record!(user: admin, company_id: company.id, action: CertifiedPayroll::ResetPay::ACTION, record_type: "PayrollItem",
            record_id: item.id, metadata: { reason: "Both in the savepoint" })
          PayrollItemEarning.where(payroll_item_id: item.id).delete_all
          PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
          PayrollItem.where(id: item.id).update_all(CertifiedPayroll::ResetPay::ZEROED_COLUMNS.index_with(0)
            .merge("certified_calculated_at" => nil, "certified_calculated_switch_id" => nil, "calculation_context_snapshot" => {}))
        end
        raise ActiveRecord::Rollback
      end
      expect(item.reload.certified_calculated_at).to be_present
    end
  end

  describe "B6a: an audit row from another, committed transaction" do
    it "doesn't authorize clearing the marker" do
      certified_entries!(run, worker, admin, carpenter_week)
      item = certified_calculate!(run, worker)
      # Written and committed on a separate raw connection (transactional tests pin
      # the pool's connection), so its xid is neither this transaction nor in progress.
      config = ApplicationRecord.connection_db_config.configuration_hash
      other = PG.connect(host: config[:host], port: config[:port], dbname: config[:database], user: config[:username], password: config[:password])
      begin
        other.exec("SET app.rls_mode = 'system'")
        audit_id = other.exec(<<~SQL).getvalue(0, 0)
          INSERT INTO audit_logs (action, record_type, record_id, metadata, event_category, created_at)
          VALUES ('#{CertifiedPayroll::ResetPay::ACTION}', 'PayrollItem', #{item.id}, '{}'::jsonb, 'activity', now()) RETURNING id
        SQL
        PayrollItemEarning.where(payroll_item_id: item.id).delete_all
        PayrollItemCertifiedLine.where(payroll_item_id: item.id).delete_all
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            PayrollItem.where(id: item.id).update_all(CertifiedPayroll::ResetPay::ZEROED_COLUMNS.index_with(0)
              .merge("certified_calculated_at" => nil, "certified_calculated_switch_id" => nil, "calculation_context_snapshot" => {}))
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /only with an audit record in the same transaction/)
      ensure
        if audit_id
          other.exec("BEGIN; SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'; DELETE FROM audit_logs WHERE id = #{audit_id.to_i}; COMMIT")
        end
        other.close
      end
    end
  end

  describe "B7: Reset with the switch off or unentitled" do
    it "works with an audit row and invalidates the run, whatever the switch" do
      certified_entries!(run, worker, admin, carpenter_week)
      item = certified_calculate!(run, worker)
      close_certified_switch!(company, admin)
      PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Spec plan without the add-on")
        .assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])
      expect { reset!(item, reason: " ") }.to raise_error(CertifiedPayroll::ResetPay::Invalid, "Give a reason for resetting certified pay.")
      reset!(item)
      expect(item.reload.certified_calculated_at).to be_nil
      expect(run.reload).to be_draft
      expect(AuditLog.find_by(action: "certified_payroll#reset_pay", record_id: item.id).metadata).to include("reason" => "Hours moved to ordinary pay")
    end

    it "releases an approved run before resetting" do
      certified_entries!(run, worker, admin, carpenter_week)
      item = certified_calculate!(run, worker)
      certified_approve!(run, admin)
      reset!(item)
      expect([ run.reload.status, item.reload.certified_calculated_at ]).to eq([ "draft", nil ])
    end
  end

  describe "B8: correction copy of a marked paycheck" do
    it "copies 0 hours and the entries, never the marker" do
      certified_entries!(run, worker, admin, carpenter_week)
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload,
        actor: admin, reason: "Synthetic void")
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo the week")
      copied = correction.payroll_items.find_by!(employee_id: worker.id)
      expect([ copied.hours_worked.to_d, copied.overtime_hours.to_d, copied.certified_calculated_at ]).to eq([ 0, 0, nil ])
      expect(CertifiedPayrollTimeEntry.where(pay_period: correction).order(:work_date).pluck(:work_date, :hours_worked))
        .to eq((8..12).map { |day| [ Date.new(2026, 6, day), BigDecimal("8") ] })
      expect(CertifiedPayrollTimeEntry.where(pay_period: correction).pluck(:entered_by_user_id).uniq).to eq([ admin.id ])
    end
  end
end
