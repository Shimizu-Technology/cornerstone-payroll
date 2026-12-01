# frozen_string_literal: true

require "rails_helper"

RSpec.describe QuickbooksHistory::ClientBootstrapApplyService do
  before { FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("historical-payroll")) }

  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let!(:batch) do
    QuickbooksHistory::ImportService.new(company: company, files: quickbooks_history_uploads, actor: actor).call.batch
  end

  after do
    cleanup_quickbooks_history_uploads
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("historical-payroll"))
  end

  it "previews and atomically prepares every QuickBooks worker after history is applied" do
    review_historical_workers_as_archive_only(batch, actor: actor)
    QuickbooksHistory::LifecycleService.new(batch: batch, actor: actor).apply!(
      acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT
    )
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call

    expect(bootstrap).to be_ready_to_apply
    expect(bootstrap.preview_summary).to include(
      "worker_count" => 3,
      "active_employee_count" => 2,
      "inactive_employee_count" => 1,
      "variable_pay_employee_count" => 1
    )

    expect do
      described_class.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to change(Employee, :count).by(3)
      .and change(EmployeeWageRate, :count).by(3)
      .and change(EmployeePayrollField, :count).by(2)
      .and change(EmployeeW4Election, :count).by(3)

    expect(bootstrap.reload).to be_applied
    expect(batch.reload).to be_applied
    expect(batch.historical_workers.where(mapping_status: "exact_match").count).to eq(3)
    expect(batch.historical_paychecks.where(employee_id: nil)).to be_empty

    active = company.employees.find_by!(first_name: "Alice")
    # M3-4: the prepared worker's starting pay and wage rate are recorded as history.
    expect(active.employee_compensation_changes.sole).to have_attributes(source: "quickbooks_history", pay_rate: active.pay_rate)
    expect(active.employee_wage_rates.flat_map(&:employee_wage_rate_versions).size).to eq(active.employee_wage_rates.size)
    expect(active).to have_attributes(
      status: "active",
      hire_date: nil,
      address_line1: nil,
      configuration_source: "quickbooks_history",
      configuration_review_status: "needs_review",
      document_readiness_required: false,
      roth_retirement_rate: 0.04.to_d,
      employer_roth_match_rate: 0.04.to_d
    )
    expect(active.employee_document_requirements).to be_empty
    expect(active.employee_payroll_fields.joins(:payroll_field_definition).pluck("payroll_field_definitions.name", :amount)).to eq(
      [ [ "Health Insurance", 105.to_d ] ]
    )
    expect(active.employee_w4_elections.sole).to have_attributes(
      source: "quickbooks_history",
      created_by_id: actor.id,
      effective_on: Date.current
    )

    commission = company.employees.find_by!(first_name: "Charlie")
    expect(commission).to have_attributes(employment_type: "salary", salary_type: "variable", pay_rate: 0.to_d)
    expect(commission.employee_payroll_fields.joins(:payroll_field_definition).pluck("payroll_field_definitions.category", :amount)).to eq(
      [ [ "loan", 25.to_d ] ]
    )
  end


  it "prepares a pre-tax health item inactive and flags the item by name in preview and assignment" do
    rows = employee_details_rows.map do |row|
      row.map { |cell| cell.is_a?(String) ? cell.sub("Deductions: Health Insurance:", "Deductions: Health Insurance Pre-Tax:") : cell }
    end
    target = create(:company, organization: company.organization)
    actor = create(:user, company: target, role: "admin")
    import = QuickbooksHistory::ImportService.new(company: target,
      files: authoritative_quickbooks_files(details: payroll_details_rows, history: paycheck_history_rows, employee_details: rows),
      actor: actor).call.batch
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: import, actor: actor).call

    expect(bootstrap).to be_ready_to_apply
    expect(bootstrap.warnings.pluck("message").join).to include("Health Insurance Pre-Tax: imported inactive")
    described_class.new(bootstrap: bootstrap, actor: actor, acknowledgement: described_class::ACKNOWLEDGEMENT).call

    field = import.company.payroll_field_definitions.find_by!(name: "Health Insurance Pre-Tax")
    expect(field).to have_attributes(active: false, tax_treatment: "pre_tax_deduction")
    expect(field.employee_payroll_fields.sole).to have_attributes(active: false, notes: /Cornerstone must confirm/)
  end

  it "is idempotent after a successful apply" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    service = described_class.new(bootstrap: bootstrap, actor: actor, acknowledgement: described_class::ACKNOWLEDGEMENT)

    first = service.call
    expect { service.call }.not_to change(Employee, :count)
    expect(service.call).to eq(first)
  end

  it "rejects a non-empty client and leaves all live records unchanged" do
    create(:employee, company: company, department: create(:department, company: company))
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call

    expect(bootstrap).not_to be_ready_to_apply
    expect(bootstrap.validation_errors).to include(/clean client/)
    expect do
      described_class.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to raise_error(ArgumentError, /clean client/)
    expect(company.employees.count).to eq(1)
    expect(batch.historical_workers.where.not(employee_id: nil)).to be_empty
  end

  it "requires an authorized manager or administrator and the exact acknowledgement" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    accountant = create(:user, company: company, organization: company.organization, role: "accountant")

    expect do
      described_class.new(bootstrap: bootstrap, actor: accountant, acknowledgement: described_class::ACKNOWLEDGEMENT).call
    end.to raise_error(QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized, /manager or administrator/)
    expect do
      described_class.new(bootstrap: bootstrap, actor: actor, acknowledgement: "yes").call
    end.to raise_error(ArgumentError, /Type PREPARE CLEAN CLIENT EMPLOYEES/)
  end

  it "rejects a deactivated administrator at preview, queue, and apply service boundaries" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    actor.update_columns(active: false)

    expect do
      QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor.reload).call
    end.to raise_error(QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized, /manager or administrator/)
    expect do
      QuickbooksHistory::ClientBootstrapEnqueueService.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to raise_error(QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized, /manager or administrator/)
    expect do
      described_class.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to raise_error(QuickbooksHistory::ClientBootstrapAuthorization::NotAuthorized, /manager or administrator/)
    expect(company.employees).to be_empty
  end

  it "returns a concurrently applied bootstrap instead of rewriting its preview" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    allow(batch).to receive(:lock!).and_wrap_original do |original|
      bootstrap.update_columns(status: "applied", applied_at: Time.current, applied_by_id: actor.id)
      original.call
    end
    allow(QuickbooksHistory::ClientBootstrapPlan).to receive(:new).and_call_original

    result = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call

    expect(result.reload).to be_applied
    expect(QuickbooksHistory::ClientBootstrapPlan).not_to have_received(:new)
  end

  it "persists a durable dispatch and recovers when the job adapter becomes available" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    allow(QuickbooksHistory::ClientBootstrapJob).to receive(:perform_later).and_raise(StandardError, "private adapter failure")

    result = nil
    expect do
      result = QuickbooksHistory::ClientBootstrapEnqueueService.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to change(HistoricalClientBootstrapDispatch, :count).by(1)

    dispatch = bootstrap.historical_client_bootstrap_dispatches.sole
    expect(result.enqueued).to be(false)
    expect(bootstrap.reload).to be_pending
    expect(dispatch.reload.enqueued_at).to be_nil
    expect(dispatch.last_error).to eq("private adapter failure")
    expect(dispatch.dispatch_attempts).to eq(1)
    expect(dispatch.attempt_token).to eq(bootstrap.apply_started_at.iso8601(6))

    allow(QuickbooksHistory::ClientBootstrapJob).to receive(:perform_later).and_call_original
    expect do
      HistoricalClientBootstrapDispatch.dispatch_pending!
    end.to have_enqueued_job(QuickbooksHistory::ClientBootstrapJob).with(
      bootstrap.id, actor.id, bootstrap.apply_started_at.iso8601(6)
    )
    expect(dispatch.reload.enqueued_at).to be_present
    expect(dispatch.last_error).to be_nil
  end

  it "backfills a durable dispatch for an already-pending preparation" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    bootstrap.update!(status: "pending", apply_started_at: Time.current)

    expect do
      result = QuickbooksHistory::ClientBootstrapEnqueueService.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
      expect(result.enqueued).to be(true)
    end.to change(HistoricalClientBootstrapDispatch, :count).by(1)
      .and have_enqueued_job(QuickbooksHistory::ClientBootstrapJob).with(
        bootstrap.id, actor.id, bootstrap.apply_started_at.iso8601(6)
      )
  end

  it "rejects plan drift between preview and apply" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    company.update!(pay_frequency: "weekly")

    expect do
      described_class.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to raise_error(ArgumentError, /preview changed/)
    expect(company.employees).to be_empty
  end

  it "does not preview or apply employee setup after the archive is locked" do
    batch.update!(status: "locked", locked_at: Time.current, locked_by: actor)

    expect do
      QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    end.to raise_error(ArgumentError, /previewed or applied, not locked/)

    batch.update_columns(status: "previewed", locked_at: nil, locked_by_id: nil)
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    batch.update!(status: "locked", locked_at: Time.current, locked_by: actor)

    expect do
      described_class.new(
        bootstrap: bootstrap,
        actor: actor,
        acknowledgement: described_class::ACKNOWLEDGEMENT
      ).call
    end.to raise_error(ArgumentError, /previewed or applied, not locked/)
    expect(company.employees).to be_empty
  end

  it "rolls back every employee and link when any setup write fails" do
    bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
    service = described_class.new(
      bootstrap: bootstrap,
      actor: actor,
      acknowledgement: described_class::ACKNOWLEDGEMENT
    )
    allow(service).to receive(:create_wage_rates!).and_raise(ActiveRecord::RecordInvalid.new(EmployeeWageRate.new))

    expect { service.call }.to raise_error(ActiveRecord::RecordInvalid)
    expect(company.employees).to be_empty
    expect(batch.historical_workers.where.not(employee_id: nil)).to be_empty
    expect(batch.historical_paychecks.where.not(employee_id: nil)).to be_empty
    expect(bootstrap.reload).to be_previewed
  end
end
