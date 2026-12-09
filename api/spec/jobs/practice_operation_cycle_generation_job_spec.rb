# frozen_string_literal: true

require "rails_helper"

# p2.09 (#977): automatic Operations Board cycle generation runs in an
# audited Tax system scope per organization with the workspace on, creates
# only non-payroll cycles in their assignment's window, and is idempotent.
RSpec.describe PracticeOperationCycleGenerationJob, type: :job do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:dark_org) { create(:organization) }

  around { |example| travel_to(Time.utc(2026, 12, 8, 2, 0, 0)) { example.run } }

  before { RlsDatabase.reset_isolated_runtime_cache! }

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def assignment!(org, name, category: "bookkeeping", **attributes)
    as_tax_staff(org) do
      client = TaxClient.create!(organization: org, client_type: "business", business_name: "#{name} Client")
      template = PracticeOperationTemplate.create!(organization: org, name: name, category: category, recurrence_type: "monthly")
      template.template_tasks.create!(organization: org, title: "Close the books")
      PracticeClientOperationAssignment.create!(organization: org, tax_client: client, template: template, **attributes)
    end
  end

  def cycles(org)
    as_tax_staff(org) { PracticeOperationCycle.for_organization(org).order(:id).to_a }
  end

  it "generates each eligible assignment's cycle once, in the Tax system scope, only where the workspace is on" do
    tax_workspace_on!(organization)
    eligible = assignment!(organization, "Monthly close")
    assignment!(organization, "Paused", is_active: false)
    assignment!(organization, "Manual only", auto_generate: false)
    assignment!(organization, "Ended", active_until: Date.new(2026, 11, 30))
    assignment!(organization, "Starts later", active_from: Date.new(2027, 1, 1))
    dark = assignment!(dark_org, "Dark close")

    described_class.perform_now
    generated = cycles(organization)
    expect(generated.map(&:practice_client_operation_assignment_id)).to eq([ eligible.id ])
    expect(generated.first).to have_attributes(generation_mode: "auto", generated_by_id: nil, category: "bookkeeping",
      period_key: "2026-12-01..2026-12-31")
    expect(cycles(dark_org)).to be_empty
    expect(as_tax_staff(dark_org) { PracticeClientOperationAssignment.find(dark.id).cycles.count }).to eq(0)

    described_class.perform_now
    expect(cycles(organization).size).to eq(1)

    scopes = TenantScope.as_tax_system(reason: "Read spec scope entries", actor: "spec") do
      TaxAuditLog.where(event_category: "system_scope", action: "practice_operation_cycle_auto_generation").to_a
    end
    expect(scopes.map(&:organization_id)).to eq([ organization.id, organization.id ])
    expect(scopes.map(&:actor_label).uniq).to eq([ described_class.name ])
    expect(payroll_audit_actions.grep(/operation/)).to be_empty
  end

  it "skips an archived client's assignment" do
    tax_workspace_on!(organization)
    archived = assignment!(organization, "Archived close")
    kept = assignment!(organization, "Kept close")
    actor = create(:user, organization: organization, company: nil, role: :tax_only)
    as_tax_staff(organization) { TaxClient.find(archived.tax_client_id).archive!(actor) }

    described_class.perform_now
    expect(cycles(organization).map(&:practice_client_operation_assignment_id)).to eq([ kept.id ])
  end

  it "keeps generating for the next organization when one fails, then raises once" do
    second_org = create(:organization)
    [ organization, second_org ].each { |org| tax_workspace_on!(org) }
    assignment!(organization, "First close")
    assignment!(second_org, "Second close")
    allow(PracticeOperationAutoGeneration).to receive(:run!).and_call_original
    allow(PracticeOperationAutoGeneration).to receive(:run!).with(organization_id: organization.id, date: anything)
      .and_raise(ActiveRecord::StatementInvalid, "boom")
    allow(Rails.error).to receive(:report).and_call_original

    expect { described_class.perform_now }
      .to raise_error(described_class::PartialFailure, /organizations #{organization.id}\z/)
    expect(cycles(organization)).to be_empty
    expect(cycles(second_org).size).to eq(1)
    expect(Rails.error).to have_received(:report)
      .with(an_instance_of(ActiveRecord::StatementInvalid), hash_including(context: hash_including(organization_id: organization.id)))
  end

  it "raises PartialFailure for retry when one assignment fails but its siblings succeed, then retries cleanly" do
    tax_workspace_on!(organization)
    failing = assignment!(organization, "Failing close")
    sibling = assignment!(organization, "Sibling close")
    allow(PracticeOperationCycleGenerator).to receive(:generate!).and_call_original
    allow(PracticeOperationCycleGenerator).to receive(:generate!)
      .with(hash_including(assignment: having_attributes(id: failing.id))).and_raise(ActiveRecord::StatementInvalid, "boom")
    allow(Rails.error).to receive(:report).and_call_original

    expect { described_class.perform_now }
      .to raise_error(described_class::PartialFailure, /organizations #{organization.id}\z/)
    expect(cycles(organization).map(&:practice_client_operation_assignment_id)).to eq([ sibling.id ])

    allow(PracticeOperationCycleGenerator).to receive(:generate!).and_call_original
    expect { described_class.perform_now }.not_to raise_error
    expect(cycles(organization).map(&:practice_client_operation_assignment_id)).to match_array([ failing.id, sibling.id ])
  end

  it "does nothing and needs no isolated runtime while no organization has the workspace on" do
    assignment!(dark_org, "Dark close")
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_call_original

    described_class.perform_now
    expect(RlsDatabase).not_to have_received(:verify_isolated_runtime!)
    expect(cycles(dark_org)).to be_empty
  end

  it "runs daily just after midnight ChST in production" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).dig("production", "generate_practice_operation_cycles")
    expect(schedule).to include("class" => described_class.name, "schedule" => "30 0 * * * Pacific/Guam")
  end

  it "fails closed when the isolated runtime isn't verified" do
    tax_workspace_on!(organization)
    assignment!(organization, "Monthly close")
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")

    expect { described_class.perform_now }.to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
    expect(cycles(organization)).to be_empty
  end
end
