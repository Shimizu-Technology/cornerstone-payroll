# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Check number release actions", :check_write_guard, type: :request do
  include EmployeeLinkHelpers
  let(:company) { create(:company, next_check_number: 2000, auto_create_fit_check: false) }
  let(:actor) { create(:user, company:, role: "admin", clerk_id: "user_number_release_admin") }
  let(:period) { create(:pay_period, :committed, company:, committed_by_id: actor.id) }
  let(:employee) { create(:employee, company:) }
  let!(:item) do
    create(:payroll_item, :with_check, company:, pay_period: period, employee:, check_number: "01001",
      gross_pay: 100, net_pay: 100, payment_delivery_method: "paper_check")
  end
  let(:headers) { staff_headers(actor) }
  let(:base) { "/api/v1/admin/pay_periods/#{period.id}" }
  let(:release_path) { "/api/v1/admin/payroll_items/#{item.id}/check/release_number" }

  def staff_headers(user, company_id: user.company_id)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def reviewed_release(review)
    { payroll_item_id: item.id, token: review.fetch("token"), confirmation: CheckNumberReleaseHistory::CONFIRMATION }
  end

  def complete_rollback(action, selected = [])
    post "#{base}/#{action}", headers: headers, as: :json, params: {
      confirmation: AdminOverrideService.payroll_confirmation(period), reason: "Synthetic unpaid payroll correction",
      unpaid_acknowledgement: true, check_number_releases: selected
    }
  end

  def review_from(path)
    get path, headers: headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def reopen_for_commit(release: false)
    ensure_verified_test_tax_years(period.pay_date.year)
    item.calculate!
    review = review_from("#{base}/correction_preflight").dig("correction_preflight", "employee_checks", 0, "number_release_review")
    complete_rollback("reopen_unpaid", release ? [ reviewed_release(review) ] : [])
    expect(response).to have_http_status(:created), response.body
    correction = company.pay_periods.find(response.parsed_body.dig("correction_run", "id"))
    recipient = correction.payroll_items.sole
    recipient.calculate!
    correction.update!(status: "approved")
    [ correction, recipient ]
  end

  def commit_correction(correction, **snapshot)
    post "/api/v1/admin/pay_periods/#{correction.id}/commit", headers: headers, as: :json,
      params: { expected_next_check_number: 2000, **snapshot }
  end

  def expect_reuse_conflict(correction, recipient)
    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body).to include("code" => "check_number_changed", "details" => { "reused_check_numbers_changed" => true })
    expect(correction.reload).to be_approved
    expect(recipient.reload.check_number).to be_nil
    expect(company.reload.next_check_number).to eq(2000)
  end

  def read_queries
    queries = []
    listener = ->(*, payload) { queries << payload[:sql] if payload[:sql].start_with?("SELECT") && payload[:name] != "SCHEMA" }
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      ActiveRecord::Base.uncached { yield }
    end
    queries.size
  end

  def check_file_record(purpose, paycheck: item, client: company, number: paycheck.check_number)
    AuditLog.record!(user: actor, company_id: client.id, action: "checks#show", record_type: "checks",
      record_id: paycheck.id, event_category: "document_access",
      metadata: { pay_period_id: paycheck.pay_period_id, payroll_item_id: paycheck.id, check_number: number, purpose: })
  end

  def number_release_review
    review_from("#{base}/checks").fetch("checks").find { |check| check["id"] == item.id }.fetch("number_release_review")
  end

  it "shows a single check's open, print and save in its release review" do
    opened = check_file_record("view", number: "1001")
    %w[print save].each do |purpose|
      post "/api/v1/admin/print_history", headers: headers, as: :json, params: { file_record: opened.id, purpose: }
      expect(response).to have_http_status(:no_content), response.body
    end
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    history = number_release_review.fetch("print_history")
    expect(history.pluck("purpose")).to eq(%w[view print save])
    expect(history).to all(include("who" => actor.name, "id" => /\Aaudit-\d+\z/, "at" => a_kind_of(String)))
  end

  it "refuses a release review when new file activity was recorded" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    review = number_release_review
    check_file_record("view")

    post release_path, headers: headers, as: :json, params: reviewed_release(review)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("file history changed")
    expect(item.reload.check_number).to eq("01001")
    expect(number_release_review.fetch("token")).not_to eq(review.fetch("token"))
  end

  it "reviews all file records even when the run history list shows only its newest 100" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    first = check_file_record("print")
    PrintHistory::LIMIT.times { check_file_record("view") }

    history = number_release_review.fetch("print_history")
    expect(history.size).to eq(PrintHistory::LIMIT + 1)
    expect(history.first).to include("id" => "audit-#{first.id}", "purpose" => "print")
  end

  it "keeps other companies, other checks and former numbers out of the review and its token" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    own = check_file_record("view")
    baseline = number_release_review
    other = create(:payroll_item, company:, pay_period: period.reload, employee: create(:employee, company:))
    check_file_record("save", paycheck: other, number: "01001")
    check_file_record("save", client: create(:company, organization: company.organization))
    check_file_record("print", number: "09999")

    expect(baseline.fetch("print_history").pluck("id")).to eq([ "audit-#{own.id}" ])
    expect(number_release_review).to eq(baseline)
  end

  it "shows package activity only for the current check on its manifest and lists a legacy batch download once" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    package_logs = [ [ item.id, "1001" ], [ item.id + 100, "1001" ], [ item.id, "9999" ] ].map do |source_id, number|
      package = CheckPrintRun.create!(company:, pay_period: period, status: "prepared", starting_slot: 1,
        check_stock_type: company.check_stock_type, selected_count: 1, generated_at: Time.current,
        storage_key: "synthetic/print-#{source_id}-#{number}", filename: "synthetic.pdf", sha256: "a" * 64, byte_size: 100,
        manifest: [ { "source_type" => "payroll_item", "source_id" => source_id, "check_number" => number } ])
      %w[print save].map do |purpose|
        AuditLog.record!(user: actor, company_id: company.id, action: PrintHistory::PACKAGE_ACTION, record_type: "check_print_runs",
          record_id: package.id, event_category: "document_access",
          metadata: { pay_period_id: period.id, payroll_item_ids: [ item.id ], purpose: })
      end
    end
    PayrollItem.record_batch_download!(period, [ item.reload ], user: actor)
    AuditLog.record!(user: actor, company_id: company.id, action: "checks#batch_pdf", record_type: "checks",
      record_id: period.id, event_category: "document_access", metadata: { pay_period_id: period.id, purpose: "save" })

    ids = number_release_review.fetch("print_history").pluck("id")
    expect(ids).to contain_exactly(*package_logs.first.map { |log| "audit-#{log.id}" }, "event-#{item.check_events.find_by!(event_type: "batch_downloaded").id}")
  end

  it "refuses a commit when a number was released after opening the window" do
    correction, recipient = reopen_for_commit
    detail = review_from("/api/v1/admin/pay_periods/#{correction.id}")
    expect(detail.dig("pay_period", "check_number_summary", "reused_check_numbers")).to eq([])
    review = review_from("#{base}/checks").dig("checks", 0, "number_release_review")
    post release_path, headers: headers, as: :json, params: reviewed_release(review)
    expect(response).to have_http_status(:ok), response.body

    commit_correction(correction, expected_reused_check_numbers: [])
    expect_reuse_conflict(correction, recipient)
  end

  it "refuses a commit when another check took a number shown in the window" do
    correction, recipient = reopen_for_commit(release: true)
    shown = { payroll_item_id: recipient.id, check_number: "01001" }
    create(:non_employee_check, :standalone, company:, check_number: "1001")

    commit_correction(correction, expected_reused_check_numbers: [ shown ])
    expect_reuse_conflict(correction, recipient)

    commit_correction(correction, expected_reused_check_numbers: [])
    expect(response).to have_http_status(:ok), response.body
    expect(recipient.reload.check_number).to eq("2000")
  end

  %i[paycheck payment].each do |source|
    it "refuses to reuse a number printed on another #{source} after its release" do
      correction, recipient = reopen_for_commit(release: true)
      detail = review_from("/api/v1/admin/pay_periods/#{correction.id}")
      shown = detail.dig("pay_period", "check_number_summary", "reused_check_numbers")
      expect(shown).to eq([ { "payroll_item_id" => recipient.id, "check_number" => "01001" } ])

      if source == :paycheck
        other_period = create(:pay_period, :committed, company:, start_date: "2023-12-01", end_date: "2023-12-14", pay_date: "2023-12-18")
        other = create(:payroll_item, :with_check, company:, pay_period: other_period,
          employee: create(:employee, company:), check_number: "1801")
        create(:check_event, payroll_item: other, user: actor, event_type: "printed", check_number: "1001")
      else
        payment = create(:non_employee_check, :standalone, company:, check_number: "1801")
        AuditLog.record!(user: actor, company_id: company.id, action: NonEmployeeCheckDetails::PRINTED_ACTION,
          record_type: "non_employee_checks", record_id: payment.id, metadata: { check_number: "001001" })
      end

      commit_correction(correction, expected_reused_check_numbers: shown)
      expect_reuse_conflict(correction, recipient)
      detail = review_from("/api/v1/admin/pay_periods/#{correction.id}")
      expect(detail.dig("pay_period", "check_number_summary", "reused_check_numbers")).to eq([])
      commit_correction(correction, expected_reused_check_numbers: [])
      expect(response).to have_http_status(:ok), response.body
      expect(recipient.reload.check_number).to eq("2000")
    end
  end

  it "reports a changed counter and reuse plan together" do
    correction, recipient = reopen_for_commit(release: true)
    create(:non_employee_check, :standalone, company:, check_number: "1001")
    company.update!(next_check_number: 2100)

    commit_correction(correction, expected_reused_check_numbers: [ { payroll_item_id: recipient.id, check_number: "01001" } ])
    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body).to include("code" => "check_number_changed", "details" => { "reused_check_numbers_changed" => true })
    expect(response.parsed_body.fetch("error")).to include("next check number and the numbers this payroll can reuse changed")
    expect(correction.reload).to be_approved
    expect(recipient.reload.check_number).to be_nil
  end

  it "checks all reusable numbers in the same number of queries as one" do
    correction, = reopen_for_commit(release: true)
    period.reload
    ApplicationRecord.transaction do
      CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ period.id, correction.id ])
      %w[01002 01003 01004].each do |number|
        person = create(:employee, company:)
        origin = create(:payroll_item, company:, employee: person, pay_period: period, voided: true)
        void = origin.check_events.create!(user: actor, event_type: "voided", check_number: number)
        origin.check_events.create!(user: actor, event_type: "number_released", check_number: number,
          details: { void_event_id: void.id, confirmation: CheckNumberReleaseHistory::CONFIRMATION, reviewed: {} })
        create(:payroll_item, company:, employee: person, pay_period: correction, financial_correction_origin_item: origin,
          net_pay: 100, payment_delivery_method: "paper_check")
      end
    end
    candidates = correction.payroll_items.includes(:employee).order(:id).to_a
    correction.company
    single = read_queries { expect(CheckNumberReleaseReuse.plan(correction, candidates.first(1)).values).to eq([ "01001" ]) }
    expect(single).to be_positive
    all = read_queries do
      expect(CheckNumberReleaseReuse.plan(correction, candidates).values).to eq(%w[01001 01002 01003 01004])
    end
    expect(all).to eq(single)
  end

  it "requires an older tab to review a reusable number before committing" do
    correction, recipient = reopen_for_commit(release: true)

    commit_correction(correction)
    expect_reuse_conflict(correction, recipient)
  end

  it "releases the exact void from Reopen unpaid and uses it for the copied paycheck" do
    expect(CheckNumberReleaseReuse.plan(period, [ item ])).to be_empty
    correction, recipient = reopen_for_commit(release: true)
    expect(item.reload.check_number).to be_nil
    release = item.check_events.find_by!(event_type: "number_released")
    expect(release.details.fetch("void_event_id")).to eq(item.check_events.voids.sole.id)
    expect(release.details.fetch("confirmation")).to eq(CheckNumberReleaseHistory::CONFIRMATION)

    expect(recipient.financial_correction_origin_item_id).to eq(item.id)
    detail = review_from("/api/v1/admin/pay_periods/#{correction.id}")
    shown = detail.dig("pay_period", "check_number_summary", "reused_check_numbers")
    expect(shown).to eq([ { "payroll_item_id" => recipient.id, "check_number" => "01001" } ])
    commit_correction(correction, expected_reused_check_numbers: shown)
    expect(response).to have_http_status(:ok), response.body
    expect(recipient.reload.check_number).to eq("01001")
    expect(company.reload.next_check_number).to eq(2000)
    expect(recipient.check_events.find_by!(event_type: "assigned").check_number).to eq("01001")
  end

  it "refuses the reviewed release if the check was marked printed before the void" do
    review = review_from("#{base}/correction_preflight").dig("void_preflight", "employee_checks", 0, "number_release_review")
    item.mark_printed!(user: actor)
    complete_rollback("void", [ reviewed_release(review) ])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("marked printed")
    expect(response.parsed_body.fetch("error")).to include(employee.full_name, "#01001")
    expect(period.reload).not_to be_voided
    expect(item.reload.check_number).to eq("01001")
    expect(CheckNumberReleaseHistory.releases).to be_empty
  end

  it "changes the review token when the paycheck changes twice within a second" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    time = Time.current.change(usec: 0)
    tokens = [ 123_456, 123_457 ].map do |microsecond|
      item.touch(time: time.change(usec: microsecond))
      review_from("#{base}/checks").dig("checks", 0, "number_release_review", "token")
    end
    expect(tokens).to all(be_present)
    expect(tokens.uniq.size).to eq(2)
  end

  it "keeps a number by default, then accepts a freshly reviewed release on the voided run" do
    complete_rollback("void")
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload.check_number).to eq("01001")
    review = review_from("#{base}/checks").dig("checks", 0, "number_release_review")
    post release_path, headers: headers, params: reviewed_release(review).merge(token: "stale"), as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Close this window and open it again.")
    expect(item.reload.check_number).to eq("01001")
    post release_path, headers: headers, params: reviewed_release(review), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload.check_number).to be_nil
    expect(response.parsed_body.dig("release", "event_type")).to eq("number_released")
  end

  it "blocks a release if another paycheck printed the same number before being renumbered" do
    other = create(:payroll_item, :with_check, company:, pay_period: period,
      employee: create(:employee, company:), check_number: "1800")
    create(:check_event, payroll_item: other, user: actor, event_type: "printed", check_number: "1001")

    review = review_from("#{base}/correction_preflight").dig("void_preflight", "employee_checks").find { |row| row["id"] == item.id }
    expect(review.dig("number_release_review", "unavailable_reason")).to eq("Another check with this number was printed or issued")
  end

  it "blocks a release when a payment's print audit names the same number" do
    payment = create(:non_employee_check, :standalone, company:, check_number: "1800")
    AuditLog.record!(user: actor, company_id: company.id, action: NonEmployeeCheckDetails::PRINTED_ACTION,
      record_type: "non_employee_checks", record_id: payment.id, metadata: { check_number: "1001" })
    period.update!(correction_status: "voided", voided_at: Time.current)
    review = review_from("#{base}/checks").dig("checks", 0, "number_release_review")
    expect(review.fetch("unavailable_reason")).to eq("Another check with this number was printed or issued")
  end

  it "offers no later release without a void event for the current number" do
    period.update!(correction_status: "voided", voided_at: Time.current)
    review = review_from("#{base}/checks").dig("checks", 0, "number_release_review")
    expect(review).to eq("unavailable_reason" => "There’s no record that this check number was voided")
  end

  it "loads release evidence with the same number of queries for one or several checks" do
    items = [ item ] + Array.new(4) do |index|
      create(:payroll_item, :with_check, company:, pay_period: period,
        employee: create(:employee, company:), check_number: (1800 + index).to_s)
    end
    items.each { |paycheck| check_file_record("view", paycheck:) }
    count = lambda do |rows|
      read_queries do
        reviews = CheckNumberRelease.previews(rows, pay_period: period, run_void: true)
        expect(reviews.values).to all(include(:token, print_history: [ include(purpose: "view") ]))
      end
    end
    single = count.call(items.first(1))
    expect(single).to be_positive
    expect(count.call(items)).to eq(single)
  end

  %w[printed delivered reprinted replaced].each do |event_type|
    it "rejects a direct release event after a #{event_type} event" do
      complete_rollback("void")
      expect(response).to have_http_status(:ok), response.body
      void_event = item.check_events.voids.sole
      create(:check_event, payroll_item: item, user: actor, event_type:, check_number: item.reload.check_number)
      ApplicationRecord.transaction do
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ period.id ])
        item.update!(check_number: nil)
        release = item.check_events.build(user: actor, event_type: "number_released", check_number: void_event.check_number,
          details: { void_event_id: void_event.id, confirmation: CheckNumberReleaseHistory::CONFIRMATION, reviewed: {} })
        expect(release).not_to be_valid
        expect(release.errors[:base]).to include("A paycheck that was printed, issued, reprinted, or replaced keeps its number")
      end
    end
  end

  %i[number void_status].each do |field|
    it "discards a drawn batch if a paycheck's #{field} changed before recording the download" do
      stale = PayrollItem.find(item.id)
      ApplicationRecord.transaction do
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ period.id ])
        item.update!(field == :number ? { check_number: "01002" } : { voided: true })
      end
      expect do
        PayrollItem.record_batch_download!(period, [ stale ], user: actor)
      end.to raise_error(PayrollItem::ReviewedCheckChanged, /number or void status changed/)
      expect(item.check_events.where(event_type: "batch_downloaded")).to be_empty
    end
  end

  it "blocks release of a standalone void while the payroll still owes the wages" do
    item.void!(user: actor, reason: "Synthetic paper check was damaged")
    expect(CheckNumberRelease.new(item).preview.fetch(:unavailable_reason)).to include("Void the payroll or reverse")
    post release_path, headers: headers, params: { token: "unused", confirmation: CheckNumberReleaseHistory::CONFIRMATION }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(item.reload.check_number).to eq("01001")
  end

  it "does not allow another company, a viewer, or an employee to release a number" do
    other = create(:user, clerk_id: "user_number_release_other")
    users = [ create(:user, company:, role: "client", client_access_level: "viewer",
      clerk_id: "user_number_release_client"), create(:user, company:, role: "employee", clerk_id: "user_number_release_employee") ]
    users.each do |user|
      post release_path, headers: staff_headers(user), params: {}, as: :json
      expect(response).to have_http_status(:forbidden)
    end
    post release_path, headers: staff_headers(other), params: {}, as: :json
    expect(response).to have_http_status(:not_found)
    expect(CheckNumberReleaseHistory.releases).to be_empty
  end

  it "lets a later void of the receiving check have its own release" do
    first_review = review_from("#{base}/correction_preflight").dig("void_preflight", "employee_checks", 0, "number_release_review")
    complete_rollback("void", [ reviewed_release(first_review) ])
    expect(response).to have_http_status(:ok), response.body

    correction = create(:pay_period, :voided, company:, source_pay_period: period,
      start_date: period.start_date + 14, end_date: period.end_date + 14, pay_date: period.pay_date + 14)
    recipient = create(:payroll_item, :with_check, company:, employee:, pay_period: correction,
      financial_correction_origin_item: item, voided: true, check_number: "01001")
    new_void = create(:check_event, payroll_item: recipient, user: actor, event_type: "voided", check_number: "01001")
    expect(company.retired_check_number?("1001")).to be(true)
    review = review_from("/api/v1/admin/pay_periods/#{correction.id}/checks").dig("checks", 0, "number_release_review")
    post "/api/v1/admin/payroll_items/#{recipient.id}/check/release_number", headers: headers,
      params: reviewed_release(review).except(:payroll_item_id), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(recipient.reload.check_number).to be_nil
    expect(recipient.check_events.find_by!(event_type: "number_released").details.fetch("void_event_id")).to eq(new_void.id)
    expect(company.retired_check_number?("1001")).to be(false)
  end

  it "records issue and clearing against the new owner of a released number" do
    review = review_from("#{base}/correction_preflight").dig("void_preflight", "employee_checks", 0, "number_release_review")
    complete_rollback("void", [ reviewed_release(review) ])
    expect(response).to have_http_status(:ok), response.body
    later = create(:pay_period, :committed, company:, start_date: period.start_date + 14,
      end_date: period.end_date + 14, pay_date: period.pay_date + 14)
    receiving = create(:payroll_item, :with_check, company:, employee:, pay_period: later,
      check_number: "01001", net_pay: 100, payment_delivery_method: "paper_check")
    receiving.mark_printed!(user: actor)
    receiving.mark_delivered!(user: actor, expected_fingerprint: receiving.issue_fingerprint,
      expected_check_number: receiving.check_number, expected_net_pay: receiving.net_pay,
      delivered_on: later.pay_date, delivery_method: "hand_delivery", attestation: true)
    event = CheckReconciliationEventService.new(company:, actor:, attributes: {
      source_type: "payroll_item", source_id: receiving.id, event_type: "cleared", effective_on: later.pay_date,
      evidence_type: "bank_statement", evidence_reference: "Synthetic statement", idempotency_key: SecureRandom.uuid
    }).call
    expect(event.payroll_item_id).to eq(receiving.id)
    expect(event.check_number).to eq("01001")
    expect(CheckReconciliationStatus.for(receiving.reload)).to eq("cleared")
  end

  it "commits from an older tab when there are no numbers to reuse" do
    correction, candidate = reopen_for_commit
    commit_correction(correction)
    expect(response).to have_http_status(:ok), response.body
    expect(candidate.reload.check_number).to eq("2000")
  end
end
