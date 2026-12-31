# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261203220200_validate_check_reconciliation_event_inserts")

RSpec.describe "Check-number worksheet", :check_write_guard, type: :request do
  let(:company) { create(:company, next_check_number: 3002) }
  let(:admin_user) { create(:user, company: company, organization: company.organization) }
  let(:pay_period) { create(:pay_period, :committed, company: company) }
  let(:employee_a) { create(:employee, company: company, first_name: "Alice", last_name: "Reyes") }
  let(:employee_b) { create(:employee, company: company, first_name: "Ben", last_name: "Cruz") }
  let!(:item_a) { create(:payroll_item, :with_check, company: company, pay_period: pay_period, employee: employee_a, check_number: "3000") }
  let!(:item_b) { create(:payroll_item, :with_check, company: company, pay_period: pay_period, employee: employee_b, check_number: "3001") }
  let!(:non_employee_check) do
    create(:non_employee_check, company: company, pay_period: pay_period, payment_period_type: "pay_period", check_number: "3500")
  end

  before do
    allow_any_instance_of(Api::V1::Admin::CheckNumbersController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::CheckNumbersController)
      .to receive(:current_user).and_return(admin_user)
  end

  # Confirms moving the next check number from what it is now to to.
  def confirm_advance(to:, from: company.reload.next_check_number)
    { confirm_next_check_number_advance: true, expected_next_check_number: from, confirmed_next_check_number: to }
  end

  def worksheet_path
    "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers"
  end

  it "does not return check numbers for another company's pay run" do
    other_period = create(:pay_period, :committed, company: create(:company, organization: company.organization))

    patch "/api/v1/admin/pay_periods/#{other_period.id}/check_numbers",
      params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3001" } ] }

    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).not_to have_key("suggested_check_numbers")
  end

  [ [ "client", { client_access_level: "viewer" } ], [ "employee", {} ] ].each do |role, attributes|
    it "does not return check numbers to a #{role} user" do
      actor = create(:user, company: company, role: role, **attributes)
      allow_any_instance_of(Api::V1::Admin::CheckNumbersController).to receive(:current_user).and_return(actor)

      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3001" } ] }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("suggested_check_numbers")
    end
  end

  def reconcile_item!(item, status)
    item.mark_printed!(user: admin_user)
    item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
      user: admin_user,
      delivered_on: item.pay_period.pay_date,
      delivery_method: "hand_delivery",
      attestation: true
    )
    attributes = {
      source_type: "payroll_item",
      source_id: item.id,
      event_type: status,
      effective_on: database_guam_today,
      idempotency_key: SecureRandom.uuid
    }
    if status == "cleared"
      attributes.merge!(evidence_type: "bank_statement", evidence_reference: "Test statement line 12")
    else
      attributes[:reason] = "Employee reported the issued check lost"
    end
    CheckReconciliationEventService.new(company: company, actor: admin_user, attributes: attributes).call
  end

  it "saves a mixed worksheet atomically and supports swapping payroll numbers" do
    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        reason: "Reviewed physical check stock",
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "3001" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "3000" },
          { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "3600" }
        ],
        **confirm_advance(to: 3601)
      }
    }.to change { CheckEvent.where(event_type: "renumbered").count }.by(2)
      .and change { NonEmployeeCheckEdit.count }.by(1)
      .and change { AuditLog.where(action: [ "checks#check_number_updated", "non_employee_checks#updated" ]).count }.by(3)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["updated_count"]).to eq(3)
    expect(item_a.reload.check_number).to eq("3001")
    expect(item_b.reload.check_number).to eq("3000")
    expect(non_employee_check.reload.check_number).to eq("3600")
    expect(company.reload.next_check_number).to eq(3601)
    expect(response.parsed_body.dig("check_print_queue", "items").map { |row| row["check_number"] })
      .to include("3000", "3001", "3600")
  end

  describe "moving the next check number forward" do
    let(:changes_to_5000s) do
      [
        { source_type: "payroll_item", source_id: item_a.id, check_number: "5003" },
        { source_type: "payroll_item", source_id: item_b.id, check_number: "5004" }
      ]
    end

    def unchanged_checks
      [ item_a.reload.check_number, item_b.reload.check_number, company.reload.next_check_number ]
    end

    it "asks to confirm and writes nothing when a save would move it unconfirmed" do
      expect {
        patch worksheet_path, params: { changes: changes_to_5000s }
      }.not_to change { [ AuditLog.count, CheckEvent.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "code" => "next_check_number_advance_confirmation_required",
        "error" => "Next check number will change from 3002 to 5005. Confirm to save these check numbers.",
        "current_next_check_number" => 3002,
        "proposed_next_check_number" => 5005
      )
      expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
    end

    it "asks when only the confirmation flag is sent, without the number it was confirmed from" do
      patch worksheet_path, params: { changes: changes_to_5000s, confirm_next_check_number_advance: true }

      expect(response).to have_http_status(:conflict)
      expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
    end

    it "saves the numbers, moves it and audits the move once confirmed from the current number" do
      expect {
        patch worksheet_path, params: { reason: "Loaded the new check box", changes: changes_to_5000s, **confirm_advance(to: 5005) }
      }.to change { AuditLog.where(action: "checks#next_check_number_advanced").count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["updated_count"]).to eq(2)
      expect(response.parsed_body.dig("check_print_queue", "meta", "next_check_number")).to eq(5005)
      expect(unchanged_checks).to eq([ "5003", "5004", 5005 ])
      log = AuditLog.find_by!(action: "checks#next_check_number_advanced")
      expect(log).to have_attributes(record_type: "Company", record_id: company.id, user_id: admin_user.id)
      expect(log.metadata).to include(
        "pay_period_id" => pay_period.id,
        "before_values" => { "next_check_number" => 3002 },
        "after_values" => { "next_check_number" => 5005 },
        "next_check_number_before" => 3002,
        "next_check_number_after" => 5005,
        "direction" => "raised",
        "confirmed" => true,
        "reason" => "Loaded the new check box"
      )
    end

    it "asks again with the fresh numbers when the next check number moved after the queue loaded" do
      company.update_columns(next_check_number: 3050)

      expect {
        patch worksheet_path, params: { changes: changes_to_5000s, **confirm_advance(from: 3002, to: 5005) }
      }.not_to change { [ AuditLog.count, CheckEvent.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 3050, "proposed_next_check_number" => 5005)
      expect(unchanged_checks).to eq([ "3000", "3001", 3050 ])
    end

    it "asks again when the confirmed new number is not the one this save would set" do
      patch worksheet_path, params: { changes: changes_to_5000s, **confirm_advance(to: 5004) }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 3002, "proposed_next_check_number" => 5005)
      expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
    end

    it "compares a leading-zero number by its value" do
      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "05001" } ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 3002, "proposed_next_check_number" => 5002)

      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "05001" } ],
                                      **confirm_advance(to: 5002) }

      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("05001")
      expect(company.reload.next_check_number).to eq(5002)
    end

    {
      "a \"no\" answer" => { confirm_next_check_number_advance: "no", expected_next_check_number: 3002, confirmed_next_check_number: 5005 },
      "a \"false\" answer" => { confirm_next_check_number_advance: "false", expected_next_check_number: 3002, confirmed_next_check_number: 5005 },
      "an empty object for the answer" => { confirm_next_check_number_advance: {}, expected_next_check_number: 3002, confirmed_next_check_number: 5005 },
      "a new number with letters in it" => { confirm_next_check_number_advance: true, expected_next_check_number: 3002, confirmed_next_check_number: "5005abc" },
      "a decimal new number" => { confirm_next_check_number_advance: true, expected_next_check_number: 3002, confirmed_next_check_number: 5005.0 },
      "no new number" => { confirm_next_check_number_advance: true, expected_next_check_number: 3002 },
      "a starting number with letters in it" => { confirm_next_check_number_advance: true, expected_next_check_number: "3002abc", confirmed_next_check_number: 5005 }
    }.each do |label, confirmation|
      it "does not take #{label} as a confirmation" do
        expect {
          patch worksheet_path, params: { changes: changes_to_5000s, **confirmation }, as: :json
        }.not_to change { [ AuditLog.count, CheckEvent.count ] }

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "next_check_number_advance_confirmation_required",
          "current_next_check_number" => 3002, "proposed_next_check_number" => 5005)
        expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
      end
    end

    it "refuses a confirmation made before someone else moved the number past what this save needs" do
      company.update_columns(next_check_number: 6000)

      expect {
        patch worksheet_path, params: { changes: changes_to_5000s, **confirm_advance(from: 3002, to: 5005) }
      }.not_to change { [ AuditLog.count, CheckEvent.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "code" => "next_check_number_changed",
        "error" => "This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again.",
        "current_next_check_number" => 6000,
        "proposed_next_check_number" => nil
      )
      expect(unchanged_checks).to eq([ "3000", "3001", 6000 ])
    end

    it "refuses a stale confirmation even when the check already has the number and nothing would be written" do
      item_a.update_columns(check_number: "5004")
      company.update_columns(next_check_number: 6000)

      expect {
        patch worksheet_path, params: {
          changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "5004" } ], **confirm_advance(from: 1041, to: 5005)
        }
      }.not_to change { [ AuditLog.count, CheckEvent.count, item_a.reload.updated_at ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_changed", "current_next_check_number" => 6000,
        "proposed_next_check_number" => nil)
      expect(company.reload.next_check_number).to eq(6000)

      patch worksheet_path, params: { changes: [], **confirm_advance(from: 1041, to: 5005) }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_changed", "current_next_check_number" => 6000)
    end

    it "accepts an unchanged save whose confirmation matches the counter as it is now" do
      item_a.update_columns(check_number: "5004")
      company.update_columns(next_check_number: 6000)

      patch worksheet_path, params: {
        changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "5004" } ], **confirm_advance(from: 6000, to: 6000)
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["updated_count"]).to eq(0)
      expect(company.reload.next_check_number).to eq(6000)
    end

    it "stops the next check number at 9,999,999, the highest check number" do
      company.update_columns(next_check_number: 9_000_000)
      change = [ { source_type: "payroll_item", source_id: item_a.id, check_number: "9999999" } ]

      patch worksheet_path, params: { changes: change }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 9_000_000, "proposed_next_check_number" => 9_999_999)

      patch worksheet_path, params: { changes: change, **confirm_advance(to: 9_999_999) }
      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("9999999")
      expect(company.reload.next_check_number).to eq(9_999_999)

      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_b.id, check_number: "9999998" } ] }
      expect(response).to have_http_status(:ok)
      expect(company.reload.next_check_number).to eq(9_999_999)
    end

    it "saves numbers within the used range without asking" do
      expect {
        patch worksheet_path, params: {
          changes: [
            { source_type: "payroll_item", source_id: item_a.id, check_number: "3001" },
            { source_type: "payroll_item", source_id: item_b.id, check_number: "2990" }
          ]
        }
      }.not_to change { AuditLog.where(action: "checks#next_check_number_advanced").count }

      expect(response).to have_http_status(:ok)
      expect(unchanged_checks).to eq([ "3001", "2990", 3002 ])
    end

    it "reports a duplicate or retired number before asking about the next check number" do
      patch worksheet_path, params: {
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "5003" },
          { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "05003" }
        ]
      }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Check number 5003 is entered more than once")

      create(:check_event, payroll_item: item_b, user: admin_user, event_type: "voided", check_number: "5004")
      patch worksheet_path, params: { changes: changes_to_5000s }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to start_with("Check number 5004 belongs to voided check #5004")
      expect(response.parsed_body.dig("conflict", "kind")).to eq("voided_paycheck")
      expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
    end

    it "names and links the record that uses a number, leaving out the checks this save renumbers" do
      other = create(:non_employee_check, :standalone, company: company, check_number: "03600", check_type: "grt",
        payment_period_type: "month", tax_year: 2026, tax_month: 11)

      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3600" } ] }

      expect(response).to have_http_status(:unprocessable_entity)
      body = response.parsed_body
      expect(body.fetch("code")).to eq("check_number_conflict")
      expect(body.fetch("suggested_check_numbers")).to eq([ "3002" ])
      expect(body.fetch("error")).to eq("Check number 3600 is already used by the GRT check for November 2026 (#03600). Use a different number.")
      expect(body.fetch("conflict")).to include("source_id" => other.id,
        "link" => { "path" => "/checks-payments?tab=payments&payment=#{other.id}", "label" => "Open that check" })

      # Swapping two numbers within one save is not a conflict.
      patch worksheet_path, params: { changes: [
        { source_type: "payroll_item", source_id: item_a.id, check_number: "3001" },
        { source_type: "payroll_item", source_id: item_b.id, check_number: "3000" }
      ] }
      expect(response).to have_http_status(:ok)

      patch worksheet_path, params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3500" } ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("conflict", "source_id")).to eq(non_employee_check.id)
    end

    it "offers only free numbers without reserving them or changing the counter" do
      create(:non_employee_check, :standalone, company: company, check_number: "03002")
      create(:check_event, payroll_item: item_b, user: admin_user, event_type: "voided", check_number: "3004")

      expect {
        patch worksheet_path, params: { changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "03004" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "2999" }
        ] }
      }.not_to change { [ CheckEvent.count, AuditLog.count ] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("suggested_check_numbers")).to eq(%w[3003 3005])
      expect(unchanged_checks).to eq([ "3000", "3001", 3002 ])
    end
  end

  it "returns the same list the worksheet loads, keeping the saver's chosen printer" do
    profile = PrinterProfile.create!(organization: company.organization, name: "Front Desk Printer",
      check_stock_type: company.check_stock_type, check_offset_x: 0, check_offset_y: 0)
    UserPrinterProfileSelection.create!(user: admin_user, organization: company.organization,
      check_stock_type: company.check_stock_type, printer_profile: profile)

    patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
      reason: "Match the paper stock", changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" } ],
      **confirm_advance(to: 3101)
    }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("check_print_queue", "meta", "printer_profile", "id")).to eq(profile.id)
  end

  it "rolls back every requested change when one number is already used outside the worksheet" do
    other_period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2024, 2, 1),
      end_date: Date.new(2024, 2, 14),
      pay_date: Date.new(2024, 2, 16)
    )
    other_employee = create(:employee, company: company)
    create(:payroll_item, :with_check, company: company, pay_period: other_period, employee: other_employee, check_number: "3999")

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" },
          { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "3999" }
        ]
      }
    }.not_to change { AuditLog.count }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("3999")
    expect(item_a.reload.check_number).to eq("3000")
    expect(non_employee_check.reload.check_number).to eq("3500")
  end

  it "rejects duplicate numbers inside the submitted worksheet" do
    item_a.mark_package_prepared!(user: admin_user)
    non_employee_check.mark_package_prepared!
    patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
      changes: [
        { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" },
        { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "3100" }
      ]
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Check number 3100 is entered more than once")
    expect(item_a.reload.check_number).to eq("3000")
    expect(non_employee_check.reload.check_number).to eq("3500")
  end

  it "refuses to clear a prepared other-payment check's number but renumbers it to match the stock" do
    non_employee_check.mark_package_prepared!

    patch worksheet_path, params: { changes: [ { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "" } ] }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("number can't be cleared")
    expect(non_employee_check.reload.check_number).to eq("3500")

    patch worksheet_path, params: { changes: [ { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "2900" } ] }

    expect(response).to have_http_status(:ok)
    expect(non_employee_check.reload.check_number).to eq("2900")
  end

  it "lets an unprepared other-payment check be cleared to a draft from the worksheet" do
    patch worksheet_path, params: { changes: [ { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "" } ] }

    expect(response).to have_http_status(:ok)
    expect(non_employee_check.reload.check_number).to be_nil
  end

  it "does not allow a blank payroll check number" do
    patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
      changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "" } ]
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Check number is required")
    expect(item_a.reload.check_number).to eq("3000")
  end

  it "does not write history when the submitted worksheet has no effective changes" do
    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "3000" },
          { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "3500" }
        ]
      }
    }.not_to change { AuditLog.count }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["updated_count"]).to eq(0)
    expect(CheckEvent.where(event_type: "renumbered")).to be_empty
    expect(NonEmployeeCheckEdit.all).to be_empty
  end

  it "renumbers prepared checks before they are issued" do
    item_a.mark_printed!(user: admin_user)

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        reason: "Actual physical check stock used",
        changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" } ],
        **confirm_advance(to: 3101)
      }
    }.to change { CheckEvent.where(event_type: "renumbered").count }.by(1)

    expect(response).to have_http_status(:ok)
    expect(item_a.reload.check_number).to eq("3100")
    expect(item_a.check_printed_at).to be_present
  end

  it "corrects saved-package check numbers without changing payroll and makes the old package stale" do
    transmittal = Transmittal.create!(pay_period: pay_period, company: company,
      payroll_check_numbers: %w[3000 3001], non_employee_check_numbers: { non_employee_check.id.to_s => "3500" })
    signoff = CheckSignoffSheet.create!(pay_period: pay_period, company: company,
      entries: [ { name: "Reyes, Alice", check_number: "3000" }, { name: "Cruz, Ben", check_number: "3001" } ])
    item_a.mark_package_prepared!(user: admin_user)
    item_b.mark_package_prepared!(user: admin_user)
    originals = [ item_a, item_b ].map { |item| item.reload.attributes.except("check_number", "updated_at") }
    manifest = [ item_a, item_b ].map do |item|
      {
        "key" => "payroll_item:#{item.id}", "source_type" => "payroll_item", "source_id" => item.id,
        "check_number" => item.check_number, "amount" => item.net_pay.to_s,
        "source_updated_at" => item.updated_at.iso8601(6), "print_count" => 0, "printed_at" => nil
      }
    end
    package = CheckPrintRun.create!(
      company: company, pay_period: pay_period, created_by: admin_user, status: "prepared",
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 2,
      manifest: manifest, storage_key: "check-print-runs/renumber-spec.pdf", filename: "renumber-spec.pdf",
      sha256: "a" * 64, byte_size: 100, generated_at: Time.current
    )
    expect(CheckReconciliationStatus.for(item_a)).to eq("prepared")
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }.not_to raise_error

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        reason: "Correct starting number to match physical stock",
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "4101" }
        ],
        **confirm_advance(to: 4102)
      }
    }.to change { CheckEvent.where(event_type: "renumbered").count }.by(2)
      .and change { AuditLog.where(action: "checks#check_number_updated").count }.by(2)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["updated_count"]).to eq(2)
    expect([ item_a.reload.check_number, item_b.reload.check_number ]).to eq(%w[4100 4101])
    expect([ item_a, item_b ].map { |item| item.attributes.except("check_number", "updated_at") }).to eq(originals)
    expect(company.reload.next_check_number).to eq(4102)
    expect(transmittal.reload.payroll_check_numbers).to eq(%w[4100 4101])
    expect(transmittal.check_number_first).to eq("3500")
    expect(transmittal.check_number_last).to eq("4101")
    expect(transmittal.non_employee_check_numbers).to eq(non_employee_check.id.to_s => "3500")
    expect(signoff.reload.entries.pluck("check_number")).to eq(%w[4100 4101])
    expect(CheckEvent.where(event_type: "voided")).to be_empty
    expect(item_a.check_prepared?).to be(false)
    corrected_queue = response.parsed_body.dig("check_print_queue", "items").select { |row| row["source_type"] == "payroll_item" }
    expect(corrected_queue.pluck("status")).to eq(%w[unprinted unprinted])
    expect {
      item_a.mark_delivered!(expected_fingerprint: item_a.issue_fingerprint, expected_check_number: item_a.check_number, expected_net_pay: item_a.net_pay, user: admin_user, delivered_on: item_a.pay_period.pay_date, delivery_method: "hand_delivery", attestation: true)
    }.to raise_error(ArgumentError, /Generate a current check package/)
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }
      .to raise_error(CheckPrintRunSelectionVerifier::StaleSelectionError, /different check number/)
    expect(package.reload.manifest).to eq(manifest)
  end

  it "keeps a prepared check unchanged when another worksheet check has already been issued" do
    item_a.mark_package_prepared!(user: admin_user)
    item_b.mark_printed!(user: admin_user)
    item_b.mark_delivered!(expected_fingerprint: item_b.issue_fingerprint, expected_check_number: item_b.check_number, expected_net_pay: item_b.net_pay, user: admin_user, delivered_on: item_b.pay_period.pay_date, delivery_method: "hand_delivery", attestation: true)
    originals = [ item_a, item_b ].map { |item| item.reload.attributes }

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "4101" }
        ]
      }
    }.not_to change { AuditLog.count }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("cannot be changed after")
    expect([ item_a, item_b ].map { |item| item.reload.attributes }).to eq(originals)
    expect(company.reload.next_check_number).to eq(3002)
    expect(CheckEvent.where(event_type: "renumbered")).to be_empty
  end

  it "does not renumber checks after they are issued" do
    item_a.mark_printed!(user: admin_user)
    item_a.mark_delivered!(expected_fingerprint: item_a.issue_fingerprint, expected_check_number: item_a.check_number, expected_net_pay: item_a.net_pay,
      user: admin_user,
      delivered_on: item_a.pay_period.pay_date,
      delivery_method: "hand_delivery",
      attestation: true
    )

    patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
      changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" } ]
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("cannot be changed after")
    expect(item_a.reload.check_number).to eq("3000")
  end

  it "preserves a prepared check when another worksheet check has genuine duplicate-link evidence" do
    item_a.mark_package_prepared!(user: admin_user)
    item_b.mark_printed!(user: admin_user)
    item_b.mark_delivered!(expected_fingerprint: item_b.issue_fingerprint, expected_check_number: item_b.check_number, expected_net_pay: item_b.net_pay, user: admin_user, delivered_on: item_b.pay_period.pay_date,
                           delivery_method: "hand_delivery", attestation: true)
    approver = create(:user, company: company, role: "org_admin")
    CheckSupersessionRolloutApproval.create!(company: company, approved_by: approver,
      reason: "Approved for isolated duplicate-link worksheet regression", approved_at: Time.current)
    duplicate_check = create(:non_employee_check, :standalone, company: company, check_type: "other",
      payment_period_type: "none", tax_year: nil, tax_month: nil, payable_to: employee_b.full_name,
      amount: item_b.net_pay, check_number: item_b.check_number, printed_at: Time.current, payment_method: "check")
    supersession = NonEmployeeCheckSupersessionService.new(check: duplicate_check, actor: admin_user).supersede!(
      payroll_item_id: item_b.id, reason: "Verified both records represent the same physical employee check",
      recipient_verified: true)
    expect(item_b.reload.duplicate_check_linked?).to be(true)
    expect(CheckReconciliationStatus.for(item_b)).to eq("issued")

    transmittal = Transmittal.create!(pay_period: pay_period, company: company,
      payroll_check_numbers: %w[3000 3001], non_employee_check_numbers: { non_employee_check.id.to_s => "3500" })
    signoff = CheckSignoffSheet.create!(pay_period: pay_period, company: company,
      entries: [ { name: "Reyes, Alice", check_number: "3000" }, { name: "Cruz, Ben", check_number: "3001" } ])
    package = CheckPrintRun.create!(company: company, pay_period: pay_period, created_by: admin_user, status: "prepared",
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { "key" => "payroll_item:#{item_a.id}", "source_type" => "payroll_item", "source_id" => item_a.id,
                    "check_number" => item_a.check_number, "amount" => item_a.net_pay.to_s,
                    "source_updated_at" => item_a.updated_at.iso8601(6), "print_count" => 0, "printed_at" => nil } ],
      storage_key: "check-print-runs/duplicate-link-guard-spec.pdf", filename: "duplicate-link-guard-spec.pdf",
      sha256: "a" * 64, byte_size: 100, generated_at: Time.current)
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }.not_to raise_error

    retained_records = lambda do
      [ item_a, item_b, company, non_employee_check, duplicate_check, supersession, transmittal, signoff, package ]
        .map { |record| record.reload.attributes }
    end
    originals = retained_records.call
    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        reason: "Attempt to renumber a mixed prepared and duplicate-linked worksheet",
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "4101" }
        ]
      }
    }.not_to change { [ AuditLog.count, CheckEvent.count, NonEmployeeCheckEdit.count, CheckPrintRun.count, NonEmployeeCheckSupersession.count ] }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("linked to a duplicate software record")
    expect(retained_records.call).to eq(originals)
    expect(item_a.check_prepared_at).to be_present
    expect(item_a.check_printed_at).to be_nil
    expect(item_b.duplicate_check_linked?).to be(true)
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }.not_to raise_error
  end

  it "corrects a prepared TOG check and payroll check together without recreating the tax payment" do
    item_a.update!(withholding_tax: 150)
    non_employee_check.update!(payable_to: "Treasurer of Guam", check_type: "tax_deposit",
      auto_generated_type: "fit_deposit", amount: 150)
    non_employee_check.line_items.create!(description: "FIT withholding", amount: 150, position: 0)
    posting = PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: admin_user)
    entry_ids = posting.entries.where(authority: PayrollLiabilityPostingService::GUAM_DRT).pluck(:id)
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: non_employee_check, entry_ids: entry_ids)
    transmittal = Transmittal.create!(pay_period: pay_period, company: company,
      payroll_check_numbers: %w[3000 3001], non_employee_check_numbers: { non_employee_check.id.to_s => "3500" })
    item_a.mark_package_prepared!(user: admin_user)
    non_employee_check.mark_package_prepared!
    originals = [ item_a, non_employee_check ].map { |record| record.reload.attributes.except("check_number", "updated_at") }
    allocations = non_employee_check.payroll_liability_check_allocations.map(&:attributes)
    journal = posting.entries.map(&:attributes)
    line_items = non_employee_check.line_items.map(&:attributes)
    manifest = [ item_a, non_employee_check ].map do |record|
      type = record.is_a?(PayrollItem) ? "payroll_item" : "non_employee_check"
      {
        "key" => "#{type}:#{record.id}", "source_type" => type, "source_id" => record.id,
        "check_number" => record.check_number,
        "amount" => (record.is_a?(PayrollItem) ? record.net_pay : record.amount).to_s,
        "source_updated_at" => record.updated_at.iso8601(6), "print_count" => 0, "printed_at" => nil
      }
    end
    package = CheckPrintRun.create!(
      company: company, pay_period: pay_period, created_by: admin_user, status: "prepared",
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 2,
      manifest: manifest, storage_key: "check-print-runs/tog-renumber-spec.pdf", filename: "tog-renumber-spec.pdf",
      sha256: "b" * 64, byte_size: 100, generated_at: Time.current
    )
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }.not_to raise_error

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        reason: "Match physical stock before printing",
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
          { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "4101" }
        ],
        **confirm_advance(to: 4102)
      }
    }.to change { NonEmployeeCheckEdit.count }.by(1)
      .and change { AuditLog.where(action: [ "checks#check_number_updated", "non_employee_checks#updated" ]).count }.by(2)
      .and change { NonEmployeeCheck.count }.by(0)

    expect(response).to have_http_status(:ok)
    expect([ item_a.reload.check_number, non_employee_check.reload.check_number ]).to eq(%w[4100 4101])
    expect([ item_a, non_employee_check ].map { |record| record.attributes.except("check_number", "updated_at") }).to eq(originals)
    expect(non_employee_check.payroll_liability_check_allocations.reload.map(&:attributes)).to eq(allocations)
    expect(posting.entries.reload.map(&:attributes)).to eq(journal)
    expect(non_employee_check.line_items.reload.map(&:attributes)).to eq(line_items)
    expect(non_employee_check.edits.last.changed_fields).to eq([ "check_number" ])
    expect(company.reload.next_check_number).to eq(4102)
    expect(transmittal.reload.payroll_check_numbers).to eq(%w[3001 4100])
    expect(transmittal.non_employee_check_numbers).to eq(non_employee_check.id.to_s => "4101")
    expect(non_employee_check.prepared?).to be(false)
    expect {
      non_employee_check.mark_paid!(actor: admin_user, payment_date: Date.current.iso8601)
    }.to raise_error(ArgumentError, /Generate a current check package/)
    expect { CheckPrintRunSelectionVerifier.new(run: package).call }
      .to raise_error(CheckPrintRunSelectionVerifier::StaleSelectionError, /different check number/)
    expect(package.reload.manifest).to eq(manifest)
  end

  %w[printed paid cleared replacement_required voided electronic].each do |state|
    it "rejects a #{state.humanize.downcase} other-payment check without partially changing the worksheet" do
      item_a.mark_package_prepared!(user: admin_user)
      non_employee_check.mark_package_prepared!
      case state
      when "printed"
        non_employee_check.mark_printed!
      when "paid"
        non_employee_check.update!(paid_at: Time.current, paid_by: admin_user)
      when "cleared", "replacement_required"
        # Legacy records can carry reconciliation evidence without payment confirmation.
        migration = ValidateCheckReconciliationEventInserts.new
        migration.down
        non_employee_check.check_reconciliation_events.create!(company: company, pay_period: pay_period,
          recorded_by: admin_user, event_type: state, check_number: non_employee_check.check_number,
          amount: non_employee_check.amount, effective_on: PayrollBusinessClock.today, idempotency_key: SecureRandom.uuid)
        migration.up
      when "voided"
        non_employee_check.void!(reason: "Synthetic voided stock")
      when "electronic"
        non_employee_check.update!(payment_method: "eftps")
      end
      originals = [ item_a, non_employee_check ].map { |record| record.reload.attributes }

      expect {
        patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
          changes: [
            { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
            { source_type: "non_employee_check", source_id: non_employee_check.id, **reviewed_worksheet_row(non_employee_check), check_number: "4101" }
          ]
        }
      }.not_to change { AuditLog.count }

      expect(response).to have_http_status(:unprocessable_entity)
      expect([ item_a, non_employee_check ].map { |record| record.reload.attributes }).to eq(originals)
      expect(company.reload.next_check_number).to eq(3002)
      expect(NonEmployeeCheckEdit.count).to eq(0)
      expect(CheckEvent.where(event_type: "renumbered")).to be_empty
    end
  end

  it "rejects a voided check without partially renumbering a prepared check" do
    item_a.mark_package_prepared!(user: admin_user)
    item_b.update!(voided: true, voided_at: Time.current, void_reason: "Synthetic voided stock")
    originals = [ item_a, item_b ].map { |item| item.reload.attributes }

    expect {
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [
          { source_type: "payroll_item", source_id: item_a.id, check_number: "4100" },
          { source_type: "payroll_item", source_id: item_b.id, check_number: "4101" }
        ]
      }
    }.not_to change { AuditLog.count }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("voided payroll check")
    expect([ item_a, item_b ].map { |item| item.reload.attributes }).to eq(originals)
    expect(company.reload.next_check_number).to eq(3002)
    expect(CheckEvent.where(event_type: "renumbered")).to be_empty
  end

  %w[cleared replacement_required].each do |status|
    it "does not renumber #{status.humanize.downcase} checks or write correction audits" do
      reconcile_item!(item_a, status)
      renumbered_event_count = CheckEvent.where(event_type: "renumbered").count
      correction_audit_count = AuditLog.where(action: "checks#check_number_updated").count

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3100" } ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("cannot be changed after")
      expect(item_a.reload.check_number).to eq("3000")
      expect(CheckEvent.where(event_type: "renumbered").count).to eq(renumbered_event_count)
      expect(AuditLog.where(action: "checks#check_number_updated").count).to eq(correction_audit_count)
    end
  end
end
