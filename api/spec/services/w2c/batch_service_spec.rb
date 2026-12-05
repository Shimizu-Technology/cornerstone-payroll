# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2c::BatchService do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes") }
  let(:service) { described_class.new(actor: admin) }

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

  def walk_to_ready(batch)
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
    expect(W2cCorrectionBatch.ready_for_filing_amendment?(ready, filing_type: "w2_gu_w3_ss", tax_year: 2025, quarter: nil, agency: "ssa", amendment_track: "")).to be(true)

    logs = AuditLog.where(record_type: "w2c_correction_batches", record_id: batch.id)
    expect(logs.pluck(:action)).to include("w2c_correction_batches#create", "w2c_correction_batches#add_item", "w2c_correction_batches#mark_ready")
    expect(logs.map { |log| log.metadata.to_json }.join).not_to include("123456789", "123-45-6789")

    expect { add_item(ready) }.to raise_error(described_class::ValidationError, /read-only/)
  end

  it "requires optimistic lock_version and resets baseline verification when items change" do
    batch = new_batch
    add_item(batch)
    verified = service.verify_baseline!(batch: batch, lock_version: batch.reload.lock_version)
    expect(verified.baseline_verified_at).to be_present
    expect { service.update!(batch: batch, attributes: { reason_summary: "x", lock_version: 0 }) }.to raise_error(ActiveRecord::StaleObjectError)
    expect { service.update!(batch: batch, attributes: { reason_summary: "x" }) }.to raise_error(described_class::ValidationError, /lock_version/)

    add_item(batch, after: w2c_values("social_security_wages" => "52000.00"))
    expect(batch.reload.baseline_verified_at).to be_nil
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
      add_item(batch, use_cumulative_baseline: "ssa", before_values: nil, before_ssn: nil, after: result.values.merge("social_security_wages" => "51000.00"))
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

      combined = new_batch
      add_item(combined, before: prior_after, after: prior_after.merge("medicare_wages_tips" => "50600.00"))
      expect(W2c::CumulativeBaselineResolver.new(company_id: company.id, tax_year: 2025, excluding_batch_id: combined.id)
        .divergent_shared_fields(item: combined.reload.items.first)).to eq([])

      w2c_filed_batch!(company, employee: employee, before: prior_before, after: prior_before.merge("guam_income_tax_withheld" => "4100.00"),
        before_ssn: "123456789", agencies: %w[drt], filing_records: { "drt" => w2c_amendment_record(company, parent: drt_original) })
      expect { service.verify_baseline!(batch: combined, lock_version: combined.reload.lock_version) }
        .to raise_error(described_class::ValidationError, /Box 3 Social security wages.*separate SSA-only and Guam DRT-only batches/)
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
