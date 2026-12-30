# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSubmissions::ImportChanges do
  let!(:company) { create(:company) }
  let!(:owner) { create(:employee, :salary, company: company, salary_type: "variable", pay_rate: 0) }
  let!(:worker) { create(:employee, company: company, pay_rate: 35) }
  let!(:rate) { create(:employee_wage_rate, employee: worker, rate: 35, label: "Maintenance") }
  let!(:period) { create(:pay_period, company: company) }
  let!(:source_period) { PayrollSubmissionPeriod.create!(company: company, pay_period: period, source: "pay_period", start_date: period.start_date, end_date: period.end_date) }
  let!(:submission) do
    source_period.submissions.create!(company: company, revision: 1, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), change_rows: changes)
  end
  let(:changes) do
    [ { kind: "owner_pay", employee_id: owner.id, amount: "4500.00" },
      { kind: "extra_hours", employee_id: worker.id, employee_wage_rate_id: rate.id, wage_rate: "35.0", hours: "68", regular_hours: "68", overtime_hours: "0" } ]
  end
  let(:service) { described_class.new(submission: submission, pay_period: period) }
  let(:preview_token) { "preview-token-1" }
  let(:reviewed) { [ { change_index: 0, amount: "4500.00" }, { change_index: 1, regular_hours: "68", overtime_hours: "0", preview_token: preview_token } ] }
  let(:rows) { [ { employee_id: owner.id, workbook_only: true }, { employee_id: worker.id, workbook_only: true, loan_deduction: 200.00, total_tips: 3 } ] }

  def previewed_baselines_for(svc = service, source_rows: rows, token: preview_token)
    svc.proposals(source_rows: source_rows).each_with_object({}) do |proposal, map|
      next unless proposal[:kind] == "extra_hours"

      map["#{submission.id}:#{proposal[:change_index]}"] = {
        "baseline_regular_hours" => proposal[:baseline_regular_hours].to_s,
        "baseline_overtime_hours" => proposal[:baseline_overtime_hours].to_s,
        "saved_paycheck_fingerprint" => proposal[:saved_paycheck_fingerprint],
        "preview_token" => token
      }
    end
  end

  it "does not write on preview and requires explicit complete confirmation" do
    expect { service.proposals }.not_to change(PayrollItem, :count)
    expect(service.proposals.first).to include(amount: "4500.00", employee_id: owner.id)
    expect do
      service.apply_to(rows.deep_dup, reviewed: reviewed, confirmed: false, previewed_baselines: previewed_baselines_for)
    end.to raise_error(ArgumentError, /Confirm/)
    expect { service.apply_to(rows, reviewed: reviewed.first(1), confirmed: true) }.to raise_error(ArgumentError, /every/)
    bad_owner = [ reviewed.first.merge(amount: "4500.001"), reviewed.last ]
    expect { service.apply_to(rows, reviewed: bad_owner, confirmed: true, previewed_baselines: previewed_baselines_for) }.to raise_error(ArgumentError, /valid/)
    bad_hours = [ reviewed.first, reviewed.last.merge(regular_hours: "1e3") ]
    expect { service.apply_to(rows, reviewed: bad_hours, confirmed: true, previewed_baselines: previewed_baselines_for) }.to raise_error(ArgumentError, /valid/)
  end

  it "fails closed when stored preview baseline or preview token is missing or mismatched" do
    expect { service.apply_to(rows, reviewed: reviewed, confirmed: true) }.to raise_error(ArgumentError, /Preview again/)
    baselines = previewed_baselines_for
    omitted_token_reviewed = [ reviewed.first, reviewed.last.except(:preview_token) ]
    expect { service.apply_to(rows, reviewed: omitted_token_reviewed, confirmed: true, previewed_baselines: baselines) }.to raise_error(ArgumentError, /Preview again/)
    stale_reviewed = [ reviewed.first, reviewed.last.merge(preview_token: "stale-token") ]
    expect { service.apply_to(rows, reviewed: stale_reviewed, confirmed: true, previewed_baselines: baselines) }.to raise_error(ArgumentError, /Preview again/)
  end

  it "uses exact per-person amounts and additive saved-job hours, preserving workbook money" do
    create(:payroll_item, company: company, employee: worker, pay_period: period, hours_worked: 2, overtime_hours: 1)
    rows.last.merge!(workbook_only: false, regular_hours: 2, overtime_hours: 1)
    result = service.apply_to(rows, reviewed: reviewed, confirmed: true, previewed_baselines: previewed_baselines_for)
    expect(result.first[:period_pay]).to eq("4500.00")
    expect(result.first[:period_pay_evidence]).to include(source_type: "client_submission", submission_id: submission.id)
    expect(result.last).to include(loan_deduction: 200.00, total_tips: 3,
      client_extra_hours: include(hours: "68", regular_hours: "68", overtime_hours: "0", employee_wage_rate_id: rate.id, rate: "35.0"))
    expect(PayrollItem.where(employee: owner)).to be_empty
  end

  it "lets staff edit values and adds extra hours to Revel instead of the worksheet" do
    rows.last.merge!(workbook_only: false, regular_hours: 5, overtime_hours: 2)
    result = service.apply_to(
      rows,
      reviewed: [
        { change_index: 0, amount: "4495.00", reason: "Confirmed correction" },
        { change_index: 1, regular_hours: "2", overtime_hours: "1.5", reason: "Confirmed hours", preview_token: preview_token }
      ],
      confirmed: true,
      previewed_baselines: previewed_baselines_for
    )
    expect(result.first[:period_pay]).to eq("4495.00")
    expect(result.last).to include(regular_hours: 5, overtime_hours: 2, client_extra_hours: include(hours: "3.5", regular_hours: "2", overtime_hours: "1.5", employee_wage_rate_id: rate.id, rate: "35.0"))
  end

  it "refuses changed or missing rates, inactive employees and excluded retained source rows" do
    change_wage_rate!(rate, rate: 36)
    expect(service.proposals.last[:error]).to include("changed")
    expect { service.apply_to(rows, reviewed: reviewed, confirmed: true) }.to raise_error(ArgumentError, /changed/)
    change_wage_rate!(rate, rate: 35)
    worker.update!(status: "terminated", termination_date: period.start_date - 1)
    expect(service.proposals.last[:error]).to include("terminated")
    worker.update!(status: "active", termination_date: nil)
    expect { service.apply_to(rows.first(1), reviewed: reviewed, confirmed: true, source_employee_ids: [ owner.id, worker.id ]) }.to raise_error(ArgumentError, /included/)
    # Wage rates are ended, not deleted, since M3-4; a rate deleted before then is missing.
    EmployeeWageRateVersion.where(employee_wage_rate_id: rate.id).delete_all
    EmployeeWageRate.where(id: rate.id).delete_all
    expect(service.proposals.last[:error]).to include("missing")
  end

  it "includes an employee absent from both files without guessing a job" do
    result = service.apply_to(rows.first(1), reviewed: reviewed, confirmed: true, source_employee_ids: [ owner.id ],
      previewed_baselines: previewed_baselines_for(source_rows: rows.first(1)))
    expect(result.last).to include(employee_id: worker.id, client_extra_hours: include(hours: "68", regular_hours: "68", overtime_hours: "0", employee_wage_rate_id: rate.id, rate: "35.0"))
  end

  it "preserves saved tips and a loan payment when the employee is absent from both files" do
    item = create(:payroll_item, company: company, employee: worker, pay_period: period,
      hours_worked: 0, pay_rate: 35, reported_tips: 42, loan_deduction: 17, import_source: "mosa_revel")
    submission.update_columns(change_rows: [ changes.last ])
    inputs = [ reviewed.last.merge(change_index: 0) ]
    # The reviewed import resolves the pending source before handing off to ImportService.
    allow(period).to receive(:pending_portal_submission?).and_return(false)
    allow_any_instance_of(PayrollItem).to receive(:calculate!) { |paycheck| paycheck.save! }

    begin
      result = service.apply_to([], reviewed: inputs, confirmed: true, previewed_baselines: previewed_baselines_for(source_rows: []))
      PayrollImport::ImportService.new(period).apply!(matched: result)
    rescue ArgumentError => error
      expect(error.message).to include(worker.full_name, "paycheck", "worksheet")
    end

    expect(item.reload).to have_attributes(hours_worked: 0, reported_tips: 42, loan_deduction: 17)
  end

  it "puts a setup-only worker's client hours on the client's job instead of the equal-rate primary fallback" do
    primary = create(:employee_wage_rate, employee: worker, rate: 35, label: "Hourly rate", is_primary: true)
    fallback = rows.first(1) + [ { employee_id: worker.id, workbook_only: true, payroll_setup_only: true, selected_wage_rate_id: primary.id, wage_rate_needs_review: true } ]
    result = service.apply_to(fallback, reviewed: reviewed, confirmed: true, previewed_baselines: previewed_baselines_for(source_rows: fallback))
    expect(result.last).to include(selected_wage_rate_id: rate.id, wage_rate_needs_review: false)

    staff_choice = rows.first(1) + [ { employee_id: worker.id, workbook_only: true, payroll_setup_only: true, selected_wage_rate_id: primary.id, wage_rate_needs_review: false } ]
    expect(service.apply_to(staff_choice, reviewed: reviewed, confirmed: true, previewed_baselines: previewed_baselines_for(source_rows: staff_choice)).last).to include(selected_wage_rate_id: primary.id)
  end

  it "shows baseline hours on reimport rather than the previously applied total" do
    create(:payroll_item, company: company, employee: worker, pay_period: period, hours_worked: 70,
      custom_columns_data: { client_change_evidence: { kind: "extra_hours", submission_id: submission.id,
        baseline_regular_hours: "2.0", applied_regular_hours: "70.0" } })
    expect(service.proposals.last[:saved_regular_hours]).to eq("2.0")
  end

  it "takes a corrected workbook's owner pay instead of requiring a new decision when the client drops owner pay" do
    create(:payroll_item, company: company, employee: owner, pay_period: period, salary_override: 4500.00,
      custom_columns_data: { client_change_evidence: { kind: "owner_pay", submission_id: submission.id + 1 },
        period_pay_evidence: { source_type: "client_submission" } })
    submission.update_columns(change_rows: [])
    expect(service.proposals(source_rows: [ { employee_id: owner.id } ])).to contain_exactly(include(employee_id: owner.id, requires_pay_decision: true))
    workbook_rows = [ { employee_id: owner.id, period_pay: "5000" } ]
    expect(service.proposals(source_rows: workbook_rows)).to be_empty
    expect(service.apply_to(workbook_rows, reviewed: [], confirmed: false).sole).to include(period_pay: "5000")
    expect { described_class.new(submission: submission, pay_period: period).apply_to([], reviewed: [], confirmed: true, source_employee_ids: [ owner.id ]) }
      .to raise_error(ArgumentError, /include .+ file row instead of deferring/)
  end

  it "requires a choice before replacing saved owner pay" do
    create(:payroll_item, company: company, employee: owner, pay_period: period, salary_override: 5000)
    expect(service.proposals.first).to include(saved_period_pay: "5000.0", pay_conflict: true)
    expect { service.apply_to(rows, reviewed: reviewed, confirmed: true) }.to raise_error(ArgumentError, /Choose.*pay/)
    input = reviewed.deep_dup
    input.first.merge!(pay_choice: "saved", saved_period_pay: "5000.0")
    expect { service.apply_to(rows, reviewed: input, confirmed: true) }.to raise_error(ArgumentError, /reason/)
    input.first[:reason] = "Verified alternative pay"
    expect(service.apply_to(rows, reviewed: input, confirmed: true, previewed_baselines: previewed_baselines_for).first[:period_pay]).to be_nil
  end

  it "requires a choice between workbook and client owner pay" do
    rows.first.merge!(period_pay: "4000", period_pay_evidence: { source: "Workbook" })
    expect { service.apply_to(rows, reviewed: reviewed, confirmed: true) }.to raise_error(ArgumentError, /Choose.*pay/)
    input = reviewed.deep_dup
    input.first.merge!(pay_choice: "workbook", workbook_period_pay: "4000")
    expect { service.apply_to(rows, reviewed: input, confirmed: true) }.to raise_error(ArgumentError, /reason/)
    input.first[:reason] = "Verified alternative pay"
    expect(service.apply_to(rows, reviewed: input, confirmed: true, previewed_baselines: previewed_baselines_for).first).to include(period_pay: "4000", period_pay_evidence: { source: "Workbook" })
    expect(service.review_decisions.first).to include(pay_choice: "workbook", applied_value: "4000", reviewed_value: "4500.00")
  end

  it "lets staff decline an invalid row with a required reason" do
    worker.update!(status: "inactive")
    input = reviewed.deep_dup
    input.last.merge!(decision: "decline", reason: "Not working this period")
    expect(service.apply_to(rows.first(1), reviewed: input, confirmed: true).sole[:period_pay]).to eq("4500.00")
    expect(service.review_decisions.last).to include(decision: "decline", reason: "Not working this period", employee_id: worker.id)
    input.last[:reason] = " "
    expect { service.apply_to(rows.first(1), reviewed: input, confirmed: true) }.to raise_error(ArgumentError, /reason/)
  end

  it "omits a generated row after declining its extra hours while keeping the owner's setup row" do
    rows.each { |row| row[:payroll_setup_only] = true }
    input = reviewed.deep_dup
    input.first.merge!(decision: "decline", reason: "Use the owner's saved period pay")
    input.last.merge!(decision: "decline", reason: "Keep the employee's saved entries")

    expect(service.apply_to(rows, reviewed: input, confirmed: true).pluck(:employee_id)).to eq([ owner.id ])
  end

  it "supports preloaded active wage rates" do
    worker.employee_wage_rates.load
    allow(Employee).to receive(:find_by).with(company_id: company.id, id: worker.id).and_return(worker)
    allow(Employee).to receive(:find_by).with(company_id: company.id, id: owner.id).and_return(owner)
    expect(service.proposals.last[:error]).to be_nil
  end

  it "normalizes extra hours with the employee's dated job rate" do
    result = PayrollSubmissions::ChangeRows.normalize!([ changes.last ], company_id: company.id)
    expect(result.sole).to include("employee_wage_rate_id" => rate.id, "hours" => "68")
  end

  context "legacy revisions" do
    let(:changes) { [ { kind: "owner_pay", amount: "1200", basis: "each", note: "Both owners" }, { kind: "extra_hours", employee_id: worker.id, hours: "5" } ] }

    it "keeps legacy instructions readable for manual review without guessing a person, split or saved job" do
      expect(service.proposals).to eq([])
      expect(service.manual_review_warnings.join).to include("total/each", "no job or rate is inferred")
      expect(service.apply_to(rows, reviewed: [], confirmed: false)).to eq(rows)
      expect(period.payroll_items.count).to eq(0)
    end
  end
