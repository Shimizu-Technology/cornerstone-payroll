# frozen_string_literal: true

require "rails_helper"

RSpec.describe ModuleSwitch do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:key) { "hr.checklists" }

  def turn_on(key: self.key, expected_id: nil, **)
    described_class.turn_on!(company, key, actor: actor, expected_id: expected_id, **)
  end

  def turn_off(activation, reason: "Pause rollout")
    described_class.turn_off!(company, activation.key, actor: actor, expected_id: activation.id, reason: reason)
  end

  it "tracks distinct same-Guam-day activation windows and rejects jobs pinned to A after B opens" do
    before_a = Time.utc(2026, 12, 1, 17)
    a_start = before_a + 1.hour
    a_stop = a_start + 1.hour
    gap = a_stop + 1.hour
    b_start = gap + 1.hour
    a = travel_to(a_start) { turn_on }
    inside_a = a_start + 30.minutes
    job_activation_id = described_class.with_open!(company, key, &:id)
    travel_to(a_stop) { turn_off(a) }
    expect { described_class.with_open!(company, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
    b = travel_to(b_start) { turn_on(expected_id: a.id, catch_up_from: "2026-12-02") }

    expect([ a_start, a_stop, b_start ].map { |time| PayrollBusinessClock.date_for(time) }.uniq).to eq([ Date.new(2026, 12, 2) ])
    expect(b.id).not_to eq(a.id)
    expect(b.catch_up_from).to eq(Date.new(2026, 12, 2))
    expect(a.reload).to have_attributes(turned_on_at: a_start, turned_off_at: a_stop, off_reason: "Pause rollout")
    times = [ before_a, inside_a, gap, b_start + 30.minutes ]
    expect(times.filter { |time| time >= a.turned_on_at && time < a.turned_off_at }).to eq([ inside_a ])
    expect(times.filter { |time| time >= b.turned_on_at }).to eq([ b_start + 30.minutes ])
    expect(described_class.with_open!(company, key) { |open| :write if open.id == job_activation_id }).to be_nil
    expect(CompanyModuleSwitch.where(company: company).count).to eq(2)
  end

  it "lets existing operations proceed with the switch off and propagates block results when on" do
    saved = []
    CompanyModuleSwitch.transaction do
      saved << :legacy_write
      expect(described_class.with_open_or_skip(company, key) { saved << :extra }).to be_nil
    end
    expect(saved).to eq([ :legacy_write ])
    activation = turn_on
    expect(described_class.with_open_or_skip(company, key, &:id)).to eq(activation.id)
  end

  it "closes children together with the parent and retains independently gated modules" do
    parent = turn_on
    child = turn_on(key: "hr.checklists.client_view", checks: { "staff_script" => "Passed rehearsal" })
    independent = turn_on(key: "hr.w4_summary")
    expect { turn_off(parent) }.to change(AuditLog.where(action: "module_switch#turned_off"), :count).by(2)
    expect(child.reload).to have_attributes(turned_off_at: parent.reload.turned_off_at, turned_off_by_id: actor.id,
      off_reason: "Parent hr.checklists turned off: Pause rollout")
    expect(independent.reload).to be_open
    expect(child.checks).to eq([ { "key" => "staff_script", "label" => "Staff checklist walkthrough passed for this client",
      "result" => "Passed rehearsal" } ])
    turn_on(expected_id: parent.id)
    expect(described_class.on?(company, child.key)).to be(false)
  end

  it "rejects missing checks and opening a child without its parent" do
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /Turn on Staff checklists first/)
    turn_on
    expect { turn_on(key: "hr.checklists.client_view") }.to raise_error(described_class::Invalid, /each readiness check/)
    expect { turn_on(key: "hr.pto_handoff") }.to raise_error(described_class::Invalid, /payroll PTO/)
  end

  it "verifies a real active credential type on the server before turning on hr.credentials" do
    turn_on

    # Zero credential types: refused even if caller supplies a typed attestation.
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)
    expect { turn_on(key: "hr.credentials", checks: { "credential_type" => "Typed bypass" }) }
      .to raise_error(described_class::Invalid, /active credential type/)

    # Another company's active credential type does not satisfy this company's readiness check.
    other_company = create(:company)
    other_actor = create(:user, company: other_company, role: "org_admin")
    EmployeeCredentials::Manager.create_type!(
      company: other_company, actor: other_actor, attrs: { name: "Foreign Health Cert" }
    )
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)

    # Archived-only credential types do not satisfy the check.
    archived = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "Old Permit" }
    )
    EmployeeCredentials::Manager.update_type!(
      credential_type: archived, actor: actor, attrs: { status: "archived" }
    )
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)

    # Creating an active credential type while off creates no tasks or notifications and unlocks turn-on.
    active = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "DPHSS Health Certificate" }
    )
    expect(EmployeeHrTask.where(company: company)).to be_empty
    expect(PortalNotificationEvent.where(company: company)).to be_empty

    activation = turn_on(key: "hr.credentials")
    expect(activation).to be_open
    expect(activation.checks).to contain_exactly(include(
      "key" => "credential_type",
      "label" => "At least one active credential type defined",
      "result" => "1 active type: DPHSS Health Certificate",
      "credential_type_ids" => [ active.id ]
    ))
  end

  it "refuses edits and deletion of activation history at the database boundary" do
    activation = turn_on
    expect do
      CompanyModuleSwitch.transaction(requires_new: true) { activation.update_columns(checks: [ "changed" ]) }
    end.to raise_error(ActiveRecord::StatementInvalid, /closed once/)
    turn_off(activation.reload)
    expect do
      CompanyModuleSwitch.transaction(requires_new: true) { activation.delete }
    end.to raise_error(ActiveRecord::StatementInvalid, /must be retained/)
  end

  it "keeps practice copies off even if a row was copied into one" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: company, migration_rehearsal_status: "ready")
    create(:user, company: practice, role: "org_admin").tap do |practice_actor|
      CompanyModuleSwitch.create!(company: practice, key: key, turned_on_at: Time.current, turned_on_by: practice_actor)
    end
    expect(described_class.on?(practice, key)).to be(false)
    expect(described_class.with_open_or_skip(practice, key) { raise "unexpected write" }).to be_nil
    expect { described_class.with_open!(practice, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
  end
end
