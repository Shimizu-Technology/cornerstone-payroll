# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"
require "zip"

RSpec.describe "Released check number history", :check_write_guard, type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company:) }
  let(:period) { create(:pay_period, :voided, company:) }
  let(:employee) { create(:employee, company:) }
  let!(:source) do
    create(:payroll_item, :with_check, company:, pay_period: period, employee:,
      check_number: nil, voided: true, net_pay: 100)
  end
  let!(:void_event) { create(:check_event, payroll_item: source, user: actor, event_type: "voided", check_number: "01001") }

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  def headers(user = actor)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => user.company_id.to_s }
  end

  def release(event = void_event)
    CheckEvent.transaction do
      CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ period.id ])
      source.check_events.create!(user: actor, event_type: "number_released", check_number: "01001",
        details: { void_event_id: event.id, confirmation: CheckNumberReleaseHistory::CONFIRMATION, reviewed: {} })
    end
  end

  it "waives exactly the linked void, preserving padded identity and other voids" do
    expect(company.retired_check_number?("1001")).to be(true)
    expect { release(create(:check_event, payroll_item: source, user: actor, event_type: "assigned", check_number: "01001")) }
      .to raise_error(ActiveRecord::RecordInvalid, /void event/)
    release
    expect(company.retired_check_number?("1001")).to be(false)
    expect { release }.to raise_error(ActiveRecord::RecordInvalid, /already has a number release/)
    newer = create(:check_event, payroll_item: source, user: actor, event_type: "voided", check_number: "1001")
    expect(CheckNumberReleaseHistory.unreleased_voids(company.id).pluck(:id)).to eq([ newer.id ])
    expect(CheckNumberConflict.find(company:, number: "01001").kind).to eq("voided_paycheck")
  end

  it "shows history in the voided run, register search and CSV without changing final figures" do
    read_params = { from: period.start_date.iso8601, to: period.pay_date.iso8601, q: "1001" }
    final = PayrollFinalRecordService.new(pay_period: period).call
    get "/api/v1/admin/check_register", headers: headers, params: read_params
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("check_register", "rows")).to be_empty

    release
    history = { "number" => "01001", "reused_path" => nil }
    get "/api/v1/admin/check_register", headers: headers, params: read_params
    expect(response.parsed_body.dig("check_register", "rows").sole).to include(
      "source_id" => source.id, "status" => "voided", "number_release" => history
    )
    expect(response.parsed_body.dig("check_register", "summary", "active_amount").to_d).to be_zero
    get "/api/v1/admin/check_register/export", headers: headers, params: read_params
    expect(response.body).to include("01001", "number released")
    get "/api/v1/admin/pay_periods/#{period.id}/checks", headers: headers
    expect(response.parsed_body.fetch("checks").sole).to include("number_release" => history)

    with_history = PayrollFinalRecordService.new(pay_period: period).call
    expect(with_history[:released_check_history].sole).to include(number: "01001", payroll_item_id: source.id)
    expect(with_history.slice(:employee_payments, :official_payroll, :completion)).to eq(
      final.slice(:employee_payments, :official_payroll, :completion)
    )

    get "/api/v1/admin/pay_periods/#{period.id}/final_record.xlsx", headers: headers
    expect(response).to have_http_status(:ok)
    Zip::File.open_buffer(response.body) do |xlsx|
      expect(xlsx.read("xl/workbook.xml")).to include("Released Check Numbers")
    end
    get "/api/v1/admin/pay_periods/#{period.id}/final_record.pdf", headers: headers
    expect(response).to have_http_status(:ok)
    expect(PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")).to include("Released Check Numbers")
  end

  it "links the new owner and does not count the source's old package against it" do
    release
    receiving_period = create(:pay_period, :committed, company:, start_date: period.start_date + 14,
      end_date: period.end_date + 14, pay_date: period.pay_date + 14)
    receiving = create(:payroll_item, :with_check, company:, employee:, pay_period: receiving_period, check_number: "01001")
    CheckPrintRun.create!(company:, pay_period: period, created_by: actor, status: "prepared",
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { source_type: "payroll_item", source_id: source.id, check_number: "01001" } ],
      storage_key: "check-print-runs/synthetic.pdf", filename: "synthetic.pdf", sha256: "f" * 64,
      byte_size: 100, generated_at: Time.current)
    expect(CheckNumberReleaseHistory.for_items([ source ], company_id: company.id).dig(source.id, :reused_path))
      .to match(%r{/checks\?check=#{receiving.id}\z})
    expect(CheckExposureHistory.packaged_numbers(company_id: company.id, checks: [ receiving ])).to be_empty

    get "/api/v1/admin/check_register/export", headers: headers,
      params: { from: period.start_date.iso8601, to: receiving_period.pay_date.iso8601, q: "1001" }
    expect(response.body).to include("number reused")
    expect(response.body).not_to include("/companies/")

    receiving.mark_printed!(user: actor)
    receiving.mark_delivered!(user: actor, expected_fingerprint: receiving.issue_fingerprint,
      expected_check_number: receiving.check_number, expected_net_pay: receiving.net_pay,
      delivered_on: receiving_period.pay_date, delivery_method: "hand_delivery", attestation: true)
    expect(CheckReconciliationStatus.for(receiving.reload)).to eq("issued")
  end

  it "keeps historical numbers inside the company and staff authorization boundary" do
    release
    other = create(:user)
    %w[client employee].each do |role|
      attributes = role == "client" ? { client_access_level: "viewer" } : {}
      user = create(:user, company:, role:, **attributes)
      get "/api/v1/admin/check_register", headers: headers(user)
      expect(response).to have_http_status(:forbidden)
    end
    get "/api/v1/admin/pay_periods/#{period.id}/checks", headers: headers(other)
    expect(response).to have_http_status(:not_found)
  end

  it "previews the four-pair repair, applies it atomically, and recognizes an exact retry" do
    correction = create(:pay_period, :correction_run, :committed, company:, source_pay_period: period,
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    pairs = (1..4).map do |n|
      number = "40#{n}0"
      employee = create(:employee, company:)
      old = create(:payroll_item, company:, employee:, pay_period: period, voided: true)
      recipient = create(:payroll_item, :with_check, company:, employee:, pay_period: correction,
        financial_correction_origin_item: old, check_number: number)
      retired = create(:check_event, payroll_item: old, user: actor, event_type: "voided", check_number: number)
      moved = create(:check_event, payroll_item: recipient, user: actor, event_type: "renumbered", check_number: number)
      audit = AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "checks#check_number_updated", record_type: "checks", record_id: recipient.id,
        metadata: { after_values: { check_number: number } }, event_category: "activity")
      { "source_id" => old.id, "recipient_id" => recipient.id, "void_event_id" => retired.id,
        "renumber_event_id" => moved.id, "renumber_audit_id" => audit.id,
        "confirmation" => CheckNumberReleaseHistory::CONFIRMATION, "approval_reference" => "Synthetic prior approval" }
    end
    repair = lambda do |input, apply, by = actor|
      # The guard production runs with: no company scope means no read.
      RlsSpecContext.strict { CheckNumberReleaseRepair.new(company_id: company.id, actor_id: by.id, pairs: input, apply:).call }
    end
    viewer = create(:user, company:, role: "client", client_access_level: "viewer")
    expect { repair.call(pairs, false, viewer) }.to raise_error(CheckNumberReleaseRepair::Error, /payroll staff/)
    expect { expect(repair.call(pairs, false)).to include(status: :dry_run, pairs: a_collection_including(hash_including(number: "4010", package_ids: []))) }
      .not_to change { CheckNumberReleaseHistory.releases.count }
    broken = pairs.first(3) + [ pairs.last.merge("void_event_id" => void_event.id) ]
    expect do
      expect { repair.call(broken, true) }.to raise_error(CheckNumberReleaseRepair::Error)
    end.not_to change { CheckNumberReleaseHistory.releases.count }
    expect { expect(repair.call(pairs, true)[:status]).to eq(:applied) }
      .to change { CheckNumberReleaseHistory.releases.count }.by(4)
    expect { expect(repair.call(pairs, true)[:status]).to eq(:already_applied) }
      .not_to change { CheckNumberReleaseHistory.releases.count }
  end
end
