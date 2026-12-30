# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8b: the three revision paths, each
# through the real correction services (neither is changed by this slice).
# Every revision keeps the number, takes revision + 1, carries the "Revised"
# note, needs a new signature and supersedes the revision before it, which
# stays readable and held by the CP-1.8a retention lock. Synthetic data only.
RSpec.describe "Certified payroll report revisions (CP-1.8b)" do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:week) { Date.new(2026, 6, 7) }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:reports) { CertifiedPayroll::Reports }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  before { open_certified_switch!(company, admin) }

  def committed_week!(hours: 8)
    run = weekly_run!(company)
    certified_entries!(run, worker, admin, (1..4).map { |offset| [ (week + offset).iso8601, hours, project, j2.fetch(:carpenter) ] })
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
  end

  # Built, ready and signed, with the signed file under the key prefix CP-1.7 writes.
  def signed_report!
    report = reports.build!(project: project.reload, week_starting_on: week.iso8601, actor: admin)
    report = ready_report!(report, admin)
    official = designate_official!(company, admin)
    raw_signature!(report: report, official: official,
      pdf_storage_key: "certified_payroll/company_#{company.id}/signed_reports/2026/07/#{SecureRandom.uuid}.pdf")
    report.update!(status: "signed")
    report.reload
  end

  def revise!(report, kind: "correction", labels: nil, reason: "Corrected pay")
    reports.revise!(report: report.reload, reason: reason, kind: kind, labels: labels, actor: admin, expected_version: report.reload.version)
  end

  def all_work(report, index = 0) = report.calculation_snapshot.dig("workers", index, "all_work")
  def money(value) = format("%.2f", value)

  # One live revision per number; every earlier one superseded and still readable.
  def expect_one_live!(revision, original)
    expect(CertifiedPayrollReport.where(project_id: project.id, payroll_sequence_number: revision.payroll_sequence_number).live.pluck(:id))
      .to eq([ revision.id ])
    expect(original.reload).to have_attributes(status: "superseded", snapshot_sha256: original.snapshot_sha256)
    expect(revision).to have_attributes(payroll_sequence_number: original.payroll_sequence_number, revision_number: original.revision_number + 1,
      supersedes_report_id: original.id, status: "draft")
    expect(revision.signature).to be_nil
  end

  describe "path 1: void and replace" do
    it "rebuilds from the replacement paycheck once its correction run is committed" do
      run = committed_week!
      original = signed_report!
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Hours were short",
        acknowledge_later_runs: true)
      expect(reports.correction_notice(original.reload)).to eq("A payroll on this report was voided. " \
        "Build a pay correction revision once the corrected pay is committed.")
      expect(reports.weeks(project.reload).first).to have_attributes(state: "reported", message: /was voided/)

      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo")
      expect { revise!(original) }.to raise_error(CertifiedPayroll::ReportBuilder::NotReady, /Commit the .* payroll first/)
      CertifiedPayrollTimeEntry.where(pay_period: replacement, employee: worker).order(:work_date).first.update!(hours_worked: 10)
      certified_calculate!(replacement, worker)
      certified_commit!(replacement, admin)
      item = PayrollItem.find_by!(pay_period: replacement, employee: worker)

      revision = revise!(original)
      expect_one_live!(revision, original)
      expect(revision.revision_reason).to eq("Corrected pay")
      expect(revision.source_pay_period_ids).to eq([ replacement.id ])
      expect(revision.calculation_snapshot.dig("sources", "payroll_item_ids")).to eq([ item.id ])
      expect(all_work(revision)).to include("gross" => money(item.gross_pay), "net" => money(item.net_pay))
      expect(all_work(revision).dig("deductions", "total")).to eq(money(item.total_deductions))
      expect(revision.calculation_snapshot["totals"]).to include("st_hours" => "34.0000")
      expect(revision.calculation_snapshot["notes"]).to eq([ "Revised report: revision 1 of payroll #1 replaces revision 0, with corrected pay." ])
      expect(revision.calculation_snapshot.dig("revision", "replaces_money_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "money_sha256"))
      expect(reports.correction_notice(revision)).to be_nil
      expect(reports.freshness(revision)).to eq(stale: false)
      audit = AuditLog.where(action: "certified_payroll_report#revise").last
      expect(audit.metadata).to include("kind" => "correction", "removed_payroll_item_ids" => original.calculation_snapshot.dig("sources", "payroll_item_ids"),
        "added_payroll_item_ids" => [ item.id ])
    end
  end

  describe "path 2: supplemental corrective paycheck" do
    it "restates All Work as the original plus every active supplemental, and the retention lock holds the superseded revision" do
      project.update!(prime_contract_completed_on: Date.new(2026, 6, 30))
      run = committed_week!
      original_item = PayrollItem.find_by!(pay_period: run, employee: worker)
      original = signed_report!
      signature = original.signature
      expect(all_work(original)["gross"]).to eq(money(original_item.gross_pay))

      supplemental, = IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
      correction = supplemental.payroll_items.sole
      expect(reports.correction_notice(original.reload)).to match(/has a supplemental correction the report doesn't show/)
      # A label revision can't hide a pay change.
      expect { revise!(original, kind: "non_money", reason: "Labels") }.to raise_error(CertifiedPayroll::Setup::Conflict, /Amounts or the paychecks behind this report changed/)

      revision = revise!(original)
      expect_one_live!(revision, original)
      corrected = all_work(revision)
      expect(corrected).to include("gross" => money(original_item.gross_pay + correction.gross_pay),
        "net" => money(original_item.net_pay + correction.net_pay))
      expect(corrected.dig("deductions", "total")).to eq(money(original_item.total_deductions + correction.total_deductions))
      expect(corrected.dig("deductions", "other").sum { |row| BigDecimal(row["amount"]) } +
        %w[withholding_tax social_security_tax medicare_tax].sum { |key| BigDecimal(corrected.dig("deductions", key)) })
        .to eq(BigDecimal(corrected.dig("deductions", "total")))
      expect(corrected["corrections"]).to eq([ { "payroll_item_id" => correction.id, "corrects_payroll_item_id" => original_item.id,
        "pay_date" => "2026-06-26", "gross" => money(correction.gross_pay), "total_deductions" => money(correction.total_deductions),
        "net" => money(correction.net_pay) } ])
      # Rows come from the frozen lines, which a supplemental never changes.
      expect(revision.calculation_snapshot["rows"]).to eq(original.calculation_snapshot["rows"])
      expect(revision.calculation_snapshot.dig("sources", "correction_payroll_item_ids")).to eq([ correction.id ])
      expect(revision.source_pay_period_ids).to eq([ run.id, supplemental.id ].sort)
      expect(reports.correction_notice(revision)).to be_nil

      # CP-1.8a: the revision's pay date is the supplemental's, so the superseded revision's signature is held to it,
      # with its report and its stored file.
      expect(revision.reload.retention_locked_until).to eq(Date.new(2032, 6, 26))
      expect(original.reload.retention_locked_until).to eq(Date.new(2032, 6, 19))
      expect(ApplicationRecord.connection.select_value("SELECT certified_payroll_report_chain_until(#{original.id}, #{company.id})").to_s)
        .to eq("2032-06-26")
      expect { ApplicationRecord.transaction(requires_new: true) { signature.delete } }
        .to raise_error(ActiveRecord::StatementInvalid, /kept until 2032-06-26/)
      expect { ApplicationRecord.transaction(requires_new: true) { CertifiedPayrollReport.where(id: original.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /certified_retention_locked/)
      expect(CertifiedPayroll::RetentionHold.held?(signature.pdf_storage_key)).to be(true)
    end
  end

  describe "path 3: labels and the statement" do
    it "corrects labels with amounts unchanged, keeps them on rebuild and on a later pay correction, and refuses anything else" do
      run = committed_week!
      original = signed_report!
      reference = original.calculation_snapshot.fetch("wd_references").first
      carpenter = j2.fetch(:carpenter)
      worker_id = CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: worker.id)
      someone_else = create(:employee, company: company, first_name: "Sample", last_name: "Other")
      labels = {
        "classifications" => [ { "classification_id" => carpenter.id, "code" => "CARP-F", "name" => "Carpenter (Form Work)" } ],
        "wd_modifications" => [ reference.merge("corrected_modification_number" => "2") ],
        "worker_identifiers" => [ { "employee_id" => worker.id, "worker_identifier" => worker_id.downcase } ]
      }

      { { "classifications" => [ { "classification_id" => carpenter.id, "gross" => "1" } ] } => /gross isn't a label/,
        { "amounts" => [] } => /amounts isn't a label/,
        { "worker_identifiers" => [ { "employee_id" => worker.id, "worker_identifier" => "123-45-6789" } ] } => /full SSN never goes/,
        # Another worker's valid ID, or last four digits that aren't this worker's.
        { "worker_identifiers" => [ { "employee_id" => worker.id,
          "worker_identifier" => CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: someone_else.id) } ] } => /isn't this worker's/,
        { "worker_identifiers" => [ { "employee_id" => worker.id, "worker_identifier" => "XXX-XX-#{worker.ssn_last_four == '0042' ? '0043' : '0042'}" } ] } =>
          /isn't this worker's/,
        { "classifications" => [ { "classification_id" => j2.fetch(:laborer).id, "code" => "X" } ] } => /isn't on this report/ }.each do |bad, error|
        expect { revise!(original, kind: "non_money", labels: bad, reason: "Labels") }.to raise_error(CertifiedPayroll::Setup::Invalid, error)
      end
      expect { revise!(original, kind: "correction", labels: labels) }.to raise_error(CertifiedPayroll::Setup::Invalid, /not a pay correction/)
      expect(original.reload.status).to eq("signed")

      revision = revise!(original, kind: "non_money", labels: labels, reason: "Wrong classification label and WD modification")
      expect_one_live!(revision, original)
      snapshot = revision.calculation_snapshot
      expect(snapshot.dig("tie_out", "money_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "money_sha256"))
      expect(snapshot.dig("tie_out", "lines_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "lines_sha256"))
      expect(snapshot["rows"].map { |row| row.values_at("classification_code", "classification_name") }).to eq([ [ "CARP-F", "Carpenter (Form Work)" ] ])
      expect(snapshot["wd_references"]).to eq([ reference.merge("modification_number" => "2") ])
      expect(revision.wd_references_snapshot).to eq([ reference.merge("modification_number" => "2") ])
      expect(snapshot.dig("rows", 0, "wd_references")).to eq([ reference.merge("modification_number" => "2") ])
      expect(snapshot.dig("workers", 0, "worker_identifier")).to eq(worker_id)
      expect(snapshot["notes"]).to eq([ "Revised report: revision 1 of payroll #1 replaces revision 0. Labels or the statement were corrected; amounts are unchanged." ])
      expect(reports.revision_kind(revision)).to eq("non_money")

      # A rebuild gives the same labels and the same digest; the revision is signed like any other.
      expect(reports.rebuild!(report: revision, actor: admin).snapshot_sha256).to eq(revision.snapshot_sha256)
      expect(reports.freshness(revision.reload)).to eq(stale: false)
      ready_report!(revision, admin)
      raw_signature!(report: revision.reload, official: CertifiedPayrollCertifyingOfficial.active.find_by!(company: company, user: admin))
      revision.update!(status: "signed")

      # A second label edit names the WD as shown ("2") and sets it back to the lines' number, which drops that correction.
      shown = reference.merge("modification_number" => "2", "corrected_modification_number" => reference["modification_number"])
      second = revise!(revision, kind: "non_money", labels: { "wd_modifications" => [ shown ] }, reason: "WD number was right")
      expect(second.calculation_snapshot["wd_references"]).to eq([ reference ])
      expect(second.calculation_snapshot.dig("rows", 0, "classification_code")).to eq("CARP-F")
      ready_report!(second, admin)
      raw_signature!(report: second.reload, official: CertifiedPayrollCertifyingOfficial.active.find_by!(company: company, user: admin))
      second.update!(status: "signed")

      # A later pay correction keeps the label corrections.
      IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
      third = revise!(second)
      expect(third).to have_attributes(revision_number: 3)
      expect(third.calculation_snapshot.dig("rows", 0, "classification_code")).to eq("CARP-F")
      expect(third.calculation_snapshot.dig("workers", 0, "worker_identifier")).to eq(worker_id)
      expect(CertifiedPayrollReport.where(project_id: project.id).in_number_order.pluck(:revision_number, :status))
        .to eq([ [ 0, "superseded" ], [ 1, "superseded" ], [ 2, "superseded" ], [ 3, "draft" ] ])
    end

    it "takes a statement revision with no label change, and switches a draft's kind only as reviewed, in both directions" do
      run = committed_week!
      original = signed_report!
      revision = revise!(original, kind: "non_money", reason: "Box 5 was answered wrong")
      expect(revision.calculation_snapshot.dig("revision", "labels")).to eq(CertifiedPayroll::RevisionLabels.empty)
      expect(reports.pending_conversion_sha256(revision)).to be_nil

      # p2.33: issued after the run's commit, so its void can tell the order.
      travel_to(Time.current + 1.minute)
      supplemental, = IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
      expect(reports.freshness(revision.reload)).to eq(stale: true)
      expect { reports.mark_ready!(report: revision, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Rebuild it/)
      expect { reports.rebuild!(report: revision, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Rebuild it as a pay correction/)
      digest = reports.pending_conversion_sha256(revision)
      convert = ->(target, kind, version: target.reload.version, conversion: digest) do
        reports.rebuild!(report: target, actor: admin, convert_to: kind, expected_version: version, expected_conversion_sha256: conversion)
      end
      expect { reports.rebuild!(report: revision, actor: admin, convert_to: "correction") }.to raise_error(CertifiedPayroll::Setup::Invalid, /Reload/)
      expect { convert.call(revision, "correction", version: "stale") }.to raise_error(CertifiedPayroll::Setup::Conflict, /changed since you opened it/)
      expect { convert.call(revision, "correction", conversion: "0" * 64) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Payroll for this week changed/)
      expect { convert.call(revision, "non_money") }.to raise_error(CertifiedPayroll::Setup::Conflict, /already a label or statement revision/)

      rebuilt = convert.call(revision, "correction")
      expect(reports.revision_kind(rebuilt)).to eq("correction")
      expect(rebuilt.calculation_snapshot["notes"]).to eq([ "Revised report: revision 1 of payroll #1 replaces revision 0, with corrected pay." ])
      expect(all_work(rebuilt)["corrections"].size).to eq(1)
      expect(AuditLog.where(action: "certified_payroll_report#rebuild").last.metadata).to include("converted_to" => "correction")
      expect { convert.call(rebuilt, "correction") }.to raise_error(CertifiedPayroll::Setup::Conflict, /already a pay correction/)

      # The supplemental is voided on its own run, so the pay is back to revision 0's: it can't stay a pay correction.
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: supplemental.reload, actor: admin, reason: "Bonus was paid twice",
        acknowledge_later_runs: true)
      expect { reports.rebuild!(report: rebuilt.reload, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /back to the revision it replaces/)
      back = reports.pending_conversion_sha256(rebuilt.reload)
      expect(back).to eq(reports.conversion_sha256(original.calculation_snapshot, company.id))
      relabelled = convert.call(rebuilt, "non_money", conversion: back)
      expect(reports.revision_kind(relabelled)).to eq("non_money")
      expect(relabelled.calculation_snapshot.dig("tie_out", "money_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "money_sha256"))
    end

    it "offers no kind conversion for a pay correction draft that a second supplemental made stale" do
      run = committed_week!
      original = signed_report!
      issue = ->(bonus) do
        IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: bonus },
          pay_date: Date.new(2026, 6, 26), reason: "Bonus #{bonus}", actor: admin)
      end
      issue.call(25)
      revision = revise!(original)
      issue.call(40)
      expect(reports.freshness(revision.reload)).to eq(stale: true)
      expect(reports.pending_conversion_sha256(revision)).to be_nil
      expect(reports.detail_state(revision)).to eq(stale: true, conversion_sha256: nil)
      # It just rebuilds as the pay correction it is.
      expect(all_work(reports.rebuild!(report: revision, actor: admin).reload)["corrections"].size).to eq(2)
    end

    # Fail closed: a snapshot whose record can't be recomputed is refused, never compared as a mismatch (which
    # would let a pay correction through).
    it "refuses a revision when the frozen lines a report names can't be found, superseding nothing" do
      run = committed_week!
      report = reports.build!(project: project.reload, week_starting_on: week.iso8601, actor: admin)
      broken = report.calculation_snapshot.deep_dup
      broken["sources"]["line_ids"] += [ 0 ]
      report.update_column(:calculation_snapshot, broken)
      original = ready_report!(report.reload, admin)
      raw_signature!(report: original, official: designate_official!(company, admin),
        pdf_storage_key: "certified_payroll/company_#{company.id}/signed_reports/2026/07/#{SecureRandom.uuid}.pdf")
      original.update!(status: "signed")
      IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)

      expect { revise!(original) }.to raise_error(CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Reports::LINES_MISSING)
      expect { revise!(original, kind: "non_money", reason: "Labels") }
        .to raise_error(CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Reports::LINES_MISSING)
      expect(original.reload.status).to eq("signed")
      expect(CertifiedPayrollReport.where(project_id: project.id).count).to eq(1)
    end

    it "refuses to rebuild or convert a revision draft whose replaced revision doesn't match the one it supersedes" do
      run = committed_week!
      original = signed_report!
      revision = revise!(original, kind: "non_money", reason: "Box 5 was answered wrong")
      IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
      expect(reports.pending_conversion_sha256(revision.reload)).to be_present

      other = revision.calculation_snapshot.deep_dup
      other["revision"]["replaces_report_id"] = revision.id
      revision.update_column(:calculation_snapshot, other)
      before = revision.reload.snapshot_sha256
      expect { reports.rebuild!(report: revision, actor: admin) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Reports::REPLACED_MISSING)
      expect(reports.pending_conversion_sha256(revision)).to be_nil
      expect(revision.reload).to have_attributes(snapshot_sha256: before, status: "draft")
    end

    # A report signed before the money digest last changed keeps the digest the older formula stored. Revisions
    # recompute both sides with the current formula, so the stored value can't decide either kind.
    it "compares money by recomputing it, not by the digest a report signed under an older formula stored" do
      committed_week!
      report = reports.build!(project: project.reload, week_starting_on: week.iso8601, actor: admin)
      older = report.calculation_snapshot.deep_dup
      older["tie_out"]["money_sha256"] = CertifiedPayroll::ReportBuilder.digest(
        "rows" => older["rows"].map { |row| row.slice(*%w[employee_id st_hours ot_hours basic_rate ot_rate fringe_credit_total
                                                         cash_in_lieu_total project_gross daily]) },
        "workers" => older["workers"].map { |worker| worker.slice("employee_id", "all_work") }
      )
      # A draft's snapshot can still change (the guard freezes it once signed); snapshot_sha256 is left as built.
      report.update_column(:calculation_snapshot, older)
      original = ready_report!(report.reload, admin)
      raw_signature!(report: original, official: designate_official!(company, admin),
        pdf_storage_key: "certified_payroll/company_#{company.id}/signed_reports/2026/07/#{SecureRandom.uuid}.pdf")
      original.update!(status: "signed")
      expect(original.reload.calculation_snapshot.dig("tie_out", "money_sha256")).to eq(older.dig("tie_out", "money_sha256"))
      expect(reports.money_sha256(original.calculation_snapshot)).not_to eq(older.dig("tie_out", "money_sha256"))

      expect { revise!(original) }.to raise_error(CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Reports::AMOUNTS_UNCHANGED)
      revision = revise!(original, kind: "non_money", reason: "Box 5 was answered wrong")
      expect(reports.revision_kind(revision)).to eq("non_money")
      expect(revision.calculation_snapshot.dig("revision", "replaces_money_sha256")).to eq(reports.money_sha256(original.calculation_snapshot))
    end

    it "compares a fresh build with a report read back from jsonb, whose keys come back in another order" do
      committed_week!
      original = signed_report!
      stored = CertifiedPayrollReport.find(original.id).calculation_snapshot
      fresh = CertifiedPayroll::ReportBuilder.new(project: project.reload, week_starting_on: week).build!.snapshot
      expect(stored["rows"].first.keys).not_to eq(fresh["rows"].first.keys)
      expect(reports.money_sha256(stored)).to eq(reports.money_sha256(fresh))
      expect(reports.money_sha256(stored)).to eq(stored.dig("tie_out", "money_sha256"))
      expect(reports.record_sha256(stored, company.id)).to eq(reports.record_sha256(fresh, company.id))

      revision = revise!(CertifiedPayrollReport.find(original.id), kind: "non_money", reason: "Box 5 was answered wrong")
      expect(revision).to have_attributes(revision_number: 1)
    end

    # The rule: a non-money revision needs the same money and the same record (runs, paychecks, supplementals, frozen
    # lines). Supplementals that net to zero leave the money as it was but add paychecks, so they are a pay correction.
    it "takes supplementals that net to zero as a pay correction, never a label revision" do
      run = committed_week!
      original = signed_report!
      [ 100, 0 ].each do |bonus|
        IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: bonus },
          pay_date: Date.new(2026, 6, 26), reason: "Bonus #{bonus.zero? ? 'taken back' : 'added'}", actor: admin)
      end
      corrections = PayrollItem.where(employee: worker).where.not(correction_for_payroll_item_id: nil)
      expect(corrections.pluck(:gross_pay).sum).to eq(0)
      expect { revise!(original, kind: "non_money", reason: "Both bonuses on the form") }
        .to raise_error(CertifiedPayroll::Setup::Conflict, /Amounts or the paychecks behind this report changed/)
      revision = revise!(original, reason: "Both bonuses on the form")
      expect(reports.revision_kind(revision)).to eq("correction")
      expect(all_work(revision)["corrections"].size).to eq(2)
      expect(revision.calculation_snapshot.dig("tie_out", "money_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "money_sha256"))
      expect(reports.record_sha256(revision.calculation_snapshot, company.id)).not_to eq(reports.record_sha256(original.calculation_snapshot, company.id))
    end

    it "takes a void and replace with the same amounts as a pay correction, never a label revision" do
      run = committed_week!
      original = signed_report!
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Wrong pay date",
        acknowledge_later_runs: true)
      replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo")
      certified_calculate!(replacement, worker)
      certified_commit!(replacement, admin)

      expect { revise!(original, kind: "non_money", reason: "Same hours") }
        .to raise_error(CertifiedPayroll::Setup::Conflict, /Amounts or the paychecks behind this report changed/)
      revision = revise!(original, reason: "Reissued on the right pay date")
      expect(revision.source_pay_period_ids).to eq([ replacement.id ])
      expect(revision.calculation_snapshot.dig("tie_out", "money_sha256")).to eq(original.calculation_snapshot.dig("tie_out", "money_sha256"))
      expect(revision.calculation_snapshot.dig("revision", "replaces_record_sha256"))
        .to eq(reports.record_sha256(original.calculation_snapshot, company.id))
      expect(AuditLog.where(action: "certified_payroll_report#revise").last.metadata)
        .to include("before_record_sha256" => reports.record_sha256(original.calculation_snapshot, company.id),
          "after_record_sha256" => reports.record_sha256(revision.calculation_snapshot, company.id))
    end

    # The frozen lines can't change after commit, so a figure that moves only on the report is simulated on read.
    { st_basic_amount: ->(value) { value + BigDecimal("0.01") }, ot_premium_amount: ->(value) { value + BigDecimal("0.01") },
      is_apprentice: ->(_value) { true }, apprentice_level: ->(_value) { "Level 1" } }.each do |field, change|
      it "refuses a label revision when #{field} moves" do
        committed_week!
        original = signed_report!
        allow_any_instance_of(PayrollItemCertifiedLine).to receive(field).and_wrap_original { |method, *args| change.call(method.call(*args)) }
        expect { revise!(original, kind: "non_money", reason: "Labels") }
          .to raise_error(CertifiedPayroll::Setup::Conflict, /Amounts or the paychecks behind this report changed/)
      end
    end
  end
end
