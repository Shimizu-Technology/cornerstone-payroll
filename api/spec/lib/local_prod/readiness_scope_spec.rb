# frozen_string_literal: true

require "rails_helper"

# ops/local-prod/readiness.rb (run by smoke.sh) checks only the employee-app
# employers ops/local-prod/fixtures.lock lists. Another demo company, such as
# the office, is never checked, so it can't fail smoke.
RSpec.describe "ops/local-prod/readiness.rb" do
  let(:script) { Rails.root.parent.join("ops/local-prod/readiness.rb") }
  let(:organization) { create(:organization, demo: true) }
  let!(:kitchen) { create_live_demo_company(organization: organization, name: "Harbor Finch Kitchen", fixture_key: DemoCompany::Roster::KITCHEN, subdomain_slug: "harborfinch") }
  let!(:catering) do
    create_live_demo_company(organization: organization, name: "Harbor Finch Catering", fixture_key: DemoCompany::Roster::CATERING, subdomain_slug: "harborfinch-catering")
  end
  let!(:office) { create_live_demo_company(organization: organization, name: "Cornerstone Payroll Local Office", fixture_key: "cornerstone-office") }

  def check(key, status) = EmployeeAppSwitch::Readiness::Check.new(key: key, name: key, status: status, detail: nil)

  def readiness_for(company, status, mfa: "passed")
    instance_double(EmployeeAppSwitch::Readiness, platform_checks: [ check("api_ping", status), check("mfa", mfa) ], counsel_checks: {})
  end

  def run_script
    status = nil
    output = capture_stdout do
      load script
    rescue SystemExit => e
      status = e.status
    end
    [ status, output ]
  end

  def capture_stdout
    previous = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = previous
  end

  it "checks Kitchen and Catering only; a failing unlisted demo company (the office) doesn't fail smoke" do
    allow(EmployeeAppSwitch::Readiness).to receive(:new) do |company:|
      readiness_for(company, company.id == office.id ? "failed" : "passed")
    end

    status, output = run_script

    expect(status).to eq(0)
    expect(EmployeeAppSwitch::Readiness).not_to have_received(:new).with(company: office)
    expect(output.lines.grep(/\AREADINESS /).map { |line| JSON.parse(line.delete_prefix("READINESS "))["company"] })
      .to eq(%w[harborfinch harborfinch-catering])
  end

  it "fails when a listed employer fails" do
    allow(EmployeeAppSwitch::Readiness).to receive(:new) do |company:|
      readiness_for(company, company.id == catering.id ? "failed" : "passed")
    end

    expect(run_script.first).to eq(1)
  end

  it "fails when a listed employer's mfa check is waived (MFA is enforced in the mirror)" do
    allow(EmployeeAppSwitch::Readiness).to receive(:new) do |company:|
      readiness_for(company, "passed", mfa: company.id == kitchen.id ? "waived" : "passed")
    end

    expect(run_script.first).to eq(1)
  end

  it "fails when a listed employer is missing" do
    TenantScope.as_system(reason: "Remove a fixture employer for the test") { catering.update_columns(active: false) }

    status, = run_script
    expect(status).to eq(1)
  end
end
