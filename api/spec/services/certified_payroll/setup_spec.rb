# frozen_string_literal: true

require "rails_helper"

# The write layer behind the certified payroll setup screens (CP-0.3).
RSpec.describe CertifiedPayroll::Setup do
  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: "super_admin") }
  let(:attrs) { { code: "GU20260002", name: "NDAA Building", contractor_role: "prime" } }

  def open_switch!
    CompanyModuleSwitch.create!(company: company, key: key, turned_on_at: Time.current, turned_on_by: actor)
  end

  it "refuses every write while the switch is off and writes nothing" do
    expect { described_class.create_project!(company: company, actor: actor, attrs: attrs) }
      .to raise_error(ModuleSwitch::Off, described_class::OFF_MESSAGE)
    expect { described_class.create_classification!(company: company, actor: actor, attrs: { code: "C", name: "C" }) }
      .to raise_error(ModuleSwitch::Off)
    expect([ CertifiedPayrollProject.count, CertifiedPayrollClassification.count, AuditLog.where("action LIKE 'certified_payroll%'").count ])
      .to eq([ 0, 0, 0 ])
  end

  it "runs the access recheck after the locks and before any write, and refuses when it fails" do
    open_switch!
    order = []
    allow(ModuleSwitch).to receive(:with_open_locks).and_wrap_original do |original, *args, **options, &block|
      order << :locks
      expect(args.second).to eq([ key ])
      expect(options).to include(company_lock: "FOR NO KEY UPDATE")
      original.call(*args, **options, &block)
    end

    described_class.create_project!(company: company, actor: actor, attrs: attrs, revalidate: -> { order << :revalidate })
    expect(order).to eq(%i[locks revalidate])

    expect do
      described_class.create_project!(company: company, actor: actor, attrs: attrs.merge(code: "B"), revalidate: -> { raise "access changed" })
    end.to raise_error("access changed")
    expect(CertifiedPayrollProject.pluck(:code)).to eq([ "GU20260002" ])
  end

  it "rolls the record back when the audit row can't be written" do
    open_switch!
    allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit unavailable")

    expect { described_class.create_project!(company: company, actor: actor, attrs: attrs) }
      .to raise_error(ActiveRecord::StatementInvalid, /audit unavailable/)
    expect(CertifiedPayrollProject.count).to eq(0)
  end

  it "ignores attributes it doesn't own, so a request can't set the company, creator or archive stamps" do
    open_switch!
    other = create(:company)
    project = described_class.create_project!(company: company, actor: actor, attrs: attrs.merge(
      company_id: other.id, created_by_user_id: 0, archived_at: Time.current, id: 9_999
    ))

    expect(project).to have_attributes(company_id: company.id, created_by_user_id: actor.id, archived_at: nil)
    expect(project.id).not_to eq(9_999)
  end

  it "audits a status change with its before and after values" do
    open_switch!
    project = described_class.create_project!(company: company, actor: actor, attrs: attrs)
    described_class.update_project!(project: project, actor: actor, attrs: { status: "completed" })

    log = AuditLog.where(action: "certified_payroll_project#update").sole
    expect(log.metadata).to include("changed_fields" => [ "status" ], "before_values" => { "status" => "active" }, "after_values" => { "status" => "completed" })
  end

  it "rejects an unknown status" do
    open_switch!
    project = described_class.create_project!(company: company, actor: actor, attrs: attrs)
    expect { described_class.update_project!(project: project, actor: actor, attrs: { status: "deleted" }) }
      .to raise_error(described_class::Invalid, /Status must be one of/)
  end

  it "reads string-keyed attributes the same as symbol-keyed ones, including status and regime changes" do
    open_switch!
    project = described_class.create_project!(company: company, actor: actor, attrs: attrs.stringify_keys)
    expect(project.code).to eq("GU20260002")

    described_class.update_project!(project: project, actor: actor, attrs: { "status" => "completed" })
    expect(project.reload.status).to eq("completed")

    load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    regime = described_class.add_regime!(project: project, actor: actor,
      attrs: { "regime_key" => "govguam_5gca_5801", "effective_on" => "2026-01-02", "paid_holidays_per_year_required" => "12" })
    expect(regime.paid_holidays_per_year_required).to eq(12)
    expect { described_class.update_regime!(regime: regime, actor: actor, attrs: { "regime_key" => "govguam_ch55" }) }
      .to raise_error(described_class::Invalid, /keeps its regime/)
  end

  it "defaults a layer's paid holidays from the rule library, even when it began before the first version, and refuses to guess without one" do
    open_switch!
    project = described_class.create_project!(company: company, actor: actor, attrs: attrs)
    load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")

    old = described_class.add_regime!(project: project, actor: actor, attrs: { regime_key: "govguam_5gca_5801", effective_on: "2024-01-02" })
    expect(old.paid_holidays_per_year_required).to eq(10)

    allow(CertifiedPayroll::Rules).to receive(:for).and_raise(CertifiedPayroll::Rules::NotFound, "no version")
    expect { described_class.add_regime!(project: project, actor: actor, attrs: { regime_key: "govguam_ch55", effective_on: "2026-02-01" }) }
      .to raise_error(described_class::Invalid, /no govguam_ch55 version/)
  end
end
