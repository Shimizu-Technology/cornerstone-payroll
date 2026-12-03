# frozen_string_literal: true

require "rails_helper"

# Digital W-4 slice W4-1: election-only values and receipt evidence pass
# through the change service without touching the employee cache.
RSpec.describe EmployeeW4ElectionChangeService, "election-only attributes and evidence" do
  include W4ReviewSpecHelpers
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, w4_effective_on: Date.new(2026, 1, 5)) }
  let(:actor) { create(:user, company: company, organization: company.organization) }

  def profile(overrides = {})
    EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }.merge(overrides)
  end

  def change!(attributes, source: "staff", reason: "Synthetic W-4 received")
    described_class.new(employee: employee, attributes: attributes, actor: actor, source: source, reason: reason).call!
  end

  let!(:initial) do
    change!(profile(w4_signed_on: Date.new(2026, 1, 5), w4_source_reference: "Synthetic signed form"),
      source: "employee_creation", reason: "Initial W-4 election")
  end

  it "keeps the exempt, nonresident-alien and receipt values it is given" do
    election = change!(profile(w4_effective_on: "2026-03-01", w4_signed_on: "2026-02-20", withholding_exempt: true, exempt_tax_year: 2026,
      received_on: "2026-02-23", receipt_method: "paper"), source: "paper")

    expect(election).to have_attributes(withholding_exempt: true, exempt_tax_year: 2026, nonresident_alien: false,
      received_on: Date.new(2026, 2, 23), receipt_method: "paper", source: "paper")
  end

  it "appends a row when only the exempt claim changes, and leaves the employee cache columns alone" do
    cache = employee.reload.attributes.slice(*EmployeeW4Election::PROFILE_ATTRIBUTES.map(&:to_s)).except("w4_effective_on")

    exempt = change!(profile(w4_effective_on: "2026-01-05", withholding_exempt: true, exempt_tax_year: 2026))

    expect(exempt).not_to eq(initial)
    expect(employee.employee_w4_elections.count).to eq(2)
    expect(employee.reload.attributes.slice(*cache.keys)).to eq(cache)
    expect(Employee.column_names).not_to include("withholding_exempt", "exempt_tax_year", "nonresident_alien")
  end

  it "does not carry an exempt claim forward on a new employee-furnished W-4, and receipt evidence alone appends nothing" do
    exempt = change!(profile(w4_effective_on: "2026-02-01", withholding_exempt: true, exempt_tax_year: 2026))
    expect(change!(profile(w4_effective_on: "2026-02-01", withholding_exempt: true, exempt_tax_year: 2026,
      received_on: "2026-02-03", receipt_method: "paper"), source: "paper")).to eq(exempt)
    expect(employee.employee_w4_elections.count).to eq(2)

    replacement = change!(profile(w4_effective_on: "2026-03-01", filing_status: "married"),
      source: "client_direct", reason: "Client replaced exempt W-4 with Married")
    expect(replacement).to have_attributes(
      filing_status: "married",
      withholding_exempt: false,
      exempt_tax_year: nil,
      nonresident_alien: false,
      source: "client_direct"
    )
    expect(employee.employee_w4_elections.count).to eq(3)
  end

  it "does not carry a nonresident-alien flag forward on a new employee-furnished W-4" do
    nra = change!(profile(w4_effective_on: "2026-02-01", filing_status: "single", nonresident_alien: true))
    expect(nra).to have_attributes(nonresident_alien: true, filing_status: "single")

    replacement = change!(
      profile(w4_effective_on: "2026-03-01", filing_status: "married"),
      source: "client_direct",
      reason: "Client replaced NRA W-4 with resident Married form"
    )
    expect(replacement).to have_attributes(
      filing_status: "married",
      nonresident_alien: false,
      withholding_exempt: false,
      exempt_tax_year: nil,
      source: "client_direct"
    )
  end

  it "refuses an exempt claim alongside other entries with a validation error" do
    expect { change!(profile(w4_effective_on: "2026-02-01", filing_status: "married", withholding_exempt: true, exempt_tax_year: 2026)) }
      .to raise_error(ActiveRecord::RecordInvalid, /can't be claimed with filing status/)
  end

  %w[agency_lock_in agency_release system_exempt_lapse].each do |source|
    it "saves a #{source} row without the prior election's signed date or reference" do
      evidence = source.start_with?("agency_") ? agency_letter_evidence!(employee, source: source, effective_on: "2026-04-01", recorded_by: actor) : {}
      election = change!(profile(w4_effective_on: "2026-04-01", filing_status: "married_separate").merge(evidence), source: source)

      expect(election).to have_attributes(source: source, w4_signed_on: nil, w4_source_reference: nil)
      expect(initial.w4_signed_on).to be_present
    end
  end

  it "still refuses a paper form dated before it was signed" do
    expect { change!(profile(w4_effective_on: "2026-02-01", w4_signed_on: "2026-02-10", received_on: "2026-02-10"), source: "paper") }
      .to raise_error(ActiveRecord::RecordInvalid, /signed/)
  end
end
