# frozen_string_literal: true

require "rails_helper"

# p3.03 (#876): under enforced row-level security as the runtime role, one
# company's location policy and site pins are invisible from another
# company's scope, and the clock payload reads only its own company's rules.
RSpec.describe "Timekeeping location rules RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org) { create(:organization, slug: "loc-rls-org-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company("a") }
  let!(:company_b) { demo_company("b") }
  let!(:admin) { create(:user, role: :org_admin, organization: org, company: company_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def demo_company(key)
    create(:company,
      organization: org,
      name: "Location RLS Demo #{key.upcase}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "loc-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "loc-rls-#{key}" })
  end

  def pinned_rules!(company, enforcement)
    TenantScope.with_company(company.id) do
      site = TimekeepingSite.create!(company: company, name: "Yard", created_by_user: admin, latitude: 13.47, longitude: 144.75,
        geofence_radius_meters: 200, location_set_at: Time.current, location_set_by_user: admin)
      TimekeepingLocationPolicy.create!(company: company, enforcement: enforcement, unavailable_action: "block", updated_by_user: admin)
      site
    end
  end

  it "keeps each company's policy and pins inside its own scope" do
    site_a = pinned_rules!(company_a, "require")
    pinned_rules!(company_b, "flag")

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingLocationPolicy.pluck(:company_id)).to eq([ company_b.id ])
      expect(TimekeepingSite.find_by(id: site_a.id)).to be_nil
      expect(Timekeeping::SiteLocationRules.clock_payload(company_a)).to be_nil
      expect(Timekeeping::SiteLocationRules.clock_payload(company_b)).to include("enforcement" => "flag")
      expect do
        TimekeepingLocationPolicy.create!(company: company_a, enforcement: "off", unavailable_action: "block", updated_by_user: admin)
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    TenantScope.with_company(company_a.id) do
      expect(Timekeeping::SiteLocationRules.clock_payload(company_a)).to include("enforcement" => "require", "pinned_site_ids" => [ site_a.id.to_s ])
    end
  end
end
