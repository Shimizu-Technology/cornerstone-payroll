# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2c::BatchService do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, ein: "66-1234567") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes") }
  let(:service) { described_class.new(actor: admin) }
  let!(:submitter) do
    FilingSubmitter.create!(
      organization: company.organization,
      ein: "66-7654321",
      name: "Pacific Practice",
      address_line1: "200 Chalan Santo Papa",
      city: "Hagatna",
      state: "GU",
      zip: "96910",
      contact_name: "Filing Contact",
      contact_phone: "6715551234",
      contact_email: "filing@example.com",
      bso_user_id: "ABCDEFGH"
    )
  end

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  before { ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: nil) }

  def new_batch(agencies: %w[ssa drt], **attrs)
    service.create!(company: company, attributes: {
      tax_year: 2025, target_agencies: agencies, reason_summary: "Box 3 understated",
      ssa_external_original_reference: (w2c_external_reference if agencies.include?("ssa")),
      drt_external_original_reference: (w2c_external_reference.except("efile_required_for_original") if agencies.include?("drt"))
    }.compact.merge(attrs))
  end

  def add_item(batch, before: w2c_values, after: w2c_values("social_security_wages" => "51000.00"), before_ssn: "123-45-6789", **attrs)
    service.upsert_item!(batch: batch, attributes: {
      employee_id: employee.id, before_ssn: before_ssn, before_values: before, after_values: after, lock_version: batch.reload.lock_version
    }.merge(attrs))
  end

  def confirm_ssa(batch)
    service.confirm_ssa_complete!(batch: batch, attributes: { verified_on: "2026-12-09", reference_or_note: "BSO status SSA Complete", lock_version: batch.reload.lock_version })
  end

  def attest(batch, ssa: true, drt: true)
    service.attest_shared_baseline!(batch: batch, attributes: {
      ssa_baseline_verified: ssa, drt_baseline_verified: drt, verified_on: "2026-12-09",
      reference_or_note: "Compared the SSA BSO copy and the GuamTax copy of the originals", lock_version: batch.reload.lock_version
    })
  end

  def walk_to_ready(batch)
    attest(batch) if batch.combined?
    service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    service.review!(batch: batch, lock_version: batch.reload.lock_version)
    confirm_ssa(batch) if batch.targets?("ssa")
    service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version)
  end

  it "walks draft -> reviewed -> ready_to_file with a frozen fingerprint and audit trail without SSNs" do
    batch = new_batch
    add_item(batch)
    expect { service.review!(batch: batch, lock_version: batch.reload.lock_version) }.to raise_error(described_class::ValidationError, /Verify the Previously Reported/)

    ready = walk_to_ready(batch)
    expect(ready).to have_attributes(status: "ready_to_file", reviewed_by_id: admin.id)
    expect(ready.inputs_fingerprint).to eq(ready.compute_inputs_fingerprint)
    # Amendment filing submission opens in p1.05; the seam stays closed.
    expect(W2cCorrectionBatch.ready_for_filing_amendment?(ready, filing_type: "w2_gu_w3_ss", tax_year: 2025, quarter: nil, agency: "ssa", amendment_track: "")).to be(false)

    logs = AuditLog.where(record_type: "w2c_correction_batches", record_id: batch.id)
    expect(logs.pluck(:action)).to include("w2c_correction_batches#create", "w2c_correction_batches#add_item", "w2c_correction_batches#mark_ready")
    expect(logs.map { |log| log.metadata.to_json }.join).not_to include("123456789", "123-45-6789")

    expect { add_item(ready) }.to raise_error(described_class::ValidationError, /read-only/)
  end

  it "requires optimistic lock_version and resets baseline verification when items change" do
    batch = new_batch
    add_item(batch)
    attest(batch)
    verified = service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    expect(verified.baseline_verified_at).to be_present
    expect { service.update!(batch: batch, attributes: { reason_summary: "x", lock_version: 0 }) }.to raise_error(ActiveRecord::StaleObjectError)
    expect { service.update!(batch: batch, attributes: { reason_summary: "x" }) }.to raise_error(described_class::ValidationError, /lock_version/)

    add_item(batch, after: w2c_values("social_security_wages" => "52000.00"))
    expect(batch.reload.baseline_verified_at).to be_nil
    expect(batch.shared_baseline_attestation).to eq({})
  end

  it "requires explicit SSA Complete before ready and refuses it for rejected or still-submitted in-app originals" do
    rejected = w2c_original_record(company, agency: "ssa", status: "rejected")
    batch = new_batch(agencies: %w[ssa], ssa_external_original_reference: nil, ssa_original_filing_record_id: rejected.id)
    add_item(batch)
    service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    service.review!(batch: batch, lock_version: batch.reload.lock_version)
    expect { confirm_ssa(batch) }.to raise_error(described_class::ValidationError, /rejected/)
    expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }.to raise_error(described_class::ValidationError, /SSA Complete/)

    with_errors = w2c_original_record(company, agency: "legacy", status: "accepted_with_errors")
    other = new_batch(agencies: %w[ssa], ssa_external_original_reference: nil, ssa_original_filing_record_id: with_errors.id)
    add_item(other)
    service.verify_baseline!(batch: other, lock_version: other.reload.lock_version)
    service.review!(batch: other, lock_version: other.reload.lock_version)
    expect { service.mark_ready!(batch: other, lock_version: other.reload.lock_version) }.to raise_error(described_class::ValidationError, /Confirm the SSA original/)
    expect { service.confirm_ssa_complete!(batch: other, attributes: { verified_on: "2026-12-11", reference_or_note: "x", lock_version: other.reload.lock_version }) }
      .to raise_error(described_class::ValidationError, /future/)
    confirm_ssa(other)
    expect(service.mark_ready!(batch: other, lock_version: other.reload.lock_version).status).to eq("ready_to_file")
  end

  it "requires complete external original references before review" do
    batch = new_batch(ssa_external_original_reference: w2c_external_reference("confirmation_number" => "", "efile_required_for_original" => nil))
    add_item(batch)
    attest(batch)
    service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    expect { service.review!(batch: batch, lock_version: batch.reload.lock_version) }
      .to raise_error(described_class::ValidationError, /confirmation number.*e-filing was required/)
    expect { new_batch(drt_external_original_reference: w2c_external_reference("original_filed_on" => "2026-12-11")) }
      .to raise_error(ActiveRecord::RecordInvalid, /future/)
  end

  describe "cumulative baselines" do
    let(:prior_before) { w2c_values }
    let(:prior_after) { w2c_values("social_security_wages" => "50500.00") }

    it "suggests nothing from live payroll and rechecks Previously Reported against newer accepted batches (409)" do
      batch = new_batch(agencies: %w[ssa])
      add_item(batch, before: prior_before)
      service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
      service.review!(batch: batch, lock_version: batch.reload.lock_version)
      confirm_ssa(batch)

      original = w2c_original_record(company, agency: "ssa")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })

      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::Conflict, /Box 3 Social security wages/)
    end

    it "carries untouched fields forward across accepted batches and ignores unaccepted ones" do
      original = w2c_original_record(company, agency: "ssa")
      first_amendment = w2c_amendment_record(company, parent: original)
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => first_amendment })
      w2c_filed_batch!(company, employee: employee, before: prior_after, after: prior_after.merge("medicare_wages_tips" => "50700.00"),
        before_ssn: "123456789", after_ssn: "123456780", agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: first_amendment) })
      w2c_filed_batch!(company, employee: employee, before: prior_after, after: prior_after.merge("social_security_tips" => "99.00"),
        before_ssn: "123456789", agencies: %w[ssa], filing_records: {})

      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "ssa", employee_id: employee.id)
      expect(result.values).to include("social_security_wages" => "50500.00", "medicare_wages_tips" => "50700.00", "social_security_tips" => "0.00")
      expect(result.ssn_digits).to eq("123456780")
      expect(result.source_batch_ids.size).to eq(2)
      expect(W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "drt", employee_id: employee.id)).to be_nil

      batch = new_batch(agencies: %w[ssa])
      add_item(batch, use_cumulative_baseline: "ssa", before_values: nil, before_ssn: nil, after: result.values.merge("social_security_wages" => "51000.00"),
        expected_baseline_fingerprint: result.fingerprint)
      item = batch.reload.items.first
      expect(item.canonical_before).to eq(result.values)
      expect(item.before_ssn_masked).to eq("XXX-XX-6780")
      expect(walk_to_ready(batch).status).to eq("ready_to_file")
    end

    it "applies verified outside / agency-examination adjustments with proof" do
      original = w2c_original_record(company, agency: "drt")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: original) })

      batch = new_batch(agencies: %w[drt])
      expect do
        service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
          values: { "guam_income_tax_withheld" => "4200.00" }, reason: "DRT exam", proof_reference: "", verified_on: "2026-11-01", lock_version: batch.reload.lock_version })
      end.to raise_error(described_class::ValidationError, /proof/)
      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "guam_income_tax_withheld" => "4200.00" }, reason: "DRT exam", proof_reference: "DRT letter 2026-77", verified_on: "2026-11-01",
        lock_version: batch.reload.lock_version })

      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: batch.id).resolve(agency: "drt", employee_id: employee.id)
      expect(result.values).to include("social_security_wages" => "50500.00", "guam_income_tax_withheld" => "4200.00")
      expect(result.adjustment_count).to eq(1)
    end

    it "refuses a combined SSA + DRT batch when shared federal baselines diverge" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      drt_original = w2c_original_record(company, agency: "drt")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_before.merge("guam_income_tax_withheld" => "4100.00"),
        before_ssn: "123456789", agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: drt_original) })

      combined = new_batch
      add_item(combined, before: prior_after, after: prior_after.merge("medicare_wages_tips" => "50600.00"))
      attest(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Box 3 Social security wages.*separate SSA-only and Guam DRT-only batches/)
    end

    it "refuses a combined batch when SSA accepted a name, SSN, and Box 3 change and Guam DRT has no W-2c history" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      ssa_after = prior_before.merge("last_name" => "Reyes-Cruz", "social_security_wages" => "50500.00")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: ssa_after, before_ssn: "123456789", after_ssn: "123456780",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })

      combined = new_batch
      add_item(combined, before: ssa_after, before_ssn: "123456780", after: ssa_after.merge("medicare_wages_tips" => "50600.00"))
      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      # Guam DRT still holds the original values; SSA's are never substituted for it.
      expect(resolver.divergent_shared_fields(item: item)).to eq(%w[ssn last_name social_security_wages])
      expect(resolver.resolve(agency: "drt", employee_id: employee.id)).to be_nil

      attest(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /SSN, Last name, Box 3 Social security wages.*separate SSA-only and Guam DRT-only/)

      ssa_only = new_batch(agencies: %w[ssa])
      add_item(ssa_only, before: ssa_after, before_ssn: "123456780", after: ssa_after.merge("medicare_wages_tips" => "50600.00"))
      expect(service.verify_baseline!(batch: ssa_only, lock_version: ssa_only.reload.lock_version).baseline_verified_at).to be_present
    end

    it "requires independent SSA and Guam DRT confirmation before verify, review, and ready on a first combined correction" do
      combined = new_batch
      add_item(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /No accepted W-2c history confirms.*Ana Reyes/)
      expect { attest(combined, drt: false) }.to raise_error(described_class::ValidationError, /both the SSA original and the Guam DRT original/)
      expect do
        service.attest_shared_baseline!(batch: combined, attributes: { ssa_baseline_verified: true, drt_baseline_verified: true, verified_on: "2026-12-09",
          reference_or_note: "Checked 123-45-6789", lock_version: combined.reload.lock_version })
      end.to raise_error(described_class::ValidationError) { |error| expect(error.message).not_to include("6789") }

      attest(combined)
      expect(combined.reload.shared_baseline_attestation).to include("ssa_baseline_verified" => true, "drt_baseline_verified" => true, "verified_by_id" => admin.id)
      service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version)
      service.review!(batch: combined, lock_version: combined.reload.lock_version)
      confirm_ssa(combined)

      combined.reload.update_column(:shared_baseline_attestation, {})
      expect { service.mark_ready!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /confirm them/)

      ssa_only = new_batch(agencies: %w[ssa])
      add_item(ssa_only)
      expect { attest(ssa_only) }.to raise_error(described_class::ValidationError, /Only combined/)
      expect(walk_to_ready(ssa_only).status).to eq("ready_to_file")
    end

    it "returns a split-guidance conflict when a newer single-agency acceptance diverges a reviewed combined batch" do
      combined = new_batch
      add_item(combined, before: prior_before)
      attest(combined)
      service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version)
      service.review!(batch: combined, lock_version: combined.reload.lock_version)
      confirm_ssa(combined)

      ssa_original = w2c_original_record(company, agency: "ssa")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })

      expect { service.mark_ready!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::CombinedBaselineDiverged, /Since this batch was reviewed.*Box 3 Social security wages.*separate SSA-only and Guam DRT-only/) { |error|
          expect(error).to be_a(described_class::Conflict)
          expect(error.code).to eq("combined_baseline_diverged")
        }
      expect(combined.reload.status).to eq("reviewed")
    end

    it "checks Previously Reported against a verified outside Guam DRT adjustment before any W-2c exists" do
      batch = new_batch(agencies: %w[drt])
      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "outside_correction",
        values: { "guam_income_tax_withheld" => "4200.00" }, reason: "Prior provider filed a W-2cGU", proof_reference: "GuamTax receipt 77",
        verified_on: "2026-11-01", lock_version: batch.reload.lock_version })
      add_item(batch, before: w2c_values, after: w2c_values("social_security_wages" => "51000.00"))

      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: batch.id)
      item = batch.reload.items.first
      expect(resolver.resolve(agency: "drt", employee_id: employee.id)).to be_nil
      expect(resolver.mismatches(item: item, agency: "drt")).to eq(%w[guam_income_tax_withheld])
      expect { service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::Conflict, /Box 2 Guam income tax withheld/)

      add_item(batch, before: w2c_values("guam_income_tax_withheld" => "4200.00"),
        after: w2c_values("guam_income_tax_withheld" => "4200.00", "social_security_wages" => "51000.00"))
      expect(service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version).baseline_verified_at).to be_present
    end

    it "replays adjustments and accepted W-2c batches in agency-effective order" do
      adjustments = new_batch(agencies: %w[ssa])
      service.add_baseline_adjustment!(batch: adjustments, attributes: { agency: "ssa", employee_id: employee.id, source: "agency_examination",
        values: { "social_security_wages" => "51000.00" }, reason: "SSA letter", proof_reference: "SSA notice 2026-03",
        verified_on: "2026-11-20", effective_on: "2026-03-01", lock_version: adjustments.reload.lock_version })

      original = w2c_original_record(company, agency: "ssa")
      w2c_filed_batch!(company, employee: employee, before: w2c_values("social_security_wages" => "51000.00"),
        after: w2c_values("social_security_wages" => "52000.00"), before_ssn: "123456789", agencies: %w[ssa],
        filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })

      resolver = -> { W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025) }
      # The March adjustment predates the June acceptance, so the newer $52,000 wins.
      expect(resolver.call.resolve(agency: "ssa", employee_id: employee.id).values["social_security_wages"]).to eq("52000.00")

      service.add_baseline_adjustment!(batch: adjustments, attributes: { agency: "ssa", employee_id: employee.id, source: "agency_examination",
        values: { "social_security_wages" => "53000.00" }, reason: "SSA exam", proof_reference: "SSA notice 2026-09",
        verified_on: "2026-11-21", effective_on: "2026-09-01", lock_version: adjustments.reload.lock_version })
      result = resolver.call.resolve(agency: "ssa", employee_id: employee.id)
      expect(result.values["social_security_wages"]).to eq("53000.00")
      expect(result.adjustment_count).to eq(2)
    end

    it "merges partial Box 12 and Box 13 adjustments at leaf level" do
      original = w2c_original_record(company, agency: "drt")
      before = w2c_values("box12" => { "D" => "1500.00", "DD" => "3000.00" }, "box13" => { "retirement_plan" => true })
      w2c_filed_batch!(company, employee: employee, before: before, after: before.merge("social_security_wages" => "50500.00"),
        before_ssn: "123456789", agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: original) })

      batch = new_batch(agencies: %w[drt])
      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "box12" => { "DD" => "3200.00" }, "box13" => { "statutory_employee" => true } }, reason: "DRT exam",
        proof_reference: "DRT letter 12", verified_on: "2026-11-01", lock_version: batch.reload.lock_version })
      expect(batch.reload.baseline_adjustments.last["values"]).to eq("box12" => { "DD" => "3200.00" }, "box13" => { "statutory_employee" => true })

      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "drt", employee_id: employee.id)
      expect(result.values["box12"]).to eq("D" => "1500.00", "DD" => "3200.00")
      expect(result.values["box13"]).to eq("statutory_employee" => true, "retirement_plan" => true, "third_party_sick_pay" => false)
      expect(result.values["social_security_wages"]).to eq("50500.00")

      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "box12" => { "D" => "0" } }, reason: "DRT removed code D", proof_reference: "DRT letter 13", verified_on: "2026-11-02",
        lock_version: batch.reload.lock_version })
      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "drt", employee_id: employee.id)
      expect(result.values["box12"]).to eq("DD" => "3200.00")
    end

    it "keeps an accepted amendment's amounts after the agency records correction_needed" do
      original = w2c_original_record(company, agency: "ssa")
      amendment = w2c_amendment_record(company, parent: original)
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => amendment })
      evidence = create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false)
      PayrollFilingEvent.create!(payroll_filing_record: amendment, company: company, recorded_by: admin, evidence_document: evidence,
        event_type: "accepted", from_status: "submitted", to_status: "accepted", occurred_at: 2.days.ago, reference_number: "ACK-1",
        preparer_name: admin.name, source_fingerprint: "b" * 64, idempotency_key: SecureRandom.uuid)
      amendment.update!(status: "needs_correction")

      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "ssa", employee_id: employee.id)
      expect(result.values["social_security_wages"]).to eq("50500.00")

      expect(W2cCorrectionBatch.agency_accepted_record?(PayrollFilingRecord.new(status: "rejected"))).to be(false)
      expect(W2cCorrectionBatch.agency_accepted_record?(PayrollFilingRecord.new(status: "submitted"))).to be(false)
      expect(W2cCorrectionBatch.agency_accepted_record?(PayrollFilingRecord.new(status: "needs_correction"))).to be(false)
    end

    it "allows a combined batch when SSA and Guam DRT differ only in Guam Boxes 1-2" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      drt_original = w2c_original_record(company, agency: "drt")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after.merge("guam_income_tax_withheld" => "4100.00"),
        before_ssn: "123456789", agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: drt_original) })

      combined = new_batch
      add_item(combined, before: prior_after.merge("guam_income_tax_withheld" => "4100.00"), after: prior_after.merge("social_security_wages" => "51000.00", "guam_income_tax_withheld" => "4100.00"))
      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_fields(item: item)).to eq([])
      expect(resolver.mismatches(item: item, agency: "ssa")).to eq([])
      expect(resolver.mismatches(item: item, agency: "drt")).to eq([])
      expect(service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version).baseline_verified_at).to be_present
    end

    it "detects a shared SSN divergence between agency baselines" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      drt_original = w2c_original_record(company, agency: "drt")
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_before, before_ssn: "123456789", after_ssn: "123456780",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })
      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_after, before_ssn: "123456789",
        agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: drt_original) })

      combined = new_batch
      add_item(combined, before: prior_after)
      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      expect(resolver.divergent_shared_fields(item: combined.reload.items.first)).to include("ssn", "social_security_wages")
    end

    it "compares Box 12 codes one by one when Guam DRT has only a partial adjustment for another code" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      # SSA accepted Box 12 AA $125 -> $200; Guam DRT never received a W-2c.
      w2c_filed_batch!(company, employee: employee, before: w2c_values("box12" => { "D" => "1500.00", "AA" => "125.00" }),
        after: w2c_values("box12" => { "D" => "1500.00", "AA" => "200.00" }), before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })

      combined = new_batch
      # Guam DRT verified code D only; its AA is still the original $125.
      service.add_baseline_adjustment!(batch: combined, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "box12" => { "D" => "1500.00" } }, reason: "DRT examination confirmed code D", proof_reference: "DRT letter 12",
        verified_on: "2026-11-01", lock_version: combined.reload.lock_version })
      current = w2c_values("box12" => { "D" => "1500.00", "AA" => "200.00" })
      add_item(combined, before: current, after: current.merge("social_security_wages" => "51000.00"))

      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_leaves(item: item)).to eq([ "box12.AA" ])
      expect(resolver.divergent_shared_fields(item: item)).to eq([ "box12" ])
      expect(resolver.mismatches(item: item, agency: "ssa")).to eq([])
      expect(resolver.mismatches(item: item, agency: "drt")).to eq([])
      attest(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /differ outside Guam Boxes 1-2 for Ana Reyes \(Box 12 code AA\)/)
    end

    it "flags a Box 12 code SSA removed when Guam DRT verified only another code" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      # Both agencies received AA $100; SSA accepted AA $100 -> $0, removing the code.
      w2c_filed_batch!(company, employee: employee, before: w2c_values("box12" => { "D" => "1500.00", "AA" => "100.00" }),
        after: w2c_values("box12" => { "D" => "1500.00" }), before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })

      combined = new_batch
      # Guam DRT verified code D only; its AA is still the original $100.
      service.add_baseline_adjustment!(batch: combined, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "box12" => { "D" => "1500.00" } }, reason: "DRT examination confirmed code D", proof_reference: "DRT letter 14",
        verified_on: "2026-11-01", lock_version: combined.reload.lock_version })
      current = w2c_values("box12" => { "D" => "1500.00" })
      add_item(combined, before: current, after: current.merge("last_name" => "Reyes Cruz"))

      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_leaves(item: item)).to eq([ "box12.AA" ])
      expect(resolver.mismatches(item: item, agency: "ssa")).to eq([])
      expect(resolver.mismatches(item: item, agency: "drt")).to eq([])
      attest(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Ana Reyes \(Box 12 code AA\)/)
    end

    it "compares Box 13 checkboxes one by one when Guam DRT has only a partial adjustment for another checkbox" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      # SSA accepted Retirement plan unchecked -> checked; Guam DRT never received a W-2c.
      w2c_filed_batch!(company, employee: employee, before: w2c_values("box13" => { "retirement_plan" => false }),
        after: w2c_values("box13" => { "retirement_plan" => true }), before_ssn: "123456789",
        agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })

      combined = new_batch
      # Guam DRT verified Statutory employee only; its Retirement plan is still unchecked.
      service.add_baseline_adjustment!(batch: combined, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "box13" => { "statutory_employee" => false } }, reason: "DRT examination confirmed statutory status", proof_reference: "DRT letter 13",
        verified_on: "2026-11-01", lock_version: combined.reload.lock_version })
      current = w2c_values("box13" => { "retirement_plan" => true })
      add_item(combined, before: current, after: current.merge("social_security_wages" => "51000.00"))

      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_leaves(item: item)).to eq([ "box13.retirement_plan" ])
      expect(resolver.divergent_shared_fields(item: item)).to eq([ "box13" ])
      attest(combined)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Ana Reyes \(Box 13 retirement plan\)/)
    end

    it "still requires first-combined confirmation when matching partial adjustments are the only SSA and Guam DRT history" do
      combined = new_batch
      %w[ssa drt].each do |agency|
        service.add_baseline_adjustment!(batch: combined, attributes: { agency: agency, employee_id: employee.id, source: "outside_correction",
          values: { "social_security_wages" => "51000.00" }, reason: "Prior provider filed a correction", proof_reference: "Provider receipt 51",
          verified_on: "2026-11-01", lock_version: combined.reload.lock_version })
      end
      add_item(combined, before: w2c_values("social_security_wages" => "51000.00"), after: w2c_values("social_security_wages" => "51500.00"))

      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_fields(item: item)).to eq([])
      # Box 3 adjustments say nothing about either original's SSN, names, or other boxes.
      expect(resolver.shared_baseline_unverified?(item: item)).to be(true)
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /No accepted W-2c history confirms.*Ana Reyes/)

      attest(combined)
      service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version)
      service.review!(batch: combined, lock_version: combined.reload.lock_version)
      confirm_ssa(combined)
      combined.reload.update_column(:shared_baseline_attestation, {})
      expect { service.mark_ready!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /confirm them/)
    end

    it "allows a combined batch when both agencies' verified values agree although their accepted changes differed" do
      ssa_original = w2c_original_record(company, agency: "ssa")
      drt_original = w2c_original_record(company, agency: "drt")
      # SSA moved Box 3 from $50,000 to $52,000; Guam DRT already held $52,000 and changed only Box 2.
      w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "52000.00"),
        before_ssn: "123456789", agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: ssa_original) })
      drt_before = w2c_values("social_security_wages" => "52000.00")
      w2c_filed_batch!(company, employee: employee, before: drt_before, after: drt_before.merge("guam_income_tax_withheld" => "4100.00"),
        before_ssn: "123456789", agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: drt_original) })

      combined = new_batch
      current = drt_before.merge("guam_income_tax_withheld" => "4100.00")
      add_item(combined, before: current, after: current.merge("medicare_wages_tips" => "52000.00"))
      resolver = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
      item = combined.reload.items.first
      expect(resolver.divergent_shared_fields(item: item)).to eq([])
      expect(resolver.shared_baseline_unverified?(item: item)).to be(false)
      expect(service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version).baseline_verified_at).to be_present
      expect(combined.reload.shared_baseline_attested?).to be(false)
    end

    it "replays same-day changes in the order this system recorded them, not the agency's outcome time" do
      adjustments = new_batch(agencies: %w[ssa])
      # 12:00 Guam time: an outside correction is recorded, effective today.
      service.add_baseline_adjustment!(batch: adjustments, attributes: { agency: "ssa", employee_id: employee.id, source: "outside_correction",
        values: { "social_security_wages" => "51000.00" }, reason: "Prior provider filed a correction", proof_reference: "Provider receipt 51",
        verified_on: "2026-12-10", effective_on: "2026-12-10", lock_version: adjustments.reload.lock_version })

      original = w2c_original_record(company, agency: "ssa")
      # 15:00 Guam time: an acceptance the agency dated 10:00 the same day is recorded.
      travel_to(Time.utc(2026, 12, 10, 5, 0, 0))
      amendment = w2c_amendment_record(company, parent: original, status: "submitted")
      agency_time = Time.utc(2026, 12, 10, 0, 0, 0)
      evidence = create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false)
      PayrollFilingEvent.create!(payroll_filing_record: amendment, company: company, recorded_by: admin, evidence_document: evidence,
        event_type: "accepted", from_status: "submitted", to_status: "accepted", occurred_at: agency_time, reference_number: "ACK-2",
        preparer_name: admin.name, source_fingerprint: "b" * 64, idempotency_key: SecureRandom.uuid)
      amendment.update!(status: "accepted", resolved_at: agency_time)
      w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "52000.00"),
        before_ssn: "123456789", agencies: %w[ssa], filing_records: { "ssa" => amendment })

      result = W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025).resolve(agency: "ssa", employee_id: employee.id)
      expect(result.values["social_security_wages"]).to eq("52000.00")
    end
  end

  describe "original binding" do
    def replace_original!(original)
      original.update!(superseded_at: Time.current, lineage_preserved: true)
      PayrollFilingRecord.create!(company: company, filing_type: "w2_gu_w3_ss", agency: original.agency, tax_year: original.tax_year,
        filing_kind: "original", sequence_number: original.sequence_number + 1, supersedes_filing_record: original, lineage_preserved: true,
        status: "submitted", submitted_at: Time.utc(2026, 3, 1), confirmation_number: "REPL-#{SecureRandom.hex(3)}", source_fingerprint: "c" * 64)
    end

    def review_single(batch)
      add_item(batch)
      service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
      service.review!(batch: batch, lock_version: batch.reload.lock_version)
    end

    it "binds SSA Complete to the confirmed original and refuses ready once that original is replaced" do
      original = w2c_original_record(company, agency: "ssa", status: "accepted_with_errors")
      batch = new_batch(agencies: %w[ssa], ssa_external_original_reference: nil, ssa_original_filing_record_id: original.id)
      review_single(batch)
      confirm_ssa(batch)
      expect(batch.reload.ssa_original_complete_metadata).to include("original_filing_record_id" => original.id)

      replace_original!(original)
      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /SSA original was replaced/)
    end

    it "refuses ready when SSA Complete was confirmed for a different original or external reference" do
      original = w2c_original_record(company, agency: "ssa")
      batch = new_batch(agencies: %w[ssa], ssa_external_original_reference: nil, ssa_original_filing_record_id: original.id)
      review_single(batch)
      confirm_ssa(batch)
      batch.reload.update_column(:ssa_original_complete_metadata, batch.ssa_original_complete_metadata.merge("original_filing_record_id" => original.id + 999))
      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /different SSA original/)

      external = new_batch(agencies: %w[ssa])
      review_single(external)
      confirm_ssa(external)
      expect(external.reload.ssa_original_complete_metadata["external_reference_fingerprint"]).to eq(external.ssa_external_reference_fingerprint)
      external.reload.update_column(:ssa_external_original_reference, w2c_external_reference("confirmation_number" => "EXT-99999"))
      expect { service.mark_ready!(batch: external, lock_version: external.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /different SSA original/)
    end

    it "refuses ready when the linked Guam DRT original is submitted, rejected, or replaced" do
      original = w2c_original_record(company, agency: "drt", status: "submitted")
      batch = new_batch(agencies: %w[drt], drt_external_original_reference: nil, drt_original_filing_record_id: original.id)
      review_single(batch)
      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Guam DRT: the linked original is submitted/)

      original.update_columns(status: "rejected")
      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Guam DRT: the linked original is rejected/)

      original.update_columns(status: "accepted_with_errors")
      replace_original!(original.reload)
      expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Guam DRT: the linked original was replaced/)
    end

    it "refuses ready when a linked pre-2026 legacy original is displaced by an active SSA or Guam DRT original" do
      legacy = w2c_original_record(company, agency: "legacy")
      ssa_batch = new_batch(agencies: %w[ssa], ssa_external_original_reference: nil, ssa_original_filing_record_id: legacy.id)
      review_single(ssa_batch)
      confirm_ssa(ssa_batch)
      drt_batch = new_batch(agencies: %w[drt], drt_external_original_reference: nil, drt_original_filing_record_id: legacy.id)
      review_single(drt_batch)
      expect(W2c::Readiness.ready_blockers(ssa_batch.reload)).to eq([])
      expect(W2c::Readiness.ready_blockers(drt_batch.reload)).to eq([])

      w2c_original_record(company, agency: "ssa")
      expect { service.mark_ready!(batch: ssa_batch, lock_version: ssa_batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /SSA original was replaced/)
      expect(W2c::Readiness.ready_blockers(drt_batch.reload)).to eq([])

      w2c_original_record(company, agency: "drt")
      expect { service.mark_ready!(batch: drt_batch, lock_version: drt_batch.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Guam DRT: the linked original was replaced/)
    end
  end

  describe "void" do
    it "refuses to void a batch linked to a non-rejected amendment filing and allows rejected-only links" do
      linked = new_batch
      add_item(linked)
      drt_amendment = w2c_amendment_record(company, parent: w2c_original_record(company, agency: "drt"), status: "accepted")
      linked.reload.update_column(:drt_filing_record_id, drt_amendment.id)
      expect { service.void!(batch: linked, lock_version: linked.reload.lock_version, reason: "Duplicate") }
        .to raise_error(described_class::ValidationError, /linked to an SSA or Guam DRT amendment filing/)

      event_linked = new_batch
      ssa_amendment = w2c_amendment_record(company, parent: w2c_original_record(company, agency: "ssa"), status: "submitted")
      evidence = create(:client_document, company: company, uploaded_by: admin, category: "filing_evidence", visible_to_client: false)
      PayrollFilingEvent.create!(payroll_filing_record: ssa_amendment, company: company, recorded_by: admin, evidence_document: evidence,
        event_type: "submitted", to_status: "submitted", occurred_at: 2.days.ago, reference_number: "SUB-1", preparer_name: admin.name,
        source_fingerprint: "b" * 64, idempotency_key: SecureRandom.uuid, correction_record_type: "W2cCorrectionBatch", correction_record_id: event_linked.id)
      expect { service.void!(batch: event_linked, lock_version: event_linked.reload.lock_version, reason: "Duplicate") }
        .to raise_error(described_class::ValidationError, /linked to an SSA or Guam DRT amendment filing/)

      ssa_amendment.update!(status: "rejected", resolved_at: 1.day.ago)
      expect { service.void!(batch: event_linked, lock_version: event_linked.reload.lock_version, reason: "SSN 123-45-6789") }
        .to raise_error(described_class::ValidationError) { |error| expect(error.message).not_to include("6789") }
      expect(service.void!(batch: event_linked, lock_version: event_linked.reload.lock_version, reason: "Rejected filing").status).to eq("voided")
    end
  end

  it "rechecks client administration under the lock before marking ready" do
    batch = new_batch(agencies: %w[ssa])
    add_item(batch)
    service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    service.review!(batch: batch, lock_version: batch.reload.lock_version)
    confirm_ssa(batch)

    accountant = create(:user, role: :accountant, organization: company.organization, company: company)
    expect { described_class.new(actor: accountant).mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }
      .to raise_error(described_class::Forbidden, /manager or admin access/)
    expect(batch.reload.status).to eq("reviewed")
    expect(service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version).status).to eq("ready_to_file")
  end

  it "switches a draft from external proof to the in-app original, keeping the proof retained and in history" do
    batch = new_batch(agencies: %w[ssa])
    document = create(:client_document, company: company, uploaded_by: admin, scan_status: "clean", visible_to_client: false)
    service.link_external_evidence!(batch: batch, agency: "ssa", client_document_id: document.id, lock_version: batch.reload.lock_version)
    original = w2c_original_record(company, agency: "ssa")

    updated = service.update!(batch: batch, attributes: { ssa_original_filing_record_id: original.id, ssa_external_original_reference: nil,
      lock_version: batch.reload.lock_version })
    expect(updated).to have_attributes(ssa_original_filing_record_id: original.id, ssa_external_original_document_id: nil, ssa_external_original_reference: nil)
    expect(document.reload.evidence_retained).to be(true)
    logs = AuditLog.where(record_type: "w2c_correction_batches", record_id: batch.id, action: W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION).order(:id)
    expect(logs.last.metadata).to include("previous_document_id" => document.id, "new_document_id" => nil, "source" => "switched_to_in_app")
    expect(described_class.evidence_document_ids(batch.reload)).to include(document.id)

    history = W2c::Serializer.detail(batch, writable: true, switch_on: true)[:originals]["ssa"][:evidence_history]
    expect(history.map { |entry| [ entry[:document_id], entry[:active] ] }).to eq([ [ document.id, false ] ])
  end

  it "rejects SSN-shaped text in names, reasons, notes, and adjustments without echoing it" do
    batch = new_batch(agencies: %w[drt])
    expect { add_item(batch, after: w2c_values("middle_name" => "123-45-6789")) }
      .to raise_error(described_class::ValidationError, /Middle name cannot contain an SSN/) { |error| expect(error.message).not_to include("6789") }
    expect { add_item(batch, correction_reason: "SSN was 123 45 6789") }.to raise_error(ActiveRecord::RecordInvalid, /Correction reason cannot contain an SSN/)
    expect { service.update!(batch: batch, attributes: { reason_summary: "123456789", lock_version: batch.reload.lock_version }) }
      .to raise_error(ActiveRecord::RecordInvalid, /Reason summary cannot contain an SSN/)
    expect do
      service.update_drt_sibling_tracking!(batch: batch, attributes: { status: "prepared", notes: "for 123-45-6789", lock_version: batch.reload.lock_version })
    end.to raise_error(ActiveRecord::RecordInvalid, /Drt sibling tracking cannot contain an SSN/)
    expect do
      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "suffix" => "123456789" }, reason: "x", proof_reference: "y", verified_on: "2026-11-01", lock_version: batch.reload.lock_version })
    end.to raise_error(described_class::ValidationError, /Suffix cannot contain an SSN/)
    expect do
      service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
        values: { "guam_income_tax_withheld" => "1.00" }, reason: "SSN 123-45-6789", proof_reference: "y", verified_on: "2026-11-01",
        lock_version: batch.reload.lock_version })
    end.to raise_error(described_class::ValidationError, /adjustment reason cannot contain an SSN/)
    expect(AuditLog.where(company_id: company.id).map { |log| log.metadata.to_json }.join).not_to include("6789")
  end

  it "refuses nine digits in a row inside any free text without echoing them" do
    text = "SSN was 123456789"
    batch = new_batch
    add_item(batch)
    lock = -> { batch.reload.lock_version }
    attempts = {
      "name" => -> { add_item(batch, after: w2c_values("last_name" => text)) },
      "correction reason" => -> { add_item(batch, correction_reason: text) },
      "reason summary" => -> { service.update!(batch: batch, attributes: { reason_summary: text, lock_version: lock.call }) },
      "external confirmation number" => lambda {
        service.update!(batch: batch, attributes: { ssa_external_original_reference: w2c_external_reference("confirmation_number" => text), lock_version: lock.call })
      },
      "external notes" => lambda {
        service.update!(batch: batch, attributes: { drt_external_original_reference: w2c_external_reference("notes" => text).except("efile_required_for_original"), lock_version: lock.call })
      },
      "DRT tracking reference" => -> { service.update_drt_sibling_tracking!(batch: batch, attributes: { status: "prepared", reference: text, lock_version: lock.call }) },
      "adjustment proof" => lambda {
        service.add_baseline_adjustment!(batch: batch, attributes: { agency: "drt", employee_id: employee.id, source: "agency_examination",
          values: { "guam_income_tax_withheld" => "1.00" }, reason: "DRT exam", proof_reference: text, verified_on: "2026-11-01", lock_version: lock.call })
      },
      "attestation note" => lambda {
        service.attest_shared_baseline!(batch: batch, attributes: { ssa_baseline_verified: true, drt_baseline_verified: true, verified_on: "2026-12-09",
          reference_or_note: text, lock_version: lock.call })
      },
      "SSA Complete note" => -> { service.confirm_ssa_complete!(batch: batch, attributes: { verified_on: "2026-12-09", reference_or_note: text, lock_version: lock.call }) },
      "void reason" => -> { service.void!(batch: batch, lock_version: lock.call, reason: text) }
    }
    attempts.each do |label, attempt|
      expect { attempt.call }.to raise_error(StandardError) { |error|
        expect(error).to be_a(described_class::ValidationError).or be_a(ActiveRecord::RecordInvalid)
        expect(error.message).to match(/cannot contain an SSN/), label
        expect(error.message).not_to include("123456789"), label
      }
    end
    expect(batch.reload.status).to eq("draft")
    expect(batch.attributes.to_json).not_to include("123456789")
    expect(AuditLog.where(company_id: company.id).map { |log| log.metadata.to_json }.join).not_to include("123456789")
  end

  it "clears baseline verification whenever any original source changes" do
    original_a = w2c_original_record(company, agency: "drt")
    batch = new_batch(agencies: %w[drt], drt_external_original_reference: nil, drt_original_filing_record_id: original_a.id)
    add_item(batch)
    verify = -> { service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version) }
    verify.call
    expect(batch.reload.baseline_verified_at).to be_present

    service.update!(batch: batch, attributes: { drt_original_filing_record_id: nil,
      drt_external_original_reference: w2c_external_reference("confirmation_number" => "EXT-B").except("efile_required_for_original"),
      lock_version: batch.reload.lock_version })
    expect(batch.reload).to have_attributes(baseline_verified_at: nil, baseline_verified_by_id: nil)
    expect { service.review!(batch: batch, lock_version: batch.reload.lock_version) }
      .to raise_error(described_class::ValidationError, /Verify the Previously Reported/)
    expect { service.mark_ready!(batch: batch, lock_version: batch.reload.lock_version) }.to raise_error(described_class::ValidationError)

    verify.call
    document = create(:client_document, company: company, uploaded_by: admin, scan_status: "clean", visible_to_client: false)
    service.link_external_evidence!(batch: batch, agency: "drt", client_document_id: document.id, lock_version: batch.reload.lock_version)
    expect(batch.reload).to have_attributes(drt_external_original_document_id: document.id, baseline_verified_at: nil)

    verify.call
    service.update!(batch: batch, attributes: { drt_external_original_reference: w2c_external_reference("confirmation_number" => "EXT-C").except("efile_required_for_original"),
      lock_version: batch.reload.lock_version })
    expect(batch.reload.baseline_verified_at).to be_nil

    verify.call
    expect(service.review!(batch: batch, lock_version: batch.reload.lock_version).status).to eq("reviewed")
  end

  it "refuses a save from accepted history with 409 when the baseline changed after the editor loaded it" do
    original = w2c_original_record(company, agency: "ssa")
    w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "52000.00"), before_ssn: "123456789",
      agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })
    batch = new_batch(agencies: %w[ssa])
    loaded = W2c::Serializer.employee_baseline(batch, employee)[:baselines]["ssa"]
    expect(loaded[:values]["social_security_wages"]).to eq("52000.00")
    expect(loaded[:baseline_fingerprint]).to match(/\A[0-9a-f]{64}\z/)

    # Another batch records a verified $53,000 adjustment while the editor is open.
    other = new_batch(agencies: %w[ssa])
    service.add_baseline_adjustment!(batch: other, attributes: { agency: "ssa", employee_id: employee.id, source: "agency_examination",
      values: { "social_security_wages" => "53000.00" }, reason: "SSA exam", proof_reference: "SSA notice 2026-11", verified_on: "2026-11-20",
      lock_version: other.reload.lock_version })

    save = lambda do |after, fingerprint|
      add_item(batch, use_cumulative_baseline: "ssa", before_values: nil, before_ssn: nil, after: after, expected_baseline_fingerprint: fingerprint)
    end
    expect { save.call(loaded[:values].merge("first_name" => "Anna"), loaded[:baseline_fingerprint]) }
      .to raise_error(described_class::Conflict, /history for this employee changed after this correction was opened/) { |error|
        expect(error.code).to eq("baseline_conflict")
      }
    expect { save.call(loaded[:values].merge("first_name" => "Anna"), nil) }.to raise_error(described_class::ValidationError, /Reload accepted W-2c history/)
    expect(batch.reload.items).to be_empty

    fresh = W2c::Serializer.employee_baseline(batch, employee)[:baselines]["ssa"]
    expect(fresh[:values]["social_security_wages"]).to eq("53000.00")
    expect(fresh[:baseline_fingerprint]).not_to eq(loaded[:baseline_fingerprint])
    save.call(fresh[:values].merge("first_name" => "Anna"), fresh[:baseline_fingerprint])
    expect(batch.reload.items.first.canonical_before["social_security_wages"]).to eq("53000.00")
  end

  it "voids unfiled batches, tracks furnishing and the Guam DRT W-2cGU sibling" do
    batch = new_batch
    item = add_item(batch)
    service.update_furnishing!(batch: batch, item_id: item.id, attributes: { furnishing_method: "paper_mailed", furnished_on: "2026-12-09" })
    expect(item.reload).to have_attributes(furnishing_method: "paper_mailed", furnished_by_id: admin.id)
    expect { service.update_furnishing!(batch: batch, item_id: item.id, attributes: { furnishing_method: "fax" }) }.to raise_error(described_class::ValidationError)

    service.update_drt_sibling_tracking!(batch: batch, attributes: { status: "submitted", channel: "guamtax_upload", reference: "GT-1", submitted_on: "2026-12-09", lock_version: batch.reload.lock_version })
    expect(batch.reload.drt_sibling_tracking).to include("status" => "submitted", "channel" => "guamtax_upload", "updated_by_id" => admin.id)
    expect { service.update_drt_sibling_tracking!(batch: batch, attributes: { status: "submitted", lock_version: batch.reload.lock_version }) }
      .to raise_error(described_class::ValidationError, /date/)

    expect { service.void!(batch: batch, lock_version: batch.reload.lock_version, reason: "") }.to raise_error(described_class::ValidationError)
    expect(service.void!(batch: batch, lock_version: batch.reload.lock_version, reason: "Duplicate").status).to eq("voided")
  end

  it "keeps furnishing and DRT sibling updates allowed on a filed batch" do
    batch = w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "1.00"), before_ssn: "123456789")
    service.update_furnishing!(batch: batch, item_id: batch.items.first.id, attributes: { furnishing_method: "portal" })
    service.update_drt_sibling_tracking!(batch: batch, attributes: { status: "accepted", submitted_on: "2026-12-01", lock_version: batch.reload.lock_version })
    expect(batch.reload.drt_sibling_tracking["status"]).to eq("accepted")
    expect { service.void!(batch: batch, lock_version: batch.lock_version, reason: "x") }.to raise_error(described_class::ValidationError, /cannot be voided/)
  end

  it "refuses every write once the switch is off and permanently for practice copies" do
    batch = new_batch
    item = add_item(batch)
    latest = CompanyModuleSwitch.where(company: company, key: W2cCorrectionBatch::SWITCH_KEY).order(:id).last
    ModuleSwitch.turn_off!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Pause")

    expect { new_batch }.to raise_error(ModuleSwitch::Off)
    expect { service.update_furnishing!(batch: batch, item_id: item.id, attributes: { furnishing_method: "portal" }) }.to raise_error(ModuleSwitch::Off)
    expect { service.void!(batch: batch, lock_version: batch.reload.lock_version, reason: "x") }.to raise_error(ModuleSwitch::Off)

    sandbox = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now)
    expect { service.create!(company: sandbox, attributes: { tax_year: 2025 }) }.to raise_error(described_class::PracticeCopyBlocked)
  end

  it "suggests Correct Information only from W2GuAggregator without touching Previously Reported" do
    allow_any_instance_of(W2GuAggregator).to receive(:generate).and_return(
      employees: [ {
        employee_id: employee.id, box1_wages_tips_other_comp: 51_000.0, box2_federal_income_tax_withheld: 4100.0,
        box3_social_security_wages: 51_000.0, box4_social_security_tax_withheld: 3162.0, box5_medicare_wages_tips: 51_000.0,
        box6_medicare_tax_withheld: 739.5, box7_social_security_tips: 0.0, box12: [ { code: "D", amount: 1500.0 } ],
        box13_retirement_plan: true, box14b_tipped_occupation_codes: []
      } ]
    )
    suggestion = W2c::CorrectValueSuggester.new(company: company, tax_year: 2025).suggest(employee: employee)
    expect(suggestion[:after_values]).to include("social_security_wages" => "51000.00", "medicare_tax_withheld" => "739.50", "box12" => { "D" => "1500.00" })
    expect(suggestion.keys).not_to include(:before_values, :before_ssn)
    expect(suggestion[:employee_ssn_masked]).to match(/\AXXX-XX-\d{4}\z/)
  end
end
