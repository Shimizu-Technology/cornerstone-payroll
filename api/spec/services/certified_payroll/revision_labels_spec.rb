# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8b path 3: label corrections are
# keyed by the number the frozen lines carry, and an edit to a label that
# stands for several of them corrects every one. Synthetic data only.
RSpec.describe CertifiedPayroll::RevisionLabels do
  let(:company) { create(:company, demo: true) }
  let(:worker) { create(:employee, company: company) }
  let(:mod1) { { "regime_key" => "federal_dbra", "wd_number" => "GU20260010", "modification_number" => "1" } }
  let(:mod2) { mod1.merge("modification_number" => "2") }

  def report(wd_references:, labels: described_class.empty)
    Struct.new(:company_id, :calculation_snapshot).new(company.id, {
      "wd_references" => wd_references, "rows" => [], "workers" => [ { "employee_id" => worker.id } ],
      "revision" => { "labels" => labels }
    })
  end

  it "corrects one reference the lines carry" do
    edits = described_class.normalize!({ "wd_modifications" => [ mod1.merge("corrected_modification_number" => "2") ] },
      report(wd_references: [ mod1 ]), source_references: [ mod1 ])
    expect(edits["wd_modifications"]).to eq([ mod1.merge("corrected_modification_number" => "2") ])
  end

  it "corrects every reference a converged label stands for, so the report shows one number again" do
    # Revision 1 corrected Mod 1 to 2 next to a real Mod 2: the header shows a single "2" for both.
    earlier = described_class.merge(described_class.empty, "classifications" => [], "worker_identifiers" => [],
      "wd_modifications" => [ mod1.merge("corrected_modification_number" => "2") ])
    edits = described_class.normalize!({ "wd_modifications" => [ mod2.merge("corrected_modification_number" => "3") ] },
      report(wd_references: [ mod2 ], labels: earlier), source_references: [ mod1, mod2 ])
    expect(edits["wd_modifications"]).to contain_exactly(mod1.merge("corrected_modification_number" => "3"),
      mod2.merge("corrected_modification_number" => "3"))
    expect(described_class.merge(earlier, edits)["wd_modifications"].map { |entry| entry["corrected_modification_number"] }).to eq(%w[3 3])

    # Setting the converged label back to 2 drops the real Mod 2's entry and keeps Mod 1 -> 2.
    back = described_class.normalize!({ "wd_modifications" => [ mod2.merge("modification_number" => "3", "corrected_modification_number" => "2") ] },
      report(wd_references: [ mod2.merge("modification_number" => "3") ], labels: described_class.merge(earlier, edits)), source_references: [ mod1, mod2 ])
    expect(described_class.merge(described_class.merge(earlier, edits), back)["wd_modifications"]).to eq([ mod1.merge("corrected_modification_number" => "2") ])
  end

  it "accepts only the worker's own ID" do
    own = CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: worker.id)
    other = CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: create(:employee, company: company).id)
    subject_report = report(wd_references: [])
    expect(described_class.normalize!({ "worker_identifiers" => [ { "employee_id" => worker.id, "worker_identifier" => own } ] }, subject_report)
      .fetch("worker_identifiers")).to eq([ { "employee_id" => worker.id, "worker_identifier" => own } ])
    expect { described_class.normalize!({ "worker_identifiers" => [ { "employee_id" => worker.id, "worker_identifier" => other } ] }, subject_report) }
      .to raise_error(CertifiedPayroll::Setup::Invalid, /isn't this worker's/)
  end

  it "refuses two changes to the same label in one revision rather than let their order decide" do
    own = CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: worker.id)
    subject_report = report(wd_references: [ mod1 ])
    twice = ->(key, entry, other) { described_class.normalize!({ key => [ entry, other ] }, subject_report, source_references: [ mod1 ]) }
    expect { twice.call("wd_modifications", mod1.merge("corrected_modification_number" => "2"), mod1.merge("corrected_modification_number" => "3")) }
      .to raise_error(CertifiedPayroll::Setup::Invalid, "Change each wage determination once in a revision.")
    expect { twice.call("worker_identifiers", { "employee_id" => worker.id, "worker_identifier" => own }, { "employee_id" => worker.id.to_s, "worker_identifier" => own }) }
      .to raise_error(CertifiedPayroll::Setup::Invalid, "Change each worker once in a revision.")
  end
end
