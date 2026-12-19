# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Unified check printing workflow", :check_write_guard do
  let(:company) { create(:company, check_stock_type: "first_hawaiian_4up") }
  let(:actor) { create(:user, company: company, organization: company.organization) }
  let(:pay_period) { create(:pay_period, :committed, company: company) }
  let(:printer_profile) do
    PrinterProfile.create!(organization: company.organization, name: "Payroll Room Printer",
      check_stock_type: company.check_stock_type, check_offset_x: 0.125, check_offset_y: -0.025)
  end
  let(:employee) { create(:employee, company: company) }
  let!(:employee_check) do
    create(:payroll_item, :with_check,
      company: company,
      pay_period: pay_period,
      employee: employee,
      check_number: "1002",
      net_pay: 960)
  end
  let!(:non_employee_check) do
    create(:non_employee_check,
      company: company,
      pay_period: pay_period,
      payment_period_type: "pay_period",
      tax_year: nil,
      tax_month: nil,
      check_number: "1001",
      amount: 125.50)
  end
  let(:stored) { {} }
  let(:storage) do
    instance_double(R2StorageService).tap do |service|
      allow(service).to receive(:upload) { |key, io, **| stored[key] = io.read }
      allow(service).to receive(:download) { |key| stored[key] }
      allow(service).to receive(:delete) { |key| stored.delete(key) }
    end
  end

  it "builds one mixed queue in check-number order with the employee's legal name" do
    employee.update!(name_suffix: "III")
    UserPrinterProfileSelection.create!(user: actor, organization: company.organization,
      check_stock_type: company.check_stock_type, printer_profile: printer_profile)
    result = CheckPrintQueueService.new(pay_period: pay_period, actor: actor).call

    expect(result.fetch(:items).map { |item| item.fetch(:key) }).to eq([
      "non_employee_check:#{non_employee_check.id}",
      "payroll_item:#{employee_check.id}"
    ])
    expect(result.fetch(:items).last.fetch(:payee)).to eq("#{employee.full_name} III")
    expect(result.dig(:meta, :unprinted)).to eq(2)
    expect(result.dig(:meta, :check_stock_type)).to eq("first_hawaiian_4up")
    expect(result.dig(:meta, :printer_profile, :id)).to eq(printer_profile.id)
  end

  it "uses one Source readiness proof for each check's eligibility and reason" do
    expect(TimeTracking::FinancialCorrectionService).to receive(:payment_blocker).once.with(have_attributes(id: employee_check.id)).and_return("Source confirmation pending")
    result = CheckPrintQueueService.new(pay_period: pay_period).call
    check = result.fetch(:items).find { |row| row[:source_id] == employee_check.id && row[:source_type] == "payroll_item" }
    expect(check).to include(eligible: false, disabled_reason: "Source confirmation pending")
  end

  it "keeps an older unnumbered non-employee check visible but ineligible" do
    pending_check = create(:non_employee_check,
      company: company,
      pay_period: pay_period,
      payment_period_type: "pay_period",
      tax_year: nil,
      tax_month: nil,
      check_number: nil,
      payable_to: "Treasurer of Guam",
      amount: 43.13)

    result = CheckPrintQueueService.new(pay_period: pay_period).call
    item = result.fetch(:items).find { |entry| entry.fetch(:key) == "non_employee_check:#{pending_check.id}" }

    expect(item).to include(
      check_number: "",
      status: "pending",
      eligible: false,
      disabled_reason: "Assign a check number before printing"
    )
  end

  it "prepares selected checks when the exact mixed package is saved" do
    employee.update!(name_suffix: "JR")
    run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [ non_employee_check.id ],
      starting_slot: 3,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call

    expect(run.status).to eq("prepared")
    expect(run.manifest.map { |entry| entry.fetch("check_number") }).to eq(%w[1001 1002])
    expect(run.manifest.last.fetch("payee")).to eq("#{employee.full_name} Jr.")
    expect(run).to have_attributes(starting_slot: 3, selected_count: 2)
    expect(run).to have_attributes(printer_profile_id: printer_profile.id)
    expect(run.calibration_snapshot).to include(
      "printer_profile_name" => "Payroll Room Printer",
      "printer_profile_lock_version" => printer_profile.lock_version,
      "check_offset_x" => "0.125"
    )
    expect(stored.fetch(run.storage_key)).to start_with("%PDF")
    expect(employee_check.reload.check_printed_at).to be_nil
    expect(non_employee_check.reload.printed_at).to be_nil
    expect(employee_check.check_prepared_at).to be_present
    expect(non_employee_check.prepared_at).to be_present
    expect(employee_check.check_print_count).to eq(0)
    expect(non_employee_check.print_count).to eq(0)
    expect(employee_check.check_events.where(event_type: "prepared").count).to eq(1)
    expect(employee_check.check_events.where(event_type: "printed")).to be_empty

    prepared_queue = CheckPrintQueueService.new(pay_period: pay_period, actor: actor).call
    expect(prepared_queue.dig(:meta, :total)).to eq(2)
    expect(prepared_queue.dig(:meta, :prepared)).to eq(2)
    expect(prepared_queue.fetch(:items)).to all(include(status: "prepared", eligible: true))

    second_run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [ non_employee_check.id ],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call
    expect(second_run).to have_attributes(status: "prepared", selected_count: 2)
    expect(employee_check.reload.check_print_count).to eq(0)
    expect(non_employee_check.reload.print_count).to eq(0)
    expect(employee_check.check_events.where(event_type: "prepared").count).to eq(1)

    employee_check.mark_delivered!(expected_fingerprint: employee_check.issue_fingerprint, expected_check_number: employee_check.check_number, expected_net_pay: employee_check.net_pay, user: actor, delivered_on: employee_check.pay_period.pay_date,
      delivery_method: "hand_delivery", attestation: true)
    non_employee_check.mark_paid!(actor: actor, payment_date: PayrollBusinessClock.today)
    expect(CheckReconciliationStatus.for(employee_check.reload)).to eq("issued")
    expect(CheckReconciliationStatus.for(non_employee_check.reload)).to eq("issued")
    non_employee_check.void!(reason: "Payment was returned before clearing")
    expect(non_employee_check.reload).to be_voided
  end

  it "uses a unique download filename for every generated package" do
    first_run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call
    second_run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call

    expect(first_run.filename).to match(/\Acheck_run_\d{4}-\d{2}-\d{2}_[0-9a-f-]{36}\.pdf\z/)
    expect(second_run.filename).not_to eq(first_run.filename)
    expect(second_run.storage_key).not_to eq(first_run.storage_key)
  end

  # Print checks can show an outdated list. The server builds every package
  # from the checks as they are now, refuses checks that can't be printed,
  # and never records payment evidence, so an outdated screen can cause at
  # most an extra print, never a wrong issue or payment record.
  it "builds a package from the current checks and refuses ones that can't be printed, whatever the screen showed" do
    generate = lambda do |ids|
      CheckPrintRunGenerationService.new(pay_period: pay_period, actor: actor, payroll_item_ids: ids, non_employee_check_ids: [],
        starting_slot: 1, printer_profile_id: printer_profile.id, printer_profile_lock_version: printer_profile.lock_version,
        storage: storage).call
    end
    voided = create(:payroll_item, :with_check, company: company, pay_period: pay_period,
      employee: create(:employee, company: company), check_number: "1003", net_pay: 400)
    voided.void!(user: actor, reason: "Damaged in the printer tray")
    no_pay = create(:payroll_item, :with_check, company: company, pay_period: pay_period,
      employee: create(:employee, company: company), check_number: "1004", net_pay: 0)

    expect { generate.call([ employee_check.id, voided.id ]) }
      .to raise_error(CheckPrintRunGenerationService::InvalidSelectionError, "Employee check #1003 is no longer printable")
    expect { generate.call([ employee_check.id, no_pay.id ]) }
      .to raise_error(CheckPrintRunGenerationService::InvalidSelectionError, "Employee check #1004 is no longer printable")
    expect(CheckPrintRun.where(pay_period: pay_period)).to be_empty

    # Renumbered and recalculated after the screen loaded: the package uses today's values.
    employee_check.update!(check_number: "1777", net_pay: 955.25)
    run = generate.call([ employee_check.id ])
    expect(run.manifest.sole).to include("check_number" => "1777", "amount" => "955.25")

    # An issued check can be printed again as a copy; its issue record is untouched.
    employee_check.reload.mark_delivered!(expected_fingerprint: employee_check.issue_fingerprint, expected_check_number: employee_check.check_number,
      expected_net_pay: employee_check.net_pay, user: actor, delivered_on: employee_check.pay_period.pay_date,
      delivery_method: "hand_delivery", attestation: true)
    delivery = employee_check.check_events.find_by!(event_type: "delivered")
    copy = generate.call([ employee_check.id ])
    expect(copy.manifest.sole).to include("check_number" => "1777", "amount" => "955.25")
    expect(employee_check.check_events.where(event_type: "delivered").to_a).to eq([ delivery ])
    expect(CheckReconciliationStatus.for(employee_check.reload)).to eq("issued")
    expect(employee_check.check_events.where(event_type: %w[delivered]).count).to eq(1)
  end

  it "requires a new package if a prepared check changes" do
    run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call
    expect(CheckPrintRunHistoryVerifier.new(runs: [ run ]).call.fetch(run.id).first).to eq("prepared")
    employee_check.update!(check_number: "1999")

    expect(run.reload.status).to eq("prepared")
    expect(CheckPrintRunHistoryVerifier.new(runs: [ run ]).call.fetch(run.id).first).to eq("outdated")
    expect(employee_check.reload.check_prepared?).to be(false)
    expect {
      employee_check.mark_delivered!(expected_fingerprint: employee_check.issue_fingerprint, expected_check_number: employee_check.check_number, expected_net_pay: employee_check.net_pay, user: actor, delivered_on: employee_check.pay_period.pay_date,
        delivery_method: "hand_delivery", attestation: true)
    }.to raise_error(ArgumentError, /Generate a current check package/)
  end

  it "blocks issuance when the employee name suffix on a prepared check changes" do
    run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call
    expect(employee_check.reload.check_prepared?).to be(true)

    employee.update!(name_suffix: "III")
    expect(CheckPrintRunHistoryVerifier.new(runs: [ run ]).call.fetch(run.id).first).to eq("outdated")

    expect {
      employee_check.reload.mark_delivered!(expected_fingerprint: employee_check.reload.issue_fingerprint, expected_check_number: employee_check.reload.check_number, expected_net_pay: employee_check.reload.net_pay, user: actor, delivered_on: employee_check.pay_period.pay_date,
        delivery_method: "hand_delivery", attestation: true)
    }.to raise_error(ArgumentError, /Generate a current check package/)
  end

  it "keeps a saved package current after separate physical print tracking" do
    run = CheckPrintRunGenerationService.new(
      pay_period: pay_period,
      actor: actor,
      payroll_item_ids: [ employee_check.id ],
      non_employee_check_ids: [],
      starting_slot: 1,
      printer_profile_id: printer_profile.id,
      printer_profile_lock_version: printer_profile.lock_version,
      storage: storage
    ).call

    employee_check.mark_printed!(user: actor)

    expect(employee_check.reload.check_print_count).to eq(1)
    expect(CheckPrintRunHistoryVerifier.new(runs: [ run ]).call.fetch(run.id).first).to eq("prepared")
  end

  it "rejects a package when the reviewed printer calibration changed" do
    reviewed_version = printer_profile.lock_version
    printer_profile.update!(check_offset_x: 0.25)

    expect {
      CheckPrintRunGenerationService.new(
        pay_period: pay_period,
        actor: actor,
        payroll_item_ids: [ employee_check.id ],
        non_employee_check_ids: [],
        starting_slot: 1,
        printer_profile_id: printer_profile.id,
        printer_profile_lock_version: reviewed_version,
        storage: storage
      ).call
    }.to raise_error(CheckRenderSettings::StaleProfileError, /changed after you opened/)

    expect(CheckPrintRun.where(pay_period: pay_period)).to be_empty
    expect(stored).to be_empty
  end

  it "does not prepare checks when the saved artifact fails verification" do
    allow(storage).to receive(:download).and_return("corrupt bytes")

    expect {
      CheckPrintRunGenerationService.new(
        pay_period: pay_period,
        actor: actor,
        payroll_item_ids: [ employee_check.id ],
        non_employee_check_ids: [ non_employee_check.id ],
        starting_slot: 1,
        printer_profile_id: printer_profile.id,
        printer_profile_lock_version: printer_profile.lock_version,
        storage: storage
      ).call
    }.to raise_error(R2StorageService::UploadError, /integrity check/)

    expect(CheckPrintRun.where(pay_period: pay_period)).to be_empty
    expect(employee_check.reload.check_prepared_at).to be_nil
    expect(non_employee_check.reload.prepared_at).to be_nil
  end

  # A contractor check's package prints what was withheld: the 3-part stub
  # lists the deduction and reconciles to net, and the four-up face (no stub)
  # carries the net amount.
  describe "a contractor check with a withheld deduction" do
    let(:contractor) { create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample") }
    let!(:contractor_check) do
      field = PayrollFieldDefinition.create!(company: company, name: "Truck loan", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
      create(:payroll_item, :with_check, company: company, pay_period: pay_period, employee: contractor,
        employment_type: "contractor", check_number: "1003", salary_override: 2_500, gross_pay: 2_500,
        withholding_tax: 0, social_security_tax: 0, medicare_tax: 0, total_deductions: 60, net_pay: 2_440).tap do |item|
        item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name, kind: "deduction",
          tax_treatment: "post_tax_deduction", category: "loan", amount: 60, source: "employee_default")
      end
    end

    def package_text(stock)
      company.update!(check_stock_type: stock)
      profile = PrinterProfile.create!(organization: company.organization, name: "#{stock} printer", check_stock_type: stock)
      run = CheckPrintRunGenerationService.new(pay_period: pay_period, actor: actor, payroll_item_ids: [ contractor_check.id ],
        non_employee_check_ids: [], starting_slot: 1, printer_profile_id: profile.id,
        printer_profile_lock_version: profile.lock_version, storage: storage).call
      expect(run.status).to eq("prepared")
      PDF::Reader.new(StringIO.new(stored.fetch(run.storage_key))).pages.map(&:text).join("\n")
    end

    it "lists the deduction on both 3-part stubs" do
      text = package_text("bottom_check")

      expect(text.scan("Truck loan").size).to eq(2)
      expect(text).to include("2,500.00", "60.00", "2,440.00")
    end

    it "prints the net amount on the First Hawaiian four-up face" do
      text = package_text("first_hawaiian_4up")

      expect(text).to include("2,440.00")
      expect(text).not_to include("2,500.00")
    end
  end

  it "keeps PDF parser details out of package assembly errors" do
    service = CheckPrintRunGenerationService.allocate
    allow(CombinePDF).to receive(:parse).and_raise(ArgumentError, "private xref parser detail")
    allow(Rails.logger).to receive(:error)

    expect {
      service.send(:combine_pdfs, [ "first", "second" ])
    }.to raise_error(
      CheckPrintRunGenerationService::PdfAssemblyError,
      "The package PDF could not be assembled"
    )
    expect(Rails.logger).to have_received(:error).with(include("ArgumentError: private xref parser detail"))
  end

  context "on single-check stock" do
    let(:company) { create(:company, check_stock_type: "top_check") }

    # Once when rendering and once when rechecking the locked selection.
    it "loads scheduled loan stub lines for every check once per pass" do
      second_employee = create(:employee, company: company)
      second_check = create(:payroll_item, :with_check, company: company, pay_period: pay_period, employee: second_employee,
        check_number: "1003", net_pay: 940)
      loan_line_queries = 0
      counter = lambda do |*, payload|
        next if payload[:cached] || payload[:name] == "SCHEMA"

        loan_line_queries += 1 if payload[:sql].match?(/FROM "payroll_item_loan_schedule_lines"/)
      end

      run = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        CheckPrintRunGenerationService.new(
          pay_period: pay_period,
          actor: actor,
          payroll_item_ids: [ employee_check.id, second_check.id ],
          non_employee_check_ids: [],
          starting_slot: 1,
          printer_profile_id: printer_profile.id,
          printer_profile_lock_version: printer_profile.lock_version,
          storage: storage
        ).call
      end

      expect(run.manifest.size).to eq(2)
      expect(loan_line_queries).to eq(2)
    end
  end
end
