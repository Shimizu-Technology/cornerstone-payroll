# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Paper check catch-up", :check_write_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: RSpec.current_example.metadata[:demo] == true) }
  let(:actor) { create(:user, :admin, company:) }
  let(:endpoint) { "/api/v1/admin/check_catch_ups" }
  let(:workflow) { CheckCatchUps::Workflow.new(company:, actor:) }
  let(:today) { PayrollBusinessClock.today }
  let(:check) { create(:non_employee_check, company:) }
  let(:period) { payroll(Date.new(2026, 8, 15)) }
  let(:fit) { fit_check(period) }

  around { |example| travel_to(Time.utc(2027, 1, 1, 16)) { example.run } }

  before do
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(actor)
  end

  def payroll(ending, amount: 100)
    period = create(:pay_period, :committed, company:, start_date: ending - 13, end_date: ending, pay_date: ending + 10)
    create(:payroll_item, company:, employee: create(:employee, company:), pay_period: period,
      withholding_tax: amount, additional_withholding: 0, social_security_tax: 100, employer_social_security_tax: 100)
    PayrollLiabilityPostingService.post!(pay_period: period, actor:)
    period
  end

  def fit_check(pay_period, **options)
    create(:non_employee_check, company:, pay_period:, amount: 100, payment_date: pay_period&.pay_date,
      payable_to: "Treasurer of Guam", check_type: "tax_deposit", **options)
  end

  def save(*checks, **choice)
    workflow.save!(preview_id: workflow.preview!(cutoff: today).id, selections: checks.map { |c| { id: c.id, **choice } })
  end

  def execute(preview)
    workflow.execute!(preview_id: preview.id, confirmed_by: "staff", note: "Confirmed against paper log")
  end

  def reverse(record)
    workflow.reverse!(id: record.id, reason: "Incorrect assumption")
  end

  it "freezes an inclusive Guam preview, records real provenance and reverses only once" do
    check.update!(created_at: Time.utc(2026, 12, 31, 16))
    create(:non_employee_check, company:)
    post "#{endpoint}/preview", params: { cutoff: "2027-01-01" }, as: :json
    expect(response).to have_http_status(:created), response.body
    draft = response.parsed_body
    expect(draft["rows"].sole).to include("id" => check.id, "assumed_date" => "2027-01-01",
      "original_date" => "2026-05-02", "date_conflict" => true, "year_change" => true)
    post "#{endpoint}/save_preview", params: { preview_id: draft["id"], selections: [ { id: check.id } ] }, as: :json
    expect(response).to have_http_status(:created), response.body
    inputs = { preview_id: response.parsed_body["id"], confirmed_by: "client", note: "Paper log reviewed" }
    post "#{endpoint}/execute", params: inputs, as: :json
    expect(response).to have_http_status(:created), response.body
    receipt = response.parsed_body["records"].sole
    # Created 4 PM UTC on Dec 31: already Jan 1 in Guam, the history's default.
    expect(receipt["default_date"]).to eq("2027-01-01")
    record = CheckCatchUp.find(receipt["id"])
    expect(record).to have_attributes(confirmed_by: "client", note: inputs[:note], recorded_by: actor)
    expect(check.reload).to have_attributes(issued_outside_app: true, payment_date: today - 1, paid_at: Time.current,
      paid_by: actor, printed_at: nil, prepared_at: nil, confirmation_number: nil)
    expect(RemittanceSettlement.count).to eq(0)
    post "#{endpoint}/execute", params: inputs, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    post "#{endpoint}/#{record.id}/reverse", params: { reason: "Wrong check selected" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(check.reload).to have_attributes(issued_outside_app: false, payment_date: Date.new(2026, 5, 2), paid_at: nil, paid_by: nil)
    expect { reverse(record) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { check.mark_paid!(actor:, payment_date: today) }.to raise_error(NonEmployeeCheck::PaymentStateError, /package/)
    expect(AuditLog.where(action: "check_catch_ups#reversed", record_id: record.id)).to exist
  end

  it "audits each step once and shows the original confirmation and trimmed reason in pay run Activity" do
    payment = fit_check(nil, payment_date: period.pay_date)
    post "#{endpoint}/preview", params: { cutoff: today }, as: :json
    draft_id = response.parsed_body.fetch("id")
    post "#{endpoint}/save_preview", params: { preview_id: draft_id, selections: [ { id: payment.id } ] }, as: :json
    post "#{endpoint}/execute", params: { preview_id: response.parsed_body.fetch("id"), confirmed_by: "staff", note: " Paper log " }, as: :json
    id = response.parsed_body.fetch("records").sole.fetch("id")
    post "#{endpoint}/#{id}/reverse", params: { reason: " Wrong check " }, as: :json
    expect(response).to have_http_status(:ok), response.body

    logs = AuditLog.where(company_id: company.id).where("action LIKE 'check_catch_ups#%'").order(:id)
    expect(logs.pluck(:action)).to eq(%w[check_catch_ups#preview check_catch_ups#saved check_catch_ups#recorded check_catch_ups#reversed])
    expect(logs.first.record_id).to eq(draft_id)
    feed = RecordActivityQuery.new(record_type: "pay_periods", company_id: company.id, record_id: period.id).call
    expect(feed.where(record_type: "CheckCatchUp", record_id: id)).to match_array(logs.last(2))
    logs.last(2).each do |log|
      expect(log.subject_name).to eq(payment.payable_to)
      expect(log.metadata).to include("pay_period_id" => period.id, "subject_name" => payment.payable_to,
        "confirmed_by" => "staff", "note" => "Paper log", "original_date" => period.pay_date.iso8601, "issued_outside_app" => true)
    end
    expect(logs.last.metadata["reason"]).to eq("Wrong check")
  end

  it "protects provenance and rejects malformed reversal ids" do
    record = execute(save(check)).sole
    expect { workflow.reverse!(id: "#{record.id}oops", reason: "Wrong check") }.to raise_error(CheckCatchUps::Workflow::Error, /valid record/)
    expect { record.update!(note: "Amended") }.to raise_error(ActiveRecord::ReadonlyAttributeError)
    expect(record.reload).to have_attributes(note: "Confirmed against paper log", reversed_at: nil)
  end

  it "rejects execution timestamps on unsaved previews even through SQL" do
    draft = workflow.preview!(cutoff: today)
    expect do
      ApplicationRecord.transaction(requires_new: true) { draft.update_columns(executed_at: Time.current) }
    end.to raise_error(ActiveRecord::StatementInvalid, /check_catch_up_preview_execution/)
  end

  it "retains even reversed history when deleting a check or its draft run" do
    run = create(:pay_period, company:)
    check.update!(pay_period: run)
    record = execute(save(check)).sole
    expect(record.pay_period_id).to be_nil
    expect(AuditLog.find_by!(action: "check_catch_ups#recorded", record_id: record.id).metadata["pay_period_id"]).to eq(run.id)
    reverse(record)
    expect(check.reload.destroy).to be(false)
    expect(check.errors[:base]).to be_present
    expect(run.reload.deletion_blocker).to match(/retained payroll or payment evidence/)
    expect(run.destroy).to be(false)
  end

  it "lists every catch-up newest first, keeping reversed ones with their reason, and only this company's" do
    other = create(:non_employee_check, company:, check_number: "7001", payable_to: "Harbor Tools", amount: 42.5,
      created_at: Time.utc(2025, 1, 1, 15))
    check.update!(created_at: Time.utc(2025, 1, 1, 13, 59))
    first = execute(save(check)).sole
    reverse(first)
    second = workflow.execute!(preview_id: save(other).id, confirmed_by: "client", note: "Client sent bank statement").sole
    # Another company's catch-up, reversed and current, never shows here.
    foreign = create(:company)
    foreign_workflow = CheckCatchUps::Workflow.new(company: foreign, actor: create(:user, :admin, company: foreign))
    foreign_check = create(:non_employee_check, company: foreign)
    foreign_record = foreign_workflow.execute!(preview_id: foreign_workflow.save!(preview_id: foreign_workflow.preview!(cutoff: today).id,
      selections: [ { id: foreign_check.id } ]).id, confirmed_by: "client", note: "Other company").sole
    expect(CheckCatchUp.where(company: foreign).ids).to eq([ foreign_record.id ])

    get endpoint, as: :json
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body["check_catch_ups"]
    expect(rows.pluck("id")).to eq([ second.id, first.id ])
    expect(rows.first).to include("non_employee_check_id" => other.id, "confirmed_by" => "client", "reversed_at" => nil,
      "payment" => { "check_number" => "7001", "payable_to" => "Harbor Tools", "amount" => "42.5" })
    expect(rows.second).to include("non_employee_check_id" => check.id, "confirmed_by" => "staff", "reversal_reason" => "Incorrect assumption")
    expect(rows.second["reversed_at"]).to be_present
    # The date the catch-up offered by default, so the page can tell a date
    # left on it from one a person entered.
    # 3 PM UTC is already the next day in Guam; 1:59 PM UTC is still the same day.
    expect(rows.first["default_date"]).to eq("2025-01-02")
    expect(rows.second["default_date"]).to eq("2025-01-01")
  end

  it "flags a payment with catch-up history, reversed included, so the page offers Void instead of Delete" do
    other = create(:non_employee_check, company:)
    reverse(execute(save(check)).sole)
    get "/api/v1/admin/non_employee_checks", as: :json
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body["non_employee_checks"].index_by { |row| row["id"] }
    expect(rows.fetch(check.id)).to include("catch_up_history" => true, "paid_at" => nil, "printed_at" => nil)
    expect(rows.fetch(other.id)).to include("catch_up_history" => false)
    get "/api/v1/admin/non_employee_checks/#{check.id}", as: :json
    expect(response.parsed_body["non_employee_check"]).to include("catch_up_history" => true)
    delete "/api/v1/admin/non_employee_checks/#{check.id}", as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Keep this payment for its catch-up history")
  end

  it "keeps who confirmed (the catch-up's choice) apart from who recorded it (paid_by) on the payment" do
    workflow.execute!(preview_id: save(check).id, confirmed_by: "client", note: "Client sent bank statement")
    get "/api/v1/admin/non_employee_checks", as: :json
    expect(response).to have_http_status(:ok), response.body
    payment = response.parsed_body["non_employee_checks"].find { |row| row["id"] == check.id }
    expect(payment["catch_up"]).to include("confirmed_by" => "client")
    expect(payment).to include("paid_by_id" => actor.id, "paid_by_name" => actor.name)
  end

  it "uses the Guam creation date when the client sends a null assumed date" do
    expect(save(check, assumed_date: nil).rows.sole.dig("decision", "assumed_date")).to eq(today.iso8601)
  end

  it "links and pays a tracked FIT check in one transaction and removes only its own link" do
    record = execute(save(fit)).sole
    expect(fit.reload.paid_at).to be_present
    expect(record.created_allocation_ids).to eq(fit.payroll_liability_check_allocations.ids).and be_present
    reverse(record)
    expect(period.check_catch_ups).to contain_exactly(record)
    expect(fit.reload.payroll_liability_check_allocations).to be_empty
  end

  it "denies managers and accountants on every endpoint, including the service" do
    %w[manager accountant].each do |role|
      user = create(:user, company:, role:)
      allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(user)
      %w[preview save_preview execute 1/reverse].each do |action|
        post "#{endpoint}/#{action}", params: { cutoff: today }, as: :json
        expect(response).to have_http_status(:forbidden)
      end
      get endpoint, as: :json
      expect(response).to have_http_status(:forbidden)
      expect { CheckCatchUps::Workflow.new(company:, actor: user).preview!(cutoff: today) }.to raise_error(CheckCatchUps::Workflow::Error)
    end
  end

  it "uses the live demo exception only, and a non-delegatable admin capability" do
    %w[preview save_preview execute reverse].each do |action_name|
      target = { controller_path: "api/v1/admin/check_catch_ups", action_name: }
      expect(StaffRolePolicy.capability_for(**target)).to eq(:catch_up_checks)
      expect(TestWorkspaceSafetyPolicy.blocked?(**target)).to be(true)
      expect(TestWorkspaceSafetyPolicy.blocked?(**target, demo: true, legacy_demo: true)).to be(true)
      expect(TestWorkspaceSafetyPolicy.blocked?(**target, demo: true)).to be(false)
    end
    expect(StaffRolePolicy::CAPABILITY_ROLES[:catch_up_checks]).to match_array(%w[admin org_admin super_admin])
  end

  it "returns a refreshable conflict when a client transfer interrupts the lock" do
    allow(CheckWriteLock).to receive(:lock!).and_raise(CheckWriteLock::OrganizationChanged, "moved")
    post "#{endpoint}/preview", params: { cutoff: today }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "organization_changed")
    expect(response.parsed_body["error"]).to include("Refresh and retry")
    expect(CheckCatchUpPreview.count).to eq(0)

    # Any other lock error is a bug, not a refreshable conflict.
    allow(CheckWriteLock).to receive(:lock!).and_raise(CheckWriteLock::Error, "Check writes must run inside a transaction")
    expect { post "#{endpoint}/preview", params: { cutoff: today }, as: :json }.to raise_error(CheckWriteLock::Error)
  end

  it "rejects malformed selections instead of saving the default date" do
    check
    draft = workflow.preview!(cutoff: today)
    [
      [ { id: check.id, assumed_date: { value: "2026-12-31" } } ],
      [ { id: check.id, approve_1099: [ true ] } ],
      [ { id: check.id }, "stray" ]
    ].each do |selections|
      post "#{endpoint}/save_preview", params: { preview_id: draft.id, selections: }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), selections.inspect
    end
    expect(CheckCatchUpPreview.where.not(saved_at: nil)).to be_empty
    post "#{endpoint}/save_preview", params: { preview_id: draft.id, selections: [ { id: check.id, assumed_date: nil } ] }, as: :json
    expect(response).to have_http_status(:created), response.body
  end

  it "rejects payment dates before 2000 before freezing the preview" do
    expect { save(check, assumed_date: "1999-12-31") }.to raise_error(CheckCatchUps::Workflow::Error, /2000 or later/)
    expect { save(check, assumed_date: "-9999-01-01") }.to raise_error(CheckCatchUps::Workflow::Error)
    expect(CheckCatchUpPreview.where.not(saved_at: nil)).to be_empty
  end

  it "rejects future dates, unknown or repeated checks, draft execution and missing provenance" do
    expect { workflow.preview!(cutoff: today + 1) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { save(check, assumed_date: today + 1) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { save(check, check) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { save(create(:non_employee_check)) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { execute(workflow.preview!(cutoff: today)) }.to raise_error(CheckCatchUps::Workflow::Error)
    preview = save(check)
    expect { workflow.execute!(preview_id: preview.id, confirmed_by: "staff", note: " ") }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { workflow.execute!(preview_id: preview.id, confirmed_by: "bank", note: "Outside") }.to raise_error(CheckCatchUps::Workflow::Error)
    expect(check.reload.paid_at).to be_nil
  end

  it "lists and refuses every non-paper method, a confirmation, a void and a paid check" do
    payments = (NonEmployeeCheck::PAYMENT_METHODS - [ "check" ]).map { |method| create(:non_employee_check, company:, payment_method: method) }
    payments << create(:non_employee_check, company:, confirmation_number: "receipt")
    payments << create(:non_employee_check, company:, voided: true)
    payments << create(:non_employee_check, company:, paid_by: actor, paid_at: Time.current, printed_at: Time.current)
    preview = workflow.preview!(cutoff: today)
    expect(preview.rows.pluck("exclusion")).to eq([ "not_paper" ] * 6 + %w[confirmation voided paid])
    payments.each do |payment|
      expect { workflow.save!(preview_id: preview.id, selections: [ { id: payment.id } ]) }.to raise_error(CheckCatchUps::Workflow::Error)
    end
  end

  it "protects the ordinary paper and electronic constraints and restricts the outside flag even for raw SQL" do
    paid = { paid_at: Time.current, paid_by_id: actor.id }
    invalid = [ paid, paid.merge(payment_method: "eftps"), { issued_outside_app: true } ]
    [ { payment_method: "ach", confirmation_number: "real" }, { printed_at: Time.current },
      { prepared_at: Time.current }, { prepared_source_updated_at: Time.current }, { print_count: 1 } ].each do |fields|
      invalid << paid.merge(issued_outside_app: true, **fields)
    end
    check
    invalid.each do |attrs|
      expect do
        ApplicationRecord.transaction(requires_new: true) { NonEmployeeCheck.where(id: check.id).update_all(attrs) }
      end.to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
    end
  end

  it "recalculates the date conflict for an edited date" do
    check = create(:non_employee_check, company:, payment_date: today - 5)
    draft = workflow.preview!(cutoff: today)
    expect(draft.rows.sole["date_conflict"]).to be(true)
    preview = save(check, assumed_date: (today - 5).iso8601)
    expect(preview.rows.sole["date_conflict"]).to be(false)
    expect(preview.rows.sole["decision"]).to include("date_conflict" => false)
  end

  it "requires individual 1099 decisions, preserving the edited tax year and real printed history" do
    contractor = create(:employee, company:, employment_type: "contractor")
    printed = create(:non_employee_check, company:, check_type: "contractor", printed_at: 1.month.ago, print_count: 2)
    named = create(:non_employee_check, company:, payable_to: contractor.full_name, check_type: "vendor")
    draft = workflow.preview!(cutoff: today)
    expect(draft.rows.pluck("tax_year_1099")).to eq([ 2027, 2027 ])
    expect do
      workflow.save!(preview_id: draft.id, selections: [ { id: printed.id, approve_1099: true }, { id: named.id } ])
    end.to raise_error(CheckCatchUps::Workflow::Error, /1099/)
    preview = save(printed, assumed_date: "2026-12-31", approve_1099: true)
    expect(preview.rows.sole["year_change"]).to be(false)
    expect(preview.rows.sole["decision"]).to include("tax_year_1099" => 2026, "year_change" => false)
    execute(preview)
    expect(printed.reload).to have_attributes(printed_at: 1.month.ago, print_count: 2, issued_outside_app: false,
      payment_date: Date.new(2026, 12, 31))
    expect(printed).to be_caught_up
    expect(named.reload.paid_at).to be_nil
    expect { printed.mark_printed! }.to raise_error(ArgumentError, /Historical/)
  end

  def collision(amount: 200)
    item = period.payroll_items.first
    item.update_columns(check_number: "000123", net_pay: amount)
    item
  end

  let(:separate) { { separate_instrument: true, separate_reason: "Reviewed separate check stocks" } }

  it "excludes even undelivered payroll collisions on linked checks and refuses all equal amounts" do
    fit.update!(check_number: "123")
    item = collision(amount: fit.amount)
    row = workflow.preview!(cutoff: today).rows.sole
    expect(row["collision"]).to eq("supersede_only")
    expect(row["collisions"].sole["id"]).to eq(item.id)
    expect { save(fit, **separate) }.to raise_error(CheckCatchUps::Workflow::Error, /supersession/)
    item.update_columns(voided: true)
    expect(workflow.preview!(cutoff: today).rows.sole["collisions"]).to be_empty
  end

  it "requires a reason, binds both versions and audits a separate instrument" do
    check.update!(check_number: "0123")
    item = collision
    expect { save(check) }.to raise_error(CheckCatchUps::Workflow::Error, /separate/)
    expect { save(check, separate_instrument: true) }.to raise_error(CheckCatchUps::Workflow::Error)
    preview = save(check, **separate)
    item.update_columns(net_pay: 201)
    expect { execute(preview) }.to raise_error(CheckCatchUps::Workflow::Stale)
    preview = save(check, **separate)
    check.update!(memo: "Corrected")
    expect { execute(preview) }.to raise_error(CheckCatchUps::Workflow::Stale)
    record = execute(save(check, **separate)).sole
    audit = AuditLog.find_by!(action: "check_catch_ups#recorded", record_id: record.id)
    expect(audit.metadata.dig("decision", "separate_reason")).to eq(separate[:separate_reason])
  end

  it "detects a new collision at execution, ignoring checks on voided payrolls" do
    check.update!(check_number: "0123")
    preview = save(check)
    collision
    expect { execute(preview) }.to raise_error(CheckCatchUps::Workflow::Stale)
    period.update_columns(correction_status: "voided")
    expect(workflow.preview!(cutoff: today).rows.sole["collisions"]).to be_empty
  end

  it "leaves a superseded duplicate out" do
    item = collision
    item.update_columns(check_printed_at: Time.current, payment_delivery_method: "paper_check")
    check.update!(check_number: "123", check_type: "other", amount: item.net_pay, printed_at: Time.current, payable_to: item.employee.full_name)
    create(:check_event, payroll_item: item, user: actor, event_type: "delivered", effective_on: today)
    CheckSupersessionRolloutApproval.create!(company:, approved_by: create(:user, company:, role: "org_admin"),
      reason: "Verified paper duplicate", approved_at: Time.current)
    NonEmployeeCheckSupersessionService.new(check:, actor:).supersede!(payroll_item_id: item.id,
      reason: "Verified same issued physical check", recipient_verified: true)
    expect { save(check) }.to raise_error(CheckCatchUps::Workflow::Error, /superseded/)
  end

  def allocate(payment, payroll = period, category: CheckCatchUps::FitLinks::CATEGORY)
    entries = payroll.payroll_liability_postings.first.entries.where(category:)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: payment, entry_ids: entries.ids)
  end

  it "retains existing FIT reservations when reversing" do
    allocate(fit)
    original = fit.reload.payroll_liability_check_allocations.ids
    record = execute(save(fit)).sole
    expect(record.created_allocation_ids).to be_empty
    reverse(record)
    expect(fit.reload.payroll_liability_check_allocations.ids).to eq(original)
  end

  it "never links GRT or pre-tracking FIT and refuses existing allocations on either" do
    early = payroll(Date.new(2026, 6, 15))
    early_check = fit_check(early)
    expect { save(check, pay_period_id: period.id) }.to raise_error(CheckCatchUps::Workflow::Error)
    expect { save(early_check, pay_period_id: early.id) }.to raise_error(CheckCatchUps::Workflow::Error)
    execute(save(check, early_check))
    expect(PayrollLiabilityCheckAllocation.count).to eq(0)

    grt = fit_check(period, check_type: "grt")
    allocate(grt)
    expect { save(grt) }.to raise_error(CheckCatchUps::Workflow::Error, /non_fit_allocation/)
    old = fit_check(early)
    allocate(old, early)
    expect { save(old) }.to raise_error(CheckCatchUps::Workflow::Error, /pre_tracking_allocation/)
  end

  it "rejects a wrong recipient, amount, payroll, category, multiple payrolls and reversed postings" do
    other = payroll(Date.new(2026, 9, 15))
    allocate(fit)
    fit.update_columns(payable_to: "Other authority")
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /wrong_recipient/)
    fit.update_columns(payable_to: "Treasurer of Guam", amount: 120)
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /invalid_allocation/)
    fit.update_columns(amount: 100, pay_period_id: other.id)
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /invalid_allocation/)
    fit.update_columns(pay_period_id: period.id)
    wrong = fit_check(period, payable_to: PayrollLiabilityPostingService::US_TREASURY)
    allocate(wrong, category: "social_security_employee")
    wrong.update_columns(payable_to: "Treasurer of Guam")
    expect { save(wrong) }.to raise_error(CheckCatchUps::Workflow::Error, /invalid_allocation/)
    PayrollLiabilityPostingService.reverse!(pay_period: period, actor:, reason: "Correct payroll")
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /invalid_allocation/)

    third = payroll(Date.new(2026, 10, 15))
    split = fit_check(nil, amount: 200)
    ids = [ other, third ].flat_map { |p| p.payroll_liability_postings.first.entries.where(category: CheckCatchUps::FitLinks::CATEGORY).ids }
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: split, entry_ids: ids)
    expect { save(split) }.to raise_error(CheckCatchUps::Workflow::Error, /invalid_allocation/)
  end

  it "never offers a November 30 payroll for a $100 check created June 30 UTC and dated July 1 in Guam" do
    payroll(Date.new(2026, 11, 30))
    payment = fit_check(nil, created_at: Time.utc(2026, 6, 30, 16), payment_date: Date.new(2026, 7, 1))
    row = workflow.preview!(cutoff: today).rows.sole
    expect(row).to include("assumed_date" => "2026-07-01", "exclusion" => "no_unique_fit_balance")
    expect(row).not_to have_key("pay_period_id")
    expect { save(payment) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
  end

  it "bounds FIT links by both dates and includes the Guam creation day itself" do
    payment = fit_check(nil, created_at: Time.utc(2026, 8, 14, 16), payment_date: period.end_date - 1)
    expect { save(payment) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
    payment.update!(payment_date: period.end_date, created_at: Time.utc(2026, 8, 14, 12))
    expect { save(payment) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
    payment.update!(created_at: Time.utc(2026, 8, 14, 16))
    expect(save(payment).rows.sole["pay_period_id"]).to eq(period.id)
    expect { save(payment, assumed_date: period.end_date - 1) }.to raise_error(CheckCatchUps::Workflow::Error, /precede/)
  end

  it "checks competitors after the cutoff without offering them, including at execution" do
    fit.update!(created_at: 2.days.ago)
    draft = workflow.preview!(cutoff: today - 1)
    saved = workflow.save!(preview_id: draft.id, selections: [ { id: fit.id } ])
    fit_check(nil)
    expect { execute(saved) }.to raise_error(CheckCatchUps::Workflow::Stale)
    expect(workflow.preview!(cutoff: today - 1).rows.sole).to include("id" => fit.id, "exclusion" => "ambiguous_fit_checks")
  end

  it "requires the exact unreserved balance, one active payroll and a fresh preview" do
    standalone = fit_check(nil)
    expect { save(standalone) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
    period
    preview = save(standalone)
    fit
    expect { execute(preview) }.to raise_error(CheckCatchUps::Workflow::Stale)
    expect { save(standalone) }.to raise_error(CheckCatchUps::Workflow::Error, /ambiguous_fit_checks/)
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /ambiguous_fit_checks/)
    fit.update!(amount: 80)
    preview = save(standalone)
    payroll(Date.new(2026, 10, 15))
    expect { execute(preview) }.to raise_error(CheckCatchUps::Workflow::Stale)
    expect { save(standalone) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
    fit.update!(amount: 100)
    allocate(fit_check(period, amount: 20))
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /no_unique/)
    fit.update!(amount: 80)
    expect(execute(save(fit)).sole.created_allocation_ids).to be_present
  end

  it "rolls back every payment, link and audit if the final provenance write fails" do
    preview = save(fit, check)
    allow(CheckCatchUp).to receive(:create!).and_call_original
    allow(CheckCatchUp).to receive(:create!).with(hash_including(non_employee_check: check)).and_raise(ActiveRecord::RecordInvalid)
    expect { execute(preview) }.to raise_error(ActiveRecord::RecordInvalid)
    expect([ fit.reload.paid_at, check.reload.paid_at, preview.reload.executed_at ]).to all(be_nil)
    expect([ PayrollLiabilityCheckAllocation.count, CheckCatchUp.count, AuditLog.where(action: "check_catch_ups#recorded").count ]).to eq([ 0, 0, 0 ])
  end

  def exports(periods)
    reports = [ 3, 4 ].map do |quarter|
      report = Form941GuAggregator.new(company, 2026, quarter)
      [ report.generate, report.recorded_daily_liabilities(range: Date.new(2026, 7, 1)..Date.new(2026, 12, 31)) ]
    end
    # Parsed back from JSON: the same values and types on both sides, and
    # hashes compared by content, so the order their keys were built in
    # (an unordered grouping, say) can't fail the comparison.
    JSON.parse([ reports, periods.map { |p| Form500Generator.default_fields(company:, pay_period: p.reload) },
      PayrollItem.where(company:).order(:id).map(&:attributes) ].to_json)
  end

  it "clears each Guam balance from June 30 through November 30 without changing Treasury, payroll, 941 schedules or Form 500" do
    endings = [ Date.new(2026, 6, 30) ] + (7..11).flat_map { |month| date = Date.new(2026, month, 15); [ date, date.end_of_month ] }
    periods = endings.map.with_index { |ending, i| payroll(ending, amount: 100 + i) }
    checks = periods.map.with_index do |p, i|
      payment = fit_check(i < 4 ? nil : p, amount: 100 + i, payment_date: p.pay_date)
      allocate(payment, p) if i >= 4
      payment
    end
    stable = lambda do |value|
      case value
      when Hash then value.to_h { |key, item| [ key, key.to_s == "entry_ids" ? item.sort : stable.call(item) ] }
      when Array then value.map { |item| stable.call(item) }
      else value
      end
    end
    outstanding = -> { stable.call(PayrollLiabilityCenterService.new(company:).call[:obligations]).group_by { |row| row[:authority] } }
    before = outstanding.call
    filings = exports(periods)
    expect(before.fetch(CheckCatchUps::FitLinks::AUTHORITY).pluck(:outstanding_amount)).to all(be_positive)
    execute(save(*checks))
    after = outstanding.call
    expect(after.fetch(CheckCatchUps::FitLinks::AUTHORITY).pluck(:outstanding_amount)).to eq([ 0 ] * 11)
    treasury = PayrollLiabilityPostingService::US_TREASURY
    expect(after.fetch(treasury)).to eq(before.fetch(treasury))
    expect(exports(periods)).to eq(filings)
    expect(RemittanceSettlement.count).to eq(0)
  end

  def activate
    ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor:, expected_id: nil, checks: { "payer" => "Reviewed" })
  end

  def receipt(payment, **overrides)
    { authority: CheckCatchUps::FitLinks::AUTHORITY, payer: "cornerstone", payer_name: "Firm", method: "check",
      reference: payment.check_number || "Receipt-123", amount: 100, settled_on: "2026-09-15", evidence_kind: "reference_only",
      idempotency_key: SecureRandom.uuid, instrument_check_id: payment.id,
      intended_allocation: [ { pay_period_id: period.id, category: CheckCatchUps::FitLinks::CATEGORY, amount: 100 } ] }.merge(overrides)
  end

  def attach(payment, **overrides)
    post "/api/v1/admin/remittance_recording", params: { settlement: receipt(payment, **overrides) }, as: :json
  end

  it "keeps older fully settled payrolls available and requires independent verification by id for unnumbered checks" do
    activate
    record = execute(save(fit)).sole
    treasury = fit_check(period, amount: 200, payable_to: PayrollLiabilityPostingService::US_TREASURY,
      payment_method: "eftps", confirmation_number: "confirmed")
    entries = period.payroll_liability_postings.first.entries.where(authority: treasury.payable_to)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: treasury, entry_ids: entries.ids)
    treasury.mark_paid!(actor:, payment_date: today, confirmation_number: "confirmed")
    expect(PayrollLiabilityCenterService.new(company:).call[:obligations].pluck(:outstanding_amount)).to all(eq(0))
    get "/api/v1/admin/remittance_recording"
    expect(response.parsed_body.fetch("periods").sole["id"]).to eq(period.id)
    expect(response.parsed_body.fetch("catch_up_instruments").sole).to include("id" => fit.id, "requires_verification" => true)
    attach(fit)
    expect(response).to have_http_status(:unprocessable_entity)
    attach(fit, evidence_kind: "independently_verified")
    expect(response).to have_http_status(:unprocessable_entity)
    expect do
      attach(fit, evidence_kind: "independently_verified", verification_source: "Receipt and bank statement")
    end.not_to change(NonEmployeeCheck, :count)
    expect(response).to have_http_status(:created), response.body
    expect(RemittanceSettlement.sole.applications.sole.non_employee_check).to eq(fit)
    expect { reverse(record) }.to raise_error(CheckCatchUps::Workflow::Error)
  end

  it "leaves out an instrument whose catch-up was reversed between the preload queries" do
    activate
    execute(save(fit))
    get "/api/v1/admin/remittance_recording"
    expect(response.parsed_body.fetch("catch_up_instruments").pluck("id")).to eq([ fit.id ])
    # Simulate the reversal committing after the check query but before the
    # catch-up preload: the check is loaded with no current catch-up.
    allow_any_instance_of(NonEmployeeCheck).to receive(:current_catch_up).and_return(nil)
    get "/api/v1/admin/remittance_recording"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("catch_up_instruments")).to be_empty
  end

  it "accepts a real receipt for the exact numbered catch-up instrument only" do
    activate
    fit.update!(check_number: "00314")
    execute(save(fit))
    attach(fit, reference: "315")
    expect(response).to have_http_status(:unprocessable_entity)
    expect { attach(fit, instrument_check_id: nil, reference: "314") }.not_to change(NonEmployeeCheck, :count)
    expect(response).to have_http_status(:created), response.body
    expect(RemittanceSettlement.sole.instrument_check).to eq(fit)
    expect { attach(fit) }.not_to change(RemittanceSettlement, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("duplicate_remittance_receipt")
  end

  it "refuses named or competing pending proof, including proof arriving before reversal" do
    activation = activate
    other = create(:non_employee_check, company:)
    record = execute(save(other)).sole
    attrs = receipt(check).merge(company:, recorded_by: actor, module_switch: activation)
    RemittanceSettlement.create!(attrs)
    expect { save(check) }.to raise_error(CheckCatchUps::Workflow::Error, /proof/)
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /competing_proof/)
    RemittanceSettlement.create!(attrs.merge(instrument_check_id: other.id, idempotency_key: SecureRandom.uuid))
    expect { reverse(record) }.to raise_error(CheckCatchUps::Workflow::Error)
  end

  it "refuses reversal with a later edit, confirmation, void or reconciliation event and excludes reconciliation on selection" do
    payments = Array.new(4) { create(:non_employee_check, :with_check_number, company:) }
    records = execute(save(*payments, assumed_date: "2026-08-01"))
    payments[0].reload.update!(memo: "Later correction")
    payments[1].update_columns(confirmation_number: "new")
    payments[2].reload.void!(reason: "Bank void")
    reconciled = payments[3].reload
    CheckReconciliationEventService.new(company:, actor:, attributes: {
      source_type: "non_employee_check", source_id: reconciled.id, event_type: "cleared", effective_on: "2026-08-02",
      evidence_type: "bank_statement", evidence_reference: "Bank statement", idempotency_key: SecureRandom.uuid
    }).call
    records.each { |record| expect { reverse(record) }.to raise_error(CheckCatchUps::Workflow::Error) }
    reconciled.update_columns(paid_at: nil, paid_by_id: nil, issued_outside_app: false)
    expect { save(reconciled) }.to raise_error(CheckCatchUps::Workflow::Error, /reconciliation/)
  end

  it "reports voided unnumbered catch-ups as voided in the register and totals" do
    execute(save(check))
    check.reload.void!(reason: "Bank void")
    register = CheckRegisterService.new(company:, from: today, to: today, status: "voided").call
    expect(register[:rows].sole).to include(source_id: check.id, status: "voided", reconciliation_status: "reconciled")
    expect(register.dig(:summary, :by_status, "voided", :count)).to eq(1)
  end

  it "keeps unnumbered issues out of outstanding, clearing, replacement and numbering even on a demo", :demo do
    fit.update!(auto_generated_type: "fit_deposit")
    create(:non_employee_check, company:)
    execute(save(fit))
    expect(CheckReconciliationStatus.for(fit.reload)).to eq("issued")
    register = CheckRegisterService.new(company:, from: today, to: today).call
    expect(register[:rows].sole).to include(source_id: fit.id, status: "not_reconcilable", reconciliation_status: "not_reconcilable")
    expect(register.dig(:summary, :outstanding_count)).to eq(0)
    %w[cleared replacement_required].each do |event_type|
      expect do
        CheckReconciliationEventService.new(company:, actor:, attributes: { event_type:, source_type: "non_employee_check",
          source_id: fit.id, idempotency_key: SecureRandom.uuid }).call
      end.to raise_error(CheckReconciliationEventService::Error, /number/)
    end
    expect do
      post "/api/v1/admin/pay_periods/#{period.id}/generate_fit_check"
    end.not_to change { [ fit.reload.check_number, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect do
      CheckNumberBatchCorrectionService.new(pay_period: period, actor:, changes: [
        { "source_type" => "non_employee_check", "source_id" => fit.id, "check_number" => "98", **reviewed_worksheet_row(fit).stringify_keys }
      ]).call
    end.to raise_error(CheckNumberBatchCorrectionService::Error, /payment/)
  end

  it "refuses duplicate FIT generation after linking a standalone historical check, saying it is paid without a number" do
    period
    historical = fit_check(nil)
    execute(save(historical))
    expect { post "/api/v1/admin/pay_periods/#{period.id}/generate_fit_check" }
      .not_to change { [ NonEmployeeCheck.count, company.reload.next_check_number ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("outcome" => "paid_without_number", "check_id" => historical.id,
      "check_number" => nil, "created" => false, "number_assigned" => false)
    expect(response.parsed_body.fetch("error")).to include("already paid without a check number")
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map { |page| PdfText.text(page) }.join.squish
  end

  def package(check)
    @profile ||= PrinterProfile.create!(organization: company.organization, name: "Example printer",
      check_stock_type: company.check_stock_type, check_offset_x: 0, check_offset_y: 0)
    storage = instance_double(R2StorageService)
    allow(storage).to receive(:upload) { |_key, io, **| @stored = io.read }
    allow(storage).to receive(:download) { @stored }
    allow(storage).to receive(:delete)
    CheckPrintRunGenerationService.new(pay_period: period, actor:, payroll_item_ids: [], non_employee_check_ids: [ check.id ],
      starting_slot: 1, printer_profile_id: @profile.id, printer_profile_lock_version: @profile.lock_version, storage:).call
  end

  it "blocks a current package and prevents a confirmed package being downloaded live after catch-up" do
    fit.update!(check_number: "189")
    run = package(fit)
    expect { save(fit) }.to raise_error(CheckCatchUps::Workflow::Error, /current_package/)
    run.update!(status: "confirmed", confirmed_by: actor, confirmed_at: Time.current)
    fit.reload.mark_printed!
    execute(save(fit))
    expect(fit.reload).to be_printed
    expect(fit).not_to be_issued_outside_app
    expect_any_instance_of(R2StorageService).not_to receive(:download)
    get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["error"]).to include("historical")
    expect { package(fit) }.to raise_error(CheckPrintRunGenerationService::InvalidSelectionError, /printable/)
  end

  it "excludes catch-ups from both batch actions, queue and both transmittals, and watermarks both PDF formats" do
    fit.update!(check_number: "21896")
    transmittal = UnifiedTransmittalBootstrapService.new(pay_period: period, actor:).call
    expect(transmittal.included_items.map(&:check_number)).to include("21896")
    execute(save(fit))
    expect(transmittal.reload.included_items.map(&:check_number)).not_to include("21896")
    expect(pdf_text(TransmittalLogPdfGenerator.new(period).generate)).not_to include("21896")
    expect(CheckPrintQueueService.new(pay_period: period).call[:items].pluck(:key)).not_to include("non_employee_check:#{fit.id}")
    base = "/api/v1/admin/non_employee_checks"
    # A caught-up check is never in a print batch: a batch that names it is
    # refused and nothing is printed or marked.
    post "#{base}/batch_pdf", params: { ids: [ fit.id ], **reviewed_check_entries(fit) }, as: :json
    expect(response).to have_http_status(:conflict)
    post "#{base}/mark_all_printed", params: { ids: [ fit.id ], **reviewed_check_entries(fit) }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(fit.reload.printed_at).to be_nil
    post "#{base}/#{fit.id}/mark_printed", params: reviewed_check_params(fit), as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Historical")
    expect(fit.reload.printed_at).to be_nil
    get "#{base}/#{fit.id}/check_pdf", params: reviewed_check_params(fit)
    expect(response).to have_http_status(:ok)
    four_up = FirstHawaiianFourUpCheckGenerator.new(company:, non_employee_checks: [ fit ], starting_slot: 4).generate
    [ response.body, four_up ].each do |bytes|
      expect(pdf_text(bytes)).to include("HISTORICAL RECORD", "NOT NEGOTIABLE")
    end
  end

  it "previews a caught-up check without a number as a historical record, and refuses an ordinary paid one" do
    caught_up = create(:non_employee_check, company:, check_number: nil)
    execute(save(caught_up))
    expect(caught_up.reload).to be_caught_up
    get "/api/v1/admin/non_employee_checks/#{caught_up.id}"
    expect(response.parsed_body["non_employee_check"]).to include("caught_up" => true, "check_number" => nil)
    get "/api/v1/admin/non_employee_checks/#{caught_up.id}/check_pdf", params: reviewed_check_params(caught_up)
    expect(response).to have_http_status(:ok), response.body
    four_up = FirstHawaiianFourUpCheckGenerator.new(company:, non_employee_checks: [ caught_up ], starting_slot: 1).generate
    [ response.body, four_up ].each do |bytes|
      expect(pdf_text(bytes)).to include("HISTORICAL RECORD", "NOT NEGOTIABLE")
    end

    ordinary = create(:non_employee_check, company:, check_number: nil)
    ordinary.update_columns(printed_at: Time.current, paid_at: Time.current, paid_by_id: actor.id, payment_date: today)
    expect(ordinary.reload).not_to be_caught_up
    get "/api/v1/admin/non_employee_checks/#{ordinary.id}"
    expect(response.parsed_body["non_employee_check"]).to include("caught_up" => false)
    get "/api/v1/admin/non_employee_checks/#{ordinary.id}/check_pdf", params: reviewed_check_params(ordinary)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("no check number, so there is no check to preview")
  end

  it "prevents another admin from reusing an attestation and rejects stale decisions before saving" do
    check.update!(check_number: "123")
    item = collision
    draft = workflow.preview!(cutoff: today)
    other = CheckCatchUps::Workflow.new(company:, actor: create(:user, company:, role: "org_admin"))
    expect { other.save!(preview_id: draft.id, selections: [ { id: check.id, **separate } ]) }.to raise_error(ActiveRecord::RecordNotFound)
    item.update_columns(net_pay: 300)
    expect { workflow.save!(preview_id: draft.id, selections: [ { id: check.id, **separate } ]) }.to raise_error(CheckCatchUps::Workflow::Stale)
    expect(check.reload.paid_at).to be_nil
  end

  it "invalidates the whole saved list when only one check changes or leaves the cutoff" do
    extra = create(:non_employee_check, company:)
    preview = save(check, extra)
    extra.update_columns(created_at: Time.current + 1.day)
    post "#{endpoint}/execute", params: { preview_id: preview.id, confirmed_by: "staff", note: "Reviewed" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(check.reload.paid_at).to be_nil
    expect(preview.reload.executed_at).to be_nil
  end

  it "does not release a live check caught up while rendering a PDF" do
    check.update!(check_number: "247")
    preview = save(check)
    allow_any_instance_of(NonEmployeeCheckGenerator).to receive(:generate).and_wrap_original do |original|
      original.call.tap { execute(preview) }
    end
    get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: reviewed_check_params(check)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("historical")
  end

  it "keeps ordinary paid unnumbered FIT checks out of number assignment" do
    fit.update!(auto_generated_type: "fit_deposit", printed_at: Time.current)
    fit.mark_paid!(actor:, payment_date: today)
    expect { post "/api/v1/admin/pay_periods/#{period.id}/generate_fit_check" }.not_to change { company.reload.next_check_number }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(fit.reload.check_number).to be_nil
  end
end
