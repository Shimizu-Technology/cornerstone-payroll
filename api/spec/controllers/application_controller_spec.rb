# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationController do
  let(:controller_class) do
    Class.new(described_class) do
      def self.controller_path
        "api/v1/admin/client_documents"
      end

      public :set_current_context, :authorized_company_organization_id
    end
  end

  let(:controller) { controller_class.new }
  let(:request_double) do
    instance_double(
      ActionDispatch::Request,
      request_id: "req-auth-org-test",
      remote_ip: "127.0.0.1",
      user_agent: "RSpec",
      get?: false,
      head?: false,
      headers: {}
    )
  end

  before do
    allow(controller).to receive(:request).and_return(request_double)
  end

  after do
    Current.reset
  end

  describe "#authorized_company_organization_id" do
    it "captures the selected company's pre-action organization when auth_disabled? is true even if the fallback non-super_admin user belongs to another organization" do
      fallback_org = create(:organization)
      fallback_company = create(:company, organization: fallback_org)
      fallback_admin = create(:user, company: fallback_company, organization: fallback_org, role: "org_admin")

      selected_org = create(:organization)
      selected_company = create(:company, organization: selected_org)
      transferred_org = create(:organization)

      allow(controller).to receive(:auth_disabled?).and_return(true)
      allow(controller).to receive(:current_user).and_return(fallback_admin)
      allow(controller).to receive(:current_company_id).and_return(selected_company.id)

      controller.set_current_context

      expect(controller.authorized_company_organization_id).to eq(selected_org.id)
      expect(controller.authorized_company_organization_id).not_to eq(fallback_admin.organization_id)

      Company.where(id: selected_company.id).update_all(organization_id: transferred_org.id)
      expect(controller.authorized_company_organization_id).to eq(selected_org.id)
    end

    it "uses the authenticated non-super_admin user's organization when auth is enabled" do
      user_org = create(:organization)
      user_company = create(:company, organization: user_org)
      staff = create(:user, company: user_company, organization: user_org, role: "accountant")

      other_org = create(:organization)
      other_company = create(:company, organization: other_org)

      allow(controller).to receive(:auth_disabled?).and_return(false)
      allow(controller).to receive(:current_user).and_return(staff)
      allow(controller).to receive(:current_company_id).and_return(other_company.id)

      controller.set_current_context

      expect(controller.authorized_company_organization_id).to eq(user_org.id)
    end

    it "skips eager pre-action org resolution on GET/HEAD requests and for non-User test doubles" do
      get_request = instance_double(
        ActionDispatch::Request,
        request_id: "req-get-test",
        remote_ip: "127.0.0.1",
        user_agent: "RSpec",
        get?: true,
        head?: false,
        headers: {}
      )
      allow(controller).to receive(:request).and_return(get_request)
      allow(controller).to receive(:auth_disabled?).and_return(true)
      allow(controller).to receive(:current_user).and_return(nil)
      expect(controller).not_to receive(:resolve_authorized_company_organization_id)

      controller.set_current_context

      post_request = instance_double(
        ActionDispatch::Request,
        request_id: "req-double-test",
        remote_ip: "127.0.0.1",
        user_agent: "RSpec",
        get?: false,
        head?: false,
        headers: {}
      )
      double_user = instance_double(User, super_admin?: true)
      allow(controller).to receive(:request).and_return(post_request)
      allow(controller).to receive(:current_user).and_return(double_user)
      expect(controller).not_to receive(:resolve_authorized_company_organization_id)

      controller.set_current_context
    end
  end
end
