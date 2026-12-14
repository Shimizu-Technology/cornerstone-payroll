# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.1: the Certified Payroll add-on and
# its payroll.certified_payroll parent switch, demo-only until release.
RSpec.describe "Certified payroll module switch" do
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: "super_admin") }
  let(:demo) { create_live_demo_company(organization: organization) }
  let(:now) { Time.zone.parse("2026-12-12 01:00:00 UTC") }
  let(:checks) do
    {
      "pay_schedule" => "Weekly schedule confirmed", "workweek" => "Monday to Sunday",
      "certifying_official" => "Demo official with two-step sign-in", "demo_script" => "Rehearsal passed"
    }
  end

  around { |example| travel_to(now) { example.run } }

  def fresh_claims
    { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
  end

  def turn_on(target, session_claims: fresh_claims)
    ModuleSwitch.turn_on!(target, key, actor: actor, expected_id: nil, checks: checks, session_claims: session_claims)
  end

  it "is a real company add-on that owns the switch" do
    definition = PlatformModuleCatalog.module_definition("company.certified_payroll")
    expect(definition).to include(scope: :company, kind: :addon)
    expect(definition).not_to have_key(:placeholder)
    expect(definition).not_to have_key(:requires)
    expect(PlatformModuleCatalog.owning_module(key)).to eq("company.certified_payroll")
    expect(PlatformPlanCatalog::COMPANY_ADDON_KEYS).to include("company.certified_payroll")

    entry = PlatformModuleCatalog.as_json_catalog.fetch(:modules).find { |item| item[:key] == "company.certified_payroll" }
    expect(entry).to include(placeholder: false, switch_keys: [ key ])
  end

  it "registers the parent switch with its label, note, checks and second factor" do
    expect(ModuleSwitch::KEYS).to include(key)
    expect(ModuleSwitch::PARENTS).not_to have_key(key)
    expect(ModuleSwitch::LABELS.fetch(key)).to eq("Certified payroll")
    expect(ModuleSwitch::NOTES.fetch(key)).to eq("Not usable yet: screens arrive in follow-up releases.")
    expect(ModuleSwitch::CHECKS.fetch(key).keys).to eq(%w[pay_schedule workweek certifying_official demo_script])
    expect(ModuleSwitch::SECOND_FACTOR_KEYS).to include(key)
    # CP-1.3a (CALCULATION_DESIGN.md D5, §2.2): approve and commit lock it first.
    expect(ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS.first).to eq(key)
  end

  it "refuses a real company with its own blocker and leaves the phone clock blocker word for word" do
    expect(ModuleSwitch.demo_only_blocker(key)).to eq("Certified payroll is available for demo companies only until release.")
    expect(ModuleSwitch.demo_only_blocker("timekeeping.phone_clock"))
      .to eq("Phone clock is available for demo companies only during Phase 1.")

    expect { turn_on(company) }.to raise_error(ModuleSwitch::Invalid, ModuleSwitch.demo_only_blocker(key))
    expect { ModuleSwitch.turn_on!(company, "timekeeping.phone_clock", actor: actor, expected_id: nil) }
      .to raise_error(ModuleSwitch::Invalid, ModuleSwitch.demo_only_blocker("timekeeping.phone_clock"))

    # A stray row on a real company still reads as off.
    CompanyModuleSwitch.create!(company: company, key: key, turned_on_at: now, turned_on_by: actor)
    expect(ModuleSwitch.on?(company, key)).to be(false)
  end

  it "needs a fresh second factor on a demo company" do
    expect { turn_on(demo, session_claims: nil) }.to raise_error(ModuleSwitch::StepUpRequired, /Certified payroll/)
    expect { turn_on(demo, session_claims: fresh_claims.merge("fva" => [ 0, -1 ])) }
      .to raise_error(ModuleSwitch::StepUpRequired)
    expect(CompanyModuleSwitch.where(company: demo, key: key)).to be_empty

    expect(turn_on(demo)).to be_open
    expect(ModuleSwitch.on?(demo, key)).to be(true)
  end

  it "returns module_not_entitled for an enforced company without the add-on" do
    assigner = PlatformEntitlements::InitialAssigner.new(actor: actor, reason: "Assign the spec plan")
    assigner.assign_company!(company: demo, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])

    expect { turn_on(demo) }.to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error|
      expect(error.as_json).to include(code: "module_not_entitled", module_key: "company.certified_payroll", switch_key: key)
    }

    assigner.assign_company!(company: demo, plan_key: "base", enforcement_mode: "enforced",
      addon_module_keys: %w[company.certified_payroll])
    expect(turn_on(demo)).to be_open
  end
end