end

RSpec.describe 'Configured entry import provenance' do
  let(:company) { create(:company) }
  let(:owner) { create(:employee, :salary, company: company, salary_type: 'variable', pay_rate: 0) }
  let!(:field) { PayrollStandingChange.create!(company: company, employee: owner, kind: 'owner_pay', required: true) }
  let(:period) { create(:pay_period, company: company) }
  let(:source) { PayrollSubmissionPeriod.create!(company: company, pay_period: period, source: 'pay_period', start_date: period.start_date, end_date: period.end_date) }
  def revision(number, row)
    source.submissions.create!(company: company, revision: number, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32),
      change_rows: [ { 'kind' => 'owner_pay', 'employee_id' => owner.id, 'standing_change_id' => field.id }.merge(row) ])
  end

  [ :deactivated, :none_disabled, :employee_inactive, :job_inactive ].each do |state|
    it "records and skips stale none when #{state}" do
      row = { 'skipped' => true, 'label' => "Jordan's hours" }
      if state == :job_inactive
        worker = create(:employee, company: company)
        rate = create(:employee_wage_rate, employee: worker)
        field.update!(employee: worker, kind: 'extra_hours', employee_wage_rate: rate)
        row.merge!('kind' => 'extra_hours', 'employee_id' => worker.id, 'employee_wage_rate_id' => rate.id)
      end
      answer = revision(1, row)
      case state
      when :deactivated then field.update!(active: false)
      when :none_disabled then field.update!(allow_none: false)
      when :employee_inactive then owner.update!(status: 'inactive')
      when :job_inactive then change_wage_rate!(field.employee_wage_rate, active: false)
      end
      service = PayrollSubmissions::ImportChanges.new(submission: answer, pay_period: period)
      expect(service.manual_review_warnings.join).to include("Jordan's hours", 'Enter the value or ask the client')
      service.apply_to([], reviewed: [], confirmed: true)
      expect { service.apply_period_decisions!(actor: nil) }.not_to change(PayrollEntryResolution, :count)
      expect(service.review_decisions).to include(include(decision: 'stale_none', standing_change_id: field.id, revision: 1, reason: /not applied/))
    end
  end

  it 'stores audited none provenance and replaces only client resolutions on a new revision' do
    first = revision(1, 'skipped' => true)
    service = PayrollSubmissions::ImportChanges.new(submission: first, pay_period: period)
    service.apply_to([], reviewed: [], confirmed: true)
    expect { service.apply_period_decisions!(actor: nil) }.to change(PayrollEntryResolution, :count).by(1)
    resolution = PayrollEntryResolution.last
    expect(resolution.source_evidence).to eq('submission_id' => first.id, 'revision' => 1)
    expect(AuditLog.where(action: 'payroll_entry_resolutions#save', record_id: period.id).last.metadata.dig('resolution', 'source_evidence')).to eq(resolution.source_evidence)
    expect(PayrollExpectedEntries.new(period).payload[:fields].sole).to include(status: 'none', source_revision: 1)
    second = revision(2, 'amount' => '1200')
    next_service = PayrollSubmissions::ImportChanges.new(submission: second, pay_period: period)
    rows = next_service.apply_to([ { employee_id: owner.id } ], reviewed: [ { change_index: 0, amount: '1200' } ], confirmed: true)
    expect(rows.sole[:client_change_evidence]).to include(standing_change_id: field.id, revision: 2, submission_id: second.id)
    next_service.apply_period_decisions!(actor: nil)
    expect(PayrollEntryResolution.exists?(resolution.id)).to be(false)
    create(:payroll_item, company: company, pay_period: period, employee: owner, salary_override: 1200,
      custom_columns_data: { client_change_evidence: rows.sole[:client_change_evidence], period_pay_evidence: rows.sole[:period_pay_evidence] })
    expect(PayrollExpectedEntries.new(period).payload[:fields].sole).to include(status: 'filled', source_revision: 2)
    third = revision(3, 'amount' => '1400')
    proposal = PayrollSubmissions::ImportChanges.new(submission: third, pay_period: period).proposals.sole
    expect(proposal).to include(previous_value: '1200', amount: '1400')
    expect { second.update!(change_rows: []) }.to raise_error(ActiveRecord::RecordInvalid, /cannot be edited/)
  end

  it 'maps configured extra hours to the saved employee and job with revision evidence' do
    worker = create(:employee, company: company)
    rate = create(:employee_wage_rate, employee: worker, rate: 20)
    hours_field = PayrollStandingChange.create!(company: company, employee: worker, employee_wage_rate: rate, kind: 'extra_hours')
    rows = PayrollSubmissions::ChangeRows.normalize!([
      { kind: 'owner_pay', employee_id: owner.id, standing_change_id: field.id, skipped: true },
      { kind: 'extra_hours', employee_id: worker.id, standing_change_id: hours_field.id, employee_wage_rate_id: rate.id, regular_hours: '4', overtime_hours: '2.5' }
    ], company_id: company.id)
    submission = source.submissions.create!(company: company, revision: 1, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), change_rows: rows)
    service = PayrollSubmissions::ImportChanges.new(submission: submission, pay_period: period)
    baselines = { "#{submission.id}:1" => { "baseline_regular_hours" => "0.0", "baseline_overtime_hours" => "0.0",
      "saved_paycheck_fingerprint" => "missing", "preview_token" => "tok-1" } }
    result = service.apply_to([], reviewed: [ { change_index: 1, regular_hours: '4', overtime_hours: '2.5', preview_token: 'tok-1' } ], confirmed: true, previewed_baselines: baselines).sole
    expect(result).to include(employee_id: worker.id, client_extra_hours: include(hours: '6.5', regular_hours: '4', overtime_hours: '2.5', employee_wage_rate_id: rate.id, rate: '20.0'))
    expect(result[:client_change_evidence]).to include(standing_change_id: hours_field.id, revision: 1, delta_regular_hours: '4.0', delta_overtime_hours: '2.5', gross_pay_delta: '155.00')
  end

  it 'requires a reason for a reviewed adjustment and records it' do
    service = PayrollSubmissions::ImportChanges.new(submission: revision(1, 'amount' => '1200'), pay_period: period)
    input = [ { change_index: 0, amount: '1300' } ]
    expect { service.apply_to([ { employee_id: owner.id } ], reviewed: input, confirmed: true) }.to raise_error(ArgumentError, /reason/)
    input.first[:reason] = 'Client confirmed correction'
    service.apply_to([ { employee_id: owner.id } ], reviewed: input, confirmed: true)
    expect(service.review_decisions.sole).to include(reason: 'Client confirmed correction', reviewed_value: '1300')
  end
end
