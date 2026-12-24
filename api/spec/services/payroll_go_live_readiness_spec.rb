# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollGoLiveReadiness do
  let(:company) { create(:company) }
  let(:source_company) { create(:company, organization: company.organization) }
  let(:batch) { create(:historical_import_batch, company: company, status: "locked") }
  let(:review) do
    PayrollGoLiveReview.create!(
      company: company,
      source_company: source_company,
      historical_import_batch: batch,
      effective_on: Date.new(2026, 10, 1),
      plan_digest: "c" * 64,
      status: "setup_applied",
      setup_applied_at: Time.current,
      attestations: {},
      validation_errors: []
    )
  end

  it "blocks cutover while an active employee still has free-text recurring payroll behavior" do
    create(
      :employee,
      company: company,
      default_payroll_adjustments: [
        { "label" => "Legacy reimbursement", "amount" => BigDecimal("25.00"), "treatment" => "non_taxable_addition", "active" => true }
      ]
    )

    readiness = described_class.new(review)

    expect(readiness.blockers).to include("Move every legacy recurring earning and adjustment to typed payroll fields")
    expect(readiness.facts.fetch("legacy_recurring_components")).to eq(1)
  end

  it "blocks cutover while an active employee has unresolved required documents" do
    actor = create(:user, company: company)
    employee = create(:employee, company: company)
    EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: actor)
    verified = employee.employee_document_requirements.find_by!(requirement_type: "identity_and_work_authorization")
    document = create(:client_document, company: company, employee: employee, uploaded_by: actor)
    verified.update!(
      client_document: document,
      status: "verified",
      received_at: Time.current,
      reviewed_by: actor,
      reviewed_at: Time.current,
      review_note: "Verified against signed source"
    )

    readiness = described_class.new(review)

    expect(readiness.blockers).to include("Resolve every required employee document checklist")
    expect(readiness.facts.fetch("employee_document_gaps")).to eq(1)
  end

  it "blocks cutover when an opted-in employee is missing checklist rows" do
    create(:employee, company: company, document_readiness_required: true)

    readiness = described_class.new(review)

    expect(readiness.blockers).to include("Resolve every required employee document checklist")
    expect(readiness.facts.fetch("employee_document_gaps")).to eq(2)
  end

  it "accepts a complete verified document checklist" do
    actor = create(:user, company: company)
    employee = create(:employee, company: company)
    EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: actor)
    employee.employee_document_requirements.each do |requirement|
      document = create(:client_document, company: company, employee: employee, uploaded_by: actor)
      requirement.update!(
        client_document: document,
        status: "verified",
        received_at: Time.current,
        reviewed_by: actor,
        reviewed_at: Time.current,
        review_note: "Verified against signed source"
      )
    end

    readiness = described_class.new(review)

    expect(readiness.facts.fetch("employee_document_gaps")).to eq(0)
    expect(readiness.blockers).not_to include("Resolve every required employee document checklist")
  end

  describe "work profile coverage from the go-live date" do
    include ActiveSupport::Testing::TimeHelpers

    let(:blocker) { "Confirm every active worker's work profile from the go-live date on the Work profiles page" }
    let(:go_live) { review.effective_on } # Thu Oct 1, 2026

    around { |example| travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 24, 10)) { example.run } }

    def worker!(**attrs)
      create(:employee, company:, hire_date: Date.new(2026, 1, 5), **attrs)
    end

    def unconfirmed
      { confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil }
    end

    def copied_profile!(employee, **attrs)
      create(:employee_work_profile, employee:, effective_on: go_live, source: "production_migration", **attrs)
    end

    def gaps
      described_class.new(review).facts.fetch("work_profile_gaps")
    end

    it "blocks cutover while a copied profile is unconfirmed or its overtime status needs review" do
      copied_profile!(worker!, **unconfirmed)
      copied_profile!(worker!, overtime_status: "needs_review")

      readiness = described_class.new(review)

      expect(readiness.blockers).to include(blocker)
      expect(readiness.facts.fetch("work_profile_gaps")).to eq(2)
    end

    it "clears once every active worker is covered by confirmed, reviewed profiles from the go-live date through today" do
      copied_profile!(worker!)
      replaced = worker!
      copied_profile!(replaced, ends_on: Date.new(2026, 12, 12))
      create(:employee_work_profile, employee: replaced, effective_on: Date.new(2026, 12, 13))
      copied_profile!(worker!(status: "inactive"), **unconfirmed)
      worker!(employment_type: "contractor", status: "inactive", pay_rate: 0, w9_intake_pending: true)

      readiness = described_class.new(review)

      expect(readiness.facts.fetch("work_profile_gaps")).to eq(0)
      expect(readiness.blockers).not_to include(blocker)
    end

    it "is not cleared by a later confirmed replacement that leaves the copy's dates unconfirmed" do
      employee = worker!
      copied_profile!(employee, ends_on: Date.new(2026, 12, 12), **unconfirmed)
      create(:employee_work_profile, employee:, effective_on: Date.new(2026, 12, 13))

      expect(gaps).to eq(1)
    end

    it "is not cleared by a copy that ended with no replacement" do
      copied_profile!(worker!, ends_on: Date.new(2026, 11, 30))

      expect(gaps).to eq(1)
    end

    it "is not cleared by a replacement that is itself unconfirmed or needs review" do
      unconfirmed_next = worker!
      copied_profile!(unconfirmed_next, ends_on: Date.new(2026, 12, 12), **unconfirmed)
      create(:employee_work_profile, employee: unconfirmed_next, effective_on: Date.new(2026, 12, 13), **unconfirmed)
      review_next = worker!
      copied_profile!(review_next, ends_on: Date.new(2026, 12, 12), overtime_status: "needs_review")
      create(:employee_work_profile, employee: review_next, effective_on: Date.new(2026, 12, 13), overtime_status: "needs_review")

      expect(gaps).to eq(2)
    end

    it "counts an active worker with no work profile at all" do
      worker!

      expect(gaps).to eq(1)
    end

    it "checks through the first open pay period when it ends after today" do
      employee = worker!
      copied_profile!(employee, ends_on: Date.new(2026, 12, 26))
      # Before go-live approval the open period is a parallel comparison run.
      build(:pay_period, company:, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29), pay_date: Date.new(2027, 1, 1),
        parallel_run: true).save!(validate: false)

      expect(gaps).to eq(1)
    end
  end
end
