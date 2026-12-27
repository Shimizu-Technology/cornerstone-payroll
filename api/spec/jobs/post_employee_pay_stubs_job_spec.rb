# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe PostEmployeePayStubsJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:period) { create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 8, 1), start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 14), pay_date: Date.new(2026, 8, 20)) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:employee) { create(:employee, company: company, updated_at: Time.utc(2026, 8, 1)) }
  let(:item) { create(:payroll_item, pay_period: period, employee: employee, gross_pay: 1_200, net_pay: 960, payment_delivery_method: "direct_deposit") }
  let(:storage) { instance_double(R2StorageService, upload: true, delete: true, download: nil) }
  let(:cutoff) { Time.utc(2026, 8, 19, 20) }
  let(:documents) { EmployeeDocument.where(payroll_item: item).order(:revision) }

  RSpec::Matchers.define_negated_matcher :not_change, :change

  before do
    features = instance_double(CompanyFeatures, employee_portal_feature?: true, employee_stubs_enabled_since: period.pay_date)
    allow(CompanyFeatures).to receive(:for).and_return(features)
    allow(R2StorageService).to receive(:new).and_return(storage)
  end

  def run_at(time)
    travel_to(time) { described_class.perform_now }
  end

  it "posts exactly once at 6am Guam and freezes the employee PDF and fingerprint" do
    item
    expect { run_at(cutoff - 1.second) }.not_to change(EmployeeDocument, :count)
    expect { run_at(cutoff) }.to change(EmployeeDocument, :count).by(1)

    doc = documents.first
    expect(doc).to have_attributes(status: "posted", posted_at: cutoff, revision: 1, corrected: false)
    expect(storage).to have_received(:upload).with(doc.storage_key, satisfy do |bytes|
      text = PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join
      Digest::SHA256.hexdigest(bytes) == doc.sha256 && text.include?("Direct deposit") && !text.include?("transfer not confirmed")
    end, content_type: "application/pdf").once
    expect { run_at(cutoff + 5.minutes) }.not_to change(EmployeeDocument, :count)
  end

  [ nil, "Kitchen" ].each do |old_department|
    it "preserves posted earnings YTD when the prior fallback was #{old_department || 'Regular Pay'}" do
      require Rails.root.join("db/migrate/20261128010100_pin_employee_stub_wage_labels")
      department = create(:department, company: company, name: "Kitchen")
      employee.update!(department: old_department && department)
      prior = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 7, 18),
        end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 6))
      create(:payroll_item, employee: employee, pay_period: prior, gross_pay: 800, net_pay: 640,
        hours_worked: 40, pay_rate: 20, payment_delivery_method: "direct_deposit")
      item.update!(gross_pay: 800, net_pay: 640, hours_worked: 40, pay_rate: 20)
      PayrollItemEarning.create!(payroll_item: item, category: "regular", label: "Kitchen", amount: 800, hours: 40, rate: 20)

      # Recreate the old input to freeze a document exactly as before the migration.
      allow_any_instance_of(Employee).to receive(:legacy_stub_regular_wage_label).and_return(old_department)
      run_at(cutoff)
      original = documents.sole
      allow_any_instance_of(Employee).to receive(:legacy_stub_regular_wage_label).and_call_original
      migration = PinEmployeeStubWageLabels.new
      migration.suppress_messages { migration.send(:pin_existing_labels) }
      expect(employee.reload.legacy_stub_regular_wage_label).to eq(old_department)

      employee.update!(department: department)
      expect(PayStubGenerator.new(item.reload).employee_payroll_facts_sha256).not_to eq(original.payroll_facts_sha256) unless old_department
      expect { run_at(cutoff + 5.minutes) }.not_to change(EmployeeDocument, :count)
      department.update!(name: "Production")
      expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocument, :count)
      expect(documents.reload.sole).to have_attributes(id: original.id, status: "posted", payroll_facts_sha256: original.payroll_facts_sha256)
      expect(PayStubGenerator.new(item.reload).employee_payroll_facts_sha256).not_to eq(original.payroll_facts_sha256) if old_department
    end
  end

  it "posts a new revision when only the employee's suffix changes" do
    item
    run_at(cutoff)
    original = documents.sole

    travel_to(cutoff + 1.minute) { employee.update!(name_suffix: "III") }
    expect { run_at(cutoff + 5.minutes) }.to change(EmployeeDocument, :count).by(1)
      .and not_change(EmployeeDocumentNotice, :count)

    replacement = documents.reload.last
    expect(original.reload).to be_replaced
    expect(replacement).to have_attributes(revision: 2, status: "posted", money_changed: false, replaces_document: original)
    expect(replacement.payroll_facts_sha256).not_to eq(original.payroll_facts_sha256)
    expect(storage).to have_received(:upload).with(replacement.storage_key, satisfy do |bytes|
      PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join.include?(employee.legal_name)
    end, content_type: "application/pdf").once
    expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocument, :count)
  end

  it "posts a corrected revision and queues one notice when withholding increases by one dollar" do
    item
    run_at(cutoff)
    item.update_columns(withholding_tax: item.withholding_tax.to_d + 1, updated_at: cutoff + 1.minute)

    expect { run_at(cutoff + 5.minutes) }.to change(EmployeeDocumentNotice, :count).by(1)
    expect(documents.last).to have_attributes(money_changed: true, correction_label?: true)
    expect(EmployeeDocumentNotice.last).to have_attributes(kind: "pay_stub_corrected", status: "pending",
      employee_document: documents.last, employee: employee)
    expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocumentNotice, :count)
  end

  it "dispatches a correction notice once to the verified employee address" do
    employee.update!(email: "worker@example.test", email_verified_at: cutoff - 1.day)
    user = create(:user, company: company, role: :portal_employee)
    EmployeeAccountLink.create!(user: user, company: company, employee: employee, status: "active", activated_at: cutoff - 1.day)
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "synthetic-correction-notice" })

    item
    run_at(cutoff)
    item.update_columns(withholding_tax: item.withholding_tax.to_d + 1, updated_at: cutoff + 1.minute)
    run_at(cutoff + 5.minutes)
    notice = EmployeeDocumentNotice.sole
    travel_to(cutoff + 6.minutes) { employee.update!(name_suffix: "III") }
    expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocumentNotice, :count)
    expect(documents.reload.last).to have_attributes(money_changed: false, correction_label?: true)
    expect(notice.reload.employee_document).to eq(documents.last)
    2.times { DispatchEmployeeTaxFormNoticesJob.perform_now }

    expect(PortalNotifications::Transport).to have_received(:deliver).with(
      hash_including(to: "worker@example.test", subject: "Your pay stub for August 20, 2026 was corrected",
        text: include("August 20, 2026")),
      idempotency_key: "employee-pay-stub-notice-#{EmployeeDocumentNotice.sole.id}").once
    expect(EmployeeDocumentNotice.sole.status).to eq("sent")
  end

  it "moves a retryable correction notice across a details update and preserves attempts" do
    item
    run_at(cutoff)
    item.update_columns(withholding_tax: 1, updated_at: cutoff + 1.minute)
    run_at(cutoff + 5.minutes)
    notice = EmployeeDocumentNotice.sole
    notice.update!(status: "failed", attempts: 2)
    retry_at = notice.updated_at

    travel_to(cutoff + 6.minutes) { employee.update!(name_suffix: "III") }
    expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocumentNotice, :count)
    expect(notice.reload).to have_attributes(employee_document: documents.last, status: "failed", attempts: 2, updated_at: retry_at)
  end

  it "posts with a correction notice when the legacy predecessor PDF is missing" do
    item
    run_at(cutoff)
    documents.update_all(printed_figures_sha256: nil, current_figures_sha256: nil)
    travel_to(cutoff + 1.minute) { employee.update!(name_suffix: "III") }

    expect { run_at(cutoff + 5.minutes) }.to change(EmployeeDocumentNotice, :count).by(1)
    expect(documents.last).to have_attributes(money_changed: nil, correction_label?: true, revision: 2)
  end

  it "retries an unavailable predecessor download on the next sweep" do
    item
    run_at(cutoff)
    documents.update_all(printed_figures_sha256: nil, current_figures_sha256: nil)
    travel_to(cutoff + 1.minute) { employee.update!(name_suffix: "III") }
    allow(storage).to receive(:download).and_raise(R2StorageService::DownloadError)

    expect { run_at(cutoff + 5.minutes) }.not_to change(EmployeeDocument, :count)
    allow(storage).to receive(:download).and_return(nil)
    expect { run_at(cutoff + 10.minutes) }.to change(EmployeeDocument, :count).by(1)
  end

  it "backfills legacy labels from frozen PDFs and writes only when requested" do
    item
    frozen = {}
    allow(storage).to receive(:upload) { |key, bytes, **| frozen[key] = bytes }
    allow(storage).to receive(:download) { |key| frozen.fetch(key) }
    run_at(cutoff)
    travel_to(cutoff + 1.minute) { employee.update!(name_suffix: "III") }
    run_at(cutoff + 5.minutes)
    item.update_columns(withholding_tax: item.withholding_tax.to_d + 1, updated_at: cutoff + 6.minutes)
    run_at(cutoff + 10.minutes)
    travel_to(cutoff + 11.minutes) { employee.update!(name_suffix: "IV") }
    run_at(cutoff + 15.minutes)
    documents.update_all(printed_figures_sha256: nil, current_figures_sha256: nil, money_changed: nil, correction_label: nil)
    before = documents.pluck(:sha256, :updated_at)

    Rake.with_application do |app|
      app.rake_require("tasks/pay_stub_revisions", [ Rails.root.join("lib").to_s ])
      app.define_task(Rake::Task, :environment)
      task = app["employee_documents:classify_pay_stub_revisions"]
      expect { task.execute }.to output(/money_changed=1\nsame_figures=2\nytd_changed=0\nlabel_changes=1/).to_stdout
      expect(documents.reload.pluck(:money_changed)).to eq([ nil, nil, nil, nil ])

      previous_apply = ENV["APPLY"]
      begin
        ENV["APPLY"] = "1"
        expect { task.execute }.to output(/label_changes=1/).to_stdout
      ensure
        ENV["APPLY"] = previous_apply
      end
    end

    expect(documents.reload.pluck(:money_changed)).to eq([ false, false, true, false ])
    expect(documents.map(&:correction_label?)).to eq([ false, false, true, true ])
    expect(documents.first.current_figures_sha256).to be_present
    expect(documents.first.printed_figures_sha256).to be_present
    expect(documents.pluck(:sha256, :updated_at)).to eq(before)
    expect(EmployeeDocumentNotice.count).to eq(1)
  end

  it "waits for committed payroll and for assignment of the paper check number" do
    item.update_columns(payment_delivery_method: "paper_check")
    period.update_columns(status: "approved")
    expect { run_at(cutoff) }.not_to change(EmployeeDocument, :count)
    period.update_columns(status: "committed", committed_at: cutoff + 5.minutes)
    expect { run_at(cutoff + 5.minutes) }.not_to change(EmployeeDocument, :count)
    item.update_columns(check_number: "4012")
    expect { run_at(cutoff + 10.minutes) }.to change(EmployeeDocument, :count).by(1)
    expect(documents.first.payment_line).to eq("Check #4012")
  end

  it "withdraws a voided check until a numbered replacement and ignores payment evidence" do
    uploads = []
    allow(storage).to receive(:upload) do |key, *|
      uploads << key
      true
    end
    frozen_state = lambda do
      latest = documents.reload.last
      [ EmployeeDocument.count, latest.storage_key, latest.sha256, latest.payroll_facts_sha256, uploads.size ]
    end
    item
    run_at(cutoff)
    travel_to(cutoff + 1.minute) do
      DirectDepositPaymentConfirmation.create!(
        payroll_item: item, user: actor, settled_on: period.pay_date, bank_reference: "test confirmation"
      )
    end
    expect { run_at(cutoff + 5.minutes) }.not_to change(&frozen_state)

    item.update_columns(payment_delivery_method: "paper_check", check_number: "4012", updated_at: cutoff + 6.minutes)
    expect { run_at(cutoff + 10.minutes) }.to change(EmployeeDocument, :count).by(1)
    item.update_columns(voided: true, updated_at: cutoff + 11.minutes)
    original_check = documents.reload.last
    expect { run_at(cutoff + 15.minutes) }.to change { original_check.reload.status }.from("posted").to("withdrawn")
    expect(original_check.withdrawal_reason).to eq("void")
    expect(EmployeeDocument.posted.where(payroll_item: item)).to be_empty
    expect(storage).to have_received(:upload).twice
    item.update_columns(voided: false, check_number: "4013", updated_at: cutoff + 16.minutes)
    expect { run_at(cutoff + 20.minutes) }.to change(EmployeeDocument, :count).by(1)
    travel_to(cutoff + 21.minutes) do
      item.update_columns(check_printed_at: Time.current, updated_at: Time.current)
      item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay, user: actor, delivered_on: period.pay_date,
        delivery_method: CheckEvent::DELIVERY_EVIDENCE_TYPES.first, attestation: true)
    end
    expect { run_at(cutoff + 25.minutes) }.not_to change(&frozen_state)

    expect(documents.reload.pluck(:status)).to eq(%w[replaced replaced posted])
    expect(documents.pluck(:payment_line)).to eq([ "Direct deposit", "Check #4012", "Check #4013" ])
    expect(documents.last).to have_attributes(corrected: true, replaces_document_id: original_check.id)
    expect(EmployeeDocumentNotice.count).to eq(0)

    travel_to(cutoff + 26.minutes) { employee.update!(name_suffix: "III") }
    run_at(cutoff + 30.minutes)
    expect(documents.reload.last).to have_attributes(money_changed: false, correction_label?: true)
    expect(EmployeeDocumentNotice.count).to eq(0)
  end

  it "notifies when a reinstated check changes amounts and preserves the correction through a details update" do
    item.update_columns(payment_delivery_method: "paper_check", check_number: "4012")
    run_at(cutoff)
    item.update_columns(voided: true, updated_at: cutoff + 1.minute)
    run_at(cutoff + 5.minutes)
    item.update_columns(voided: false, check_number: "4013", withholding_tax: 1, net_pay: 959, updated_at: cutoff + 6.minutes)

    expect { run_at(cutoff + 10.minutes) }.to change(EmployeeDocumentNotice, :count).by(1)
    expect(documents.reload.last).to have_attributes(money_changed: true, correction_label?: true)
    notice = EmployeeDocumentNotice.sole

    travel_to(cutoff + 11.minutes) { employee.update!(name_suffix: "III") }
    expect { run_at(cutoff + 15.minutes) }.not_to change(EmployeeDocumentNotice, :count)
    expect(notice.reload.employee_document).to eq(documents.reload.last)
    expect(documents.last).to have_attributes(money_changed: false, correction_label?: true)
  end

  it "revises the frozen PDF when staff corrects the pay date" do
    item
    run_at(cutoff)
    original = documents.first
    travel_to(cutoff + 10.minutes) do
      PayPeriodPayDateCorrectionService.call(pay_period: period, new_pay_date: period.pay_date + 1.day,
        reason: "Correct the pay date on the issued stub", actor: actor)
    end
    run_at(cutoff + 1.day)
    corrected = documents.reload.last
    expect(corrected).to have_attributes(money_changed: false, replaces_document_id: original.id)
    expect(corrected.payroll_facts_sha256).not_to eq(original.payroll_facts_sha256)
    expect(storage).to have_received(:upload).with(corrected.storage_key, satisfy { |bytes|
      PDF::Reader.new(StringIO.new(bytes)).page(1).text.include?("08/21/2026")
    }, content_type: "application/pdf")
  end

  it "checks an unchanged fingerprint once after an unrelated update" do
    item.update_columns(updated_at: cutoff - 1.day)
    period.update_columns(updated_at: cutoff - 1.day)
    run_at(cutoff)
    doc = documents.first
    item.update_columns(updated_at: cutoff + 1.minute)
    expect { run_at(cutoff + 5.minutes) }.to change { doc.reload.payroll_facts_checked_at }.to(cutoff + 5.minutes)
    expect { run_at(cutoff + 10.minutes) }.not_to change { doc.reload.payroll_facts_checked_at }
    expect(storage).to have_received(:upload).once
  end

  it "reports a failed item and posts the remaining item" do
    item
    other = create(:payroll_item, pay_period: period, employee: create(:employee, company: company), gross_pay: 500,
      net_pay: 400, payment_delivery_method: "direct_deposit")
    error = ArgumentError.new("synthetic posting error")
    allow(storage).to receive(:upload).and_raise(error)
    allow(storage).to receive(:upload).with(include("/payroll_item_#{other.id}/"), anything, content_type: "application/pdf").and_return(true)
    allow(Rails.error).to receive(:report)

    expect { run_at(cutoff) }.to change(EmployeeDocument, :count).by(1)
    expect(EmployeeDocument.posted.find_by!(payroll_item: other)).to be_present
    expect(Rails.error).to have_received(:report).with(error, handled: true, context: { payroll_item_id: item.id })
  end

  it "skips the notice hook when backfilling older pay dates" do
    item
    allow(CompanyFeatures.for(company)).to receive(:employee_stubs_enabled_since).and_return(period.pay_date + 1.day)
    expect_any_instance_of(EmployeeDocuments::PostPayStub).not_to receive(:enqueue_employee_pay_stub_notice)
    expect { run_at(cutoff + 1.day) }.to change(EmployeeDocument, :count).by(1)
  end

  it "calls the notice hook when activation falls between the period end and pay date" do
    item
    allow(CompanyFeatures.for(company)).to receive(:employee_stubs_enabled_since).and_return(period.end_date + 3.days)
    expect_any_instance_of(EmployeeDocuments::PostPayStub).to receive(:enqueue_employee_pay_stub_notice)
    run_at(cutoff)
  end

  it "removes a newly uploaded PDF when a later posting step rolls back" do
    item
    allow_any_instance_of(EmployeeDocuments::PostPayStub).to receive(:enqueue_employee_pay_stub_notice)
      .and_raise(ArgumentError, "synthetic notice failure")
    expect { run_at(cutoff) }.not_to change(EmployeeDocument, :count)
    expect(storage).to have_received(:delete).with(include("/payroll_item_#{item.id}/")).once
  end

  it "withdraws reversed payroll and links a later full correction to the archived original" do
    item
    run_at(cutoff)
    original = documents.first
    period.update_columns(correction_status: "voided")
    expect { run_at(cutoff + 5.minutes) }.to change { original.reload.status }.from("posted").to("withdrawn")

    corrective_period = create(:pay_period, :committed, company: company, committed_at: cutoff + 6.minutes, start_date: period.start_date,
      end_date: period.end_date, pay_date: period.pay_date)
    corrective_item = create(:payroll_item, pay_period: corrective_period, employee: employee,
      gross_pay: 900, net_pay: 700, payment_delivery_method: "direct_deposit", financial_correction_origin_item: item)
    run_at(cutoff + 10.minutes)
    expect(original.reload).to be_replaced
    correction = EmployeeDocument.find_by!(payroll_item: corrective_item)
    expect(EmployeeDocumentNotice.sole.employee_document).to eq(correction)
    expect(correction).to have_attributes(
      status: "posted", revision: 1, corrected: true, replaces_document_id: original.id
    )
  end

  it "replaces the withdrawn original when an intermediate correction never posted" do
    item
    run_at(cutoff)
    original = documents.first
    period.update_columns(correction_status: "voided")
    run_at(cutoff + 5.minutes)
    expect(original.reload).to be_withdrawn

    intermediate_period = create(:pay_period, :committed, company: company, committed_at: cutoff + 6.minutes,
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    intermediate = create(:payroll_item, pay_period: intermediate_period, employee: employee,
      net_pay: 700, payment_delivery_method: "direct_deposit", financial_correction_origin_item: item)
    intermediate_period.update_columns(correction_status: "voided")

    final_period = create(:pay_period, :committed, company: company, committed_at: cutoff + 8.minutes,
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    final_item = create(:payroll_item, pay_period: final_period, employee: employee,
      net_pay: 800, payment_delivery_method: "direct_deposit", financial_correction_origin_item: intermediate)
    run_at(cutoff + 10.minutes)

    expect(EmployeeDocument.where(payroll_item: intermediate)).to be_empty
    expect(original.reload).to be_replaced
    expect(EmployeeDocument.find_by!(payroll_item: final_item)).to have_attributes(
      status: "posted", corrected: true, replaces_document_id: original.id
    )
  end

  context "with a delta correction" do
    let(:delta_period) do
      create(:pay_period, :committed, company: company, committed_at: cutoff, start_date: period.start_date,
        end_date: period.end_date, pay_date: period.pay_date)
    end
    let(:delta) do
      create(:payroll_item, pay_period: delta_period, employee: employee, gross_pay: 100, net_pay: 80,
        payment_delivery_method: "direct_deposit", correction_for_payroll_item: item)
    end
    let(:delta_documents) { EmployeeDocument.where(payroll_item: delta).order(:revision) }

    it "holds the delta when its origin does not have an active stub" do
      delta
      item.update_columns(payment_delivery_method: "paper_check")
      allow(Rails.logger).to receive(:info).and_call_original

      expect { run_at(cutoff) }.not_to change(EmployeeDocument, :count)
      expect(storage).not_to have_received(:upload)
      expect(Rails.logger).to have_received(:info)
        .with("Employee pay stub waiting for origin document for payroll item #{delta.id}").once
    end

    it "holds the delta after a failed origin upload and posts it linked on the next successful run" do
      delta
      allow(storage).to receive(:upload)
        .with(include("/payroll_item_#{item.id}/"), anything, content_type: "application/pdf")
        .and_raise(ArgumentError, "synthetic upload failure")

      expect { run_at(cutoff) }.not_to change(EmployeeDocument, :count)
      expect(storage).not_to have_received(:upload)
        .with(include("/payroll_item_#{delta.id}/"), anything, content_type: "application/pdf")

      allow(storage).to receive(:upload)
        .with(include("/payroll_item_#{item.id}/"), anything, content_type: "application/pdf").and_return(true)
      expect { run_at(cutoff + 5.minutes) }.to change(EmployeeDocument, :count).by(2)
      original = documents.first
      expect(original).to be_posted
      expect(delta_documents.first).to have_attributes(status: "posted", revision: 1, corrected: true, replaces_document: original)
      expect(EmployeeDocumentNotice.sole.employee_document).to eq(delta_documents.first)
    end

    it "repairs an unlinked legacy copy with an unchanged, already checked fingerprint" do
      item
      run_at(cutoff)
      original = documents.first
      delta.update_columns(updated_at: cutoff - 1.day)
      delta_period.update_columns(updated_at: cutoff - 1.day)
      fingerprint = PayStubGenerator.new(delta, employee_copy: true).employee_payroll_facts_sha256
      legacy = EmployeeDocument.create!(company: company, payroll_item: delta, revision: 1, storage_key: "legacy.pdf",
        sha256: "0" * 64, posted_at: cutoff, payroll_facts_checked_at: cutoff, payroll_facts_sha256: fingerprint)

      expect { run_at(cutoff + 5.minutes) }.to change { delta_documents.count }.by(1)
      expect(legacy.reload).to be_replaced
      expect(original.reload).to be_posted
      expect(delta_documents.last).to have_attributes(status: "posted", revision: 2, corrected: true,
        replaces_document: original, payroll_facts_sha256: fingerprint)
      expect { run_at(cutoff + 10.minutes) }.not_to change { delta_documents.count }
    end
  end

  describe "printed YTD" do
    def posted_text(document)
      text = nil
      expect(storage).to have_received(:upload).with(document.storage_key, satisfy { |bytes|
        text = PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
      }, content_type: "application/pdf")
      text
    end

    it "revises a posted stub when an earlier check's change moves a YTD amount it prints, and only then" do
      earlier_period = create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 7, 20),
        start_date: Date.new(2026, 7, 18), end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 6))
      earlier = create(:payroll_item, pay_period: earlier_period, employee: employee, gross_pay: 1_000, net_pay: 800,
        payment_delivery_method: "direct_deposit")
      item
      run_at(cutoff)
      original = documents.sole

      earlier.update_columns(gross_pay: 1_100, net_pay: 880)
      item.update_columns(updated_at: cutoff + 1.minute)
      run_at(cutoff + 5.minutes)

      expect(documents.reload.pluck(:revision)).to eq([ 1, 2 ])
      expect(original.reload).to be_replaced
      expect(posted_text(documents.last)).to include("Gross Earnings $2,300.00", "Net Pay $1,840.00")
      expect(documents.last).to have_attributes(money_changed: false, correction_label?: false, ytd_changed: true)
      expect(EmployeeDocumentNotice.where(employee_document_id: documents.select(:id))).to be_empty
      item.update_columns(updated_at: cutoff + 6.minutes)
      expect { run_at(cutoff + 10.minutes) }.not_to change(EmployeeDocument, :count)
    end

    it "revises a later stub once when an earlier check moves one cent from bonus to salary" do
      earlier_period = create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 7, 20),
        start_date: Date.new(2026, 7, 18), end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 6))
      earlier = create(:payroll_item, :salary, pay_period: earlier_period, employee: employee, bonus: 150,
        gross_pay: 1_200, net_pay: 960, payment_delivery_method: "direct_deposit")
      item
      run_at(cutoff)
      expect(posted_text(documents.sole)).to include("$1,050.00", "$150.00")

      earlier.update_columns(bonus: 150.01)
      item.update_columns(updated_at: cutoff + 1.minute)
      expect { run_at(cutoff + 5.minutes) }.to change { documents.count }.by(1)
      expect(posted_text(documents.last)).to include("$1,049.99", "$150.01", "Gross Earnings $2,400.00")

      item.update_columns(updated_at: cutoff + 6.minutes)
      expect { run_at(cutoff + 10.minutes) }.not_to change { documents.count }
    end

    # Review 2, point 1: a flat-fee contractor's stub no longer prints an
    # Hours column. One posted before that has an Hours "—" cell in its
    # stored figures; the same money must still match it.
    context "with a flat-fee contractor's stub posted with an Hours column" do
      let(:employee) { create(:employee, :contractor, company: company, pay_rate: 1_000, updated_at: Time.utc(2026, 8, 1)) }
      let(:item) do
        create(:payroll_item, pay_period: period, employee: employee, employment_type: "contractor", pay_rate: 1_000,
          hours_worked: 0, bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: 1_000, net_pay: 1_000,
          payment_delivery_method: "direct_deposit")
      end
      let!(:earlier) do
        earlier_period = create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 7, 20),
          start_date: Date.new(2026, 7, 18), end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 6))
        create(:payroll_item, pay_period: earlier_period, employee: employee, employment_type: "contractor", pay_rate: 1_000,
          hours_worked: 0, bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: 1_000, net_pay: 1_000,
          payment_delivery_method: "direct_deposit")
      end

      # The figures the stub's PDF had when every statement printed Hours.
      def with_hours_column_figures
        generator = PayStubGenerator.new(item.reload, employee_copy: true)
        allow(generator).to receive(:contractor_statement?).and_return(false)
        bytes = generator.generate
        expect(PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join).to include("Hours")
        EmployeeDocuments::PrintedFigures.digest(bytes)
      end

      def post_with_hours_column
        item
        run_at(cutoff)
        document = documents.sole
        expect(posted_text(document)).not_to include("Hours")
        older = with_hours_column_figures
        figures = EmployeeDocuments::PrintedFigures.digest(PayStubGenerator.new(item.reload, employee_copy: true).generate)
        expect(older.attributes).not_to eq(figures.attributes)
        expect(figures.older.attributes).to eq(older.attributes)
        EmployeeDocument.where(id: document.id).update_all(**older.attributes)
        document
      end

      it "revises it without Corrected or a notice when only the year to date changed" do
        original = post_with_hours_column
        earlier.update_columns(gross_pay: 1_100, net_pay: 1_100)
        item.update_columns(updated_at: cutoff + 1.minute)

        run_at(cutoff + 5.minutes)
        expect(original.reload).to be_replaced
        expect(posted_text(documents.last)).to include("Paid this year $2,100.00")
        expect(documents.last).to have_attributes(revision: 2, money_changed: false, correction_label?: false, ytd_changed: true)
        # The earlier paycheck's own stub did change, and gets its own notice; this one gets none.
        expect(EmployeeDocumentNotice.where(employee_document_id: documents.select(:id))).to be_empty
      end

      it "still marks it Corrected and sends a notice when the money changed" do
        post_with_hours_column
        item.update_columns(gross_pay: 1_200, net_pay: 1_200, updated_at: cutoff + 1.minute)

        run_at(cutoff + 5.minutes)
        expect(documents.last).to have_attributes(revision: 2, money_changed: true, correction_label?: true)
        expect(EmployeeDocumentNotice.where(employee_document_id: documents.select(:id)).map { |notice| [ notice.kind, notice.employee_document_id ] })
          .to eq([ [ "pay_stub_corrected", documents.last.id ] ])
      end
    end

    # Final review, item 2: a custom line whose label ends in a number ("Phase 1.00") prints that
    # number as one more cell; its Hours "—" still goes back just before the rate.
    context "with a flat-fee contractor's custom line whose label ends in a number" do
      let(:employee) { create(:employee, :contractor, company: company, pay_rate: 1_000, updated_at: Time.utc(2026, 8, 1)) }
      let(:item) do
        create(:payroll_item, pay_period: period, employee: employee, employment_type: "contractor", pay_rate: 1_000,
          hours_worked: 0, bonus: 0, reported_tips: 0, custom_earnings: [ { "label" => "Phase 1.00", "amount" => 50 } ],
          gross_pay: 1_050, net_pay: 1_050, payment_delivery_method: "direct_deposit")
      end

      def older_figures(bytes) = EmployeeDocuments::PrintedFigures.digest(bytes)

      it "gives the digest the five-column stub had" do
        item
        run_at(cutoff)
        document = documents.sole
        text = posted_text(document)
        expect(text).to include("Phase 1.00 — $50.00")
        expect(text).not_to include("Hours")
        generator = PayStubGenerator.new(item.reload, employee_copy: true)
        allow(generator).to receive(:contractor_statement?).and_return(false)
        five_column = generator.generate
        expect(PDF::Reader.new(StringIO.new(five_column)).pages.map(&:text).join("\n").gsub(/\s+/, " ")).to include("Phase 1.00 — — $50.00")
        figures = older_figures(PayStubGenerator.new(item.reload, employee_copy: true).generate)
        expect(figures.older.attributes).to eq(older_figures(five_column).attributes)
        # The digests main stores for this same stub, read by running this example on main.
        expect(figures.older.attributes).to eq(
          printed_figures_sha256: "b5cad9d9aaf46c859ed798df90f180de953e79b043fa56a6aacf2e7753a0f920",
          current_figures_sha256: "80e74588c406503342a79458153ab3297afd6d7d9bc5f5e5b7c648278a26fcb4")
      end
    end

    it "stores an hourly employee's printed figures exactly as before" do
      item
      run_at(cutoff)
      # The digests main stores for this stub; a change here re-posts every posted stub.
      expect(documents.sole).to have_attributes(
        printed_figures_sha256: "e1dff685080eb73b7b644ef0393b48328c18bfbbf924a4f02f97828788d6d908",
        current_figures_sha256: "081066e07d50a3489ba4fadcfdf5394bfb442c1e713e0beedf4ec5dc9b834a2f")
      expect(EmployeeDocuments::PrintedFigures.digest(PayStubGenerator.new(item.reload, employee_copy: true).generate).older).to be_nil
    end

    def record_legacy_fingerprint
      item.update_columns(additional_withholding: 0)
      run_at(cutoff)
      document = documents.sole
      generator = PayStubGenerator.new(item.reload, employee_copy: true)
      old_ytd = generator.send(:printed_ytd_facts, legacy: true).merge(taxes: [
        [ "Federal/Guam Income Tax", item.withholding_tax.to_d.round(2).to_s("F") ],
        [ "Social Security (6.2%)", item.social_security_tax.to_d.round(2).to_s("F") ],
        [ "Medicare (1.45%)", item.medicare_tax.to_d.round(2).to_s("F") ]
      ])
      digest = Digest::SHA256.hexdigest([ item.employee.legal_name, *generator.send(:employee_payroll_current_facts, legacy: true), old_ytd ].to_json)
      expect(digest).not_to eq(document.payroll_facts_sha256)
      EmployeeDocument.where(id: document.id).update_all(payroll_facts_sha256: digest)
      item.update_columns(updated_at: cutoff + 1.minute)
      document
    end

    it "keeps the frozen posted stub when the old fingerprint still matches" do
      original = record_legacy_fingerprint

      expect { run_at(cutoff + 5.minutes) }.not_to change { documents.count }
      expect(original.reload).to be_posted
      expect(original.revision).to eq(1)
    end

    it "revises a legacy posting when Guam income tax actually changes" do
      original = record_legacy_fingerprint
      item.update_columns(withholding_tax: item.withholding_tax + 1)

      expect { run_at(cutoff + 5.minutes) }.to change { documents.count }.by(1)
      expect(original.reload).to be_replaced
      expect(documents.last.revision).to eq(2)
    end

    it "revises a stub posted under an earlier fingerprint format once, then keeps it current" do
      item
      run_at(cutoff)
      EmployeeDocument.where(id: documents.sole.id).update_all(payroll_facts_sha256: Digest::SHA256.hexdigest("earlier format"))
      item.update_columns(updated_at: cutoff + 1.minute)

      expect { run_at(cutoff + 5.minutes) }.to change { documents.count }.by(1)
      expect(documents.last.payroll_facts_sha256).to eq(PayStubGenerator.new(item.reload, employee_copy: true).employee_payroll_facts_sha256)
      item.update_columns(updated_at: cutoff + 6.minutes)
      expect { run_at(cutoff + 10.minutes) }.not_to change { documents.count }
    end

    it "never downloads a stored PDF while posting or rechecking" do
      allow(storage).to receive(:download)
      earlier_period = create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 7, 20),
        start_date: Date.new(2026, 7, 18), end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 6))
      earlier = create(:payroll_item, pay_period: earlier_period, employee: employee, gross_pay: 1_000, net_pay: 800,
        payment_delivery_method: "direct_deposit")
      item
      run_at(cutoff)
      item.update_columns(updated_at: cutoff + 1.minute)
      run_at(cutoff + 5.minutes)
      earlier.update_columns(gross_pay: 1_100, net_pay: 880)
      item.update_columns(updated_at: cutoff + 6.minutes)
      run_at(cutoff + 10.minutes)
      EmployeeDocument.where(id: documents.last.id).update_all(payroll_facts_sha256: Digest::SHA256.hexdigest("earlier format"))
      item.update_columns(updated_at: cutoff + 11.minutes)
      run_at(cutoff + 15.minutes)

      expect(documents.reload.pluck(:revision)).to eq([ 1, 2, 3 ])
      expect(storage).not_to have_received(:download)
    end
  end

  def sql_statements
    count = 0
    counter = lambda do |*, payload|
      next if payload[:cached] || payload[:name].in?(%w[SCHEMA TRANSACTION])
      next if payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)

      count += 1
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end

  it "rechecks an unchanged stub in no more queries than before it checked printed YTD" do
    (1..6).each do |index|
      earlier_period = create(:pay_period, :committed, company: company, committed_at: Time.utc(2026, 1, 1),
        start_date: Date.new(2026, 1, 1) + (14 * index), end_date: Date.new(2026, 1, 13) + (14 * index),
        pay_date: Date.new(2026, 1, 16) + (14 * index))
      create(:payroll_item, pay_period: earlier_period, employee: employee, gross_pay: 1_200, net_pay: 960,
        payment_delivery_method: "direct_deposit")
    end
    item
    run_at(cutoff)
    item.update_columns(updated_at: cutoff + 1.minute)

    # Measured on the earlier fingerprint, which read only this check: 11.
    due = item.reload
    statements = travel_to(cutoff + 5.minutes) { sql_statements { EmployeeDocuments::PostPayStub.new(due).call } }
    expect(documents.sole.payroll_facts_checked_at).to eq(cutoff + 5.minutes)
    expect(statements).to be <= 11
  end

  it "leaves a reversed item withdrawn when there is no successor" do
    item
    run_at(cutoff)
    item.update_columns(payroll_reversed_at: cutoff + 1.minute, payroll_reversed_by_id: actor.id,
      payroll_reversal_reason: "Correct duplicate payroll")
    document = documents.first
    expect { run_at(cutoff + 5.minutes) }.to change { document.reload.status }.from("posted").to("withdrawn")
  end
end
