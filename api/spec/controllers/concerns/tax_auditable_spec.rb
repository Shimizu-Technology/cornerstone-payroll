# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxAuditable, type: :controller do
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:user) { TenantScope.as_system(reason: "Create a Tax staff user") { create(:user, company: create(:company, organization: organization)) } }

  before { request.headers["X-Spec-User"] = user.id.to_s }

  def entries
    TenantScope.as_tax_system(reason: "Read controller audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  def expect_unavailable
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => TaxAuditable::UNAVAILABLE[:error], "code" => "tax_audit_unavailable")
    expect(response.body).not_to include("Taxpayer")
    TaxAuditable::WITHHELD_HEADERS.each { |header| expect(response.headers[header]).to be_nil, header }
    expect(response.headers["Cache-Control"]).to eq("no-store")
  end

  describe "explicit scopes inside actions" do
    controller(ActionController::API) do
      include TaxAuditable

      # Stands in for ApplicationController#set_current_context.
      before_action do
        Current.user = User.find_by(id: request.headers["X-Spec-User"]) if request.headers["X-Spec-User"]
        @tax_audit_organization_id = params[:organization_id].presence&.to_i
      end
      around_action :with_tax_staff_scope, only: %i[index signed_redirect]

      def index
        tax_audit("read", resource_type: "TaxReturn", resource_id: "42", metadata: { password: "never-logged" })
        render json: { taxpayer: "Taxpayer data" }
      end

      # The action's own scope has closed before the deferred entry is written.
      def deferred_after_own_scope
        TenantScope.with_tax_staff(@tax_audit_organization_id) do
          tax_audit("read")
          render json: { taxpayer: "Taxpayer data" }
        end
      end

      def download
        TenantScope.with_tax_staff(@tax_audit_organization_id) do
          record_tax_audit!("download", resource_type: "TaxDocument", resource_id: params[:document_id],
            organization_id: params[:audit_organization_id].presence&.to_i || @tax_audit_organization_id)
          send_data "Taxpayer document", filename: "return.pdf", type: "application/pdf"
        end
      end

      def signed_redirect
        tax_audit("download", resource_type: "TaxDocument", resource_id: "doc-9")
        redirect_to "https://signed.example/file", allow_other_host: true
      end

      def update
        organization = Organization.find(@tax_audit_organization_id)
        TenantScope.with_tax_staff(@tax_audit_organization_id) do
          ActiveRecord::Base.transaction do
            organization.update!(name: params[:name])
            record_tax_audit!("mutation", resource: organization,
              organization_id: params[:audit_organization_id].presence&.to_i || @tax_audit_organization_id)
          end
        end
        render json: { name: organization.name }
      end

      def deferred_mutation
        tax_audit(params[:category])
        head :ok
      end

      def audited_twice
        tax_audit("read")
        tax_audit("export")
        head :ok
      end

      def read_then_denied
        tax_audit("read")
        render_tax_denied(:forbidden, reason: "grant_revoked")
      end

      def forbidden_before_scope
        render_tax_denied(:forbidden, reason: "no_tax_staff_grant")
      end

      def missing_in_scope
        TenantScope.with_tax_staff(@tax_audit_organization_id) do
          render_tax_denied(:not_found, event_category: "read", resource_type: "TaxClient", resource_id: params[:client_id])
        end
      end

      private

      def with_tax_staff_scope(&)
        TenantScope.with_tax_staff(@tax_audit_organization_id, &)
      end
    end

    before do
      routes.draw do
        get "index" => "anonymous#index"
        get "deferred_after_own_scope" => "anonymous#deferred_after_own_scope"
        get "download" => "anonymous#download"
        get "signed_redirect" => "anonymous#signed_redirect"
        patch "update" => "anonymous#update"
        get "deferred_mutation" => "anonymous#deferred_mutation"
        get "audited_twice" => "anonymous#audited_twice"
        get "read_then_denied" => "anonymous#read_then_denied"
        get "forbidden_before_scope" => "anonymous#forbidden_before_scope"
        get "missing_in_scope" => "anonymous#missing_in_scope"
      end
    end

    it "includes cleanly in an ActionController::API controller without Payroll's scope or audit concerns" do
      expect(controller.class.ancestors).not_to include(CompanyRlsScoped, Auditable)
      expect(controller.class.ancestors).to include(TaxAuditable)
    end

    it "audits a successful read after rendering, with the actor, request and redacted metadata" do
      get :index, params: { organization_id: organization.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("taxpayer" => "Taxpayer data")
      expect(entries).to contain_exactly(have_attributes(
        organization_id: organization.id, actor_type: "staff", actor_user_id: user.id, event_category: "read",
        action: "anonymous#index", outcome: "success", http_status: 200, resource_type: "TaxReturn", resource_id: "42",
        metadata: { "password" => TaxAuditLog::REDACTED }
      ))
      expect(entries.first).to have_attributes(ip_address: "0.0.0.0", user_agent: "Rails Testing")
    end

    it "discards the rendered body for a 503 when the deferred write fails" do
      allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "database unavailable")
      expect(Rails.error).to receive(:report).with(instance_of(ActiveRecord::StatementInvalid), hash_including(handled: true))

      get :index, params: { organization_id: organization.id }

      expect_unavailable
    end

    it "fails closed when a deferred success entry outlives the action's own scope" do
      get :deferred_after_own_scope, params: { organization_id: organization.id }

      expect_unavailable
      expect(entries).to be_empty
    end

    it "withholds a signed redirect's Location when its audit write fails" do
      get :signed_redirect, params: { organization_id: organization.id }
      expect(response).to have_http_status(:found)
      expect(entries).to contain_exactly(have_attributes(event_category: "download", outcome: "success", http_status: 302))

      allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "database unavailable")
      get :signed_redirect, params: { organization_id: organization.id }

      expect_unavailable
      expect(response.headers["Location"]).to be_nil
    end

    it "audits a download inside the Tax scope before sending it, and withholds it when the write fails" do
      get :download, params: { organization_id: organization.id, document_id: "doc-1" }

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("Taxpayer document")
      expect(entries).to contain_exactly(have_attributes(organization_id: organization.id, event_category: "download",
        outcome: "success", resource_id: "doc-1"))

      # PostgreSQL refuses an entry for another organization inside the scope.
      get :download, params: { organization_id: organization.id, document_id: "doc-2", audit_organization_id: other_organization.id }

      expect_unavailable
      expect(entries.map(&:resource_id)).to eq(%w[doc-1])
    end

    it "rolls a mutation back when PostgreSQL refuses its audit write inside the transaction" do
      patch :update, params: { organization_id: organization.id, name: "Audited Name" }
      expect(response).to have_http_status(:ok)
      expect(entries).to contain_exactly(have_attributes(event_category: "mutation", resource_type: "Organization",
        resource_id: organization.id.to_s, outcome: "success"))

      # A real 42501: the entry names another organization inside the scope.
      patch :update, params: { organization_id: organization.id, name: "Unaudited Name", audit_organization_id: other_organization.id }

      expect_unavailable
      expect(organization.reload.name).to eq("Audited Name")
      expect(entries.size).to eq(1)
    end

    it "refuses deferred mutation and upload entries and a second deferred entry" do
      %w[mutation upload].each do |category|
        expect { get :deferred_mutation, params: { category: category } }
          .to raise_error(ArgumentError, /record_tax_audit! inside its transaction/)
      end
      expect { get :audited_twice }.to raise_error(ArgumentError, /already called/)
    end

    it "records a denial once even after a deferred entry" do
      get :read_then_denied, params: { organization_id: organization.id }

      expect(response).to have_http_status(:forbidden)
      expect(entries).to contain_exactly(have_attributes(event_category: "security", outcome: "denied", reason: "grant_revoked"))
    end

    it "records denials before and inside a Tax scope and still returns 403 and 404" do
      get :forbidden_before_scope, params: { organization_id: organization.id }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => "Forbidden")

      get :missing_in_scope, params: { organization_id: organization.id, client_id: "77" }
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("error" => "Not found")

      # A denial whose organization is unknown is still recorded, with none.
      get :forbidden_before_scope
      expect(response).to have_http_status(:forbidden)

      expect(entries).to match([
        have_attributes(organization_id: organization.id, event_category: "security", outcome: "denied", http_status: 403,
          reason: "no_tax_staff_grant", action: "anonymous#forbidden_before_scope"),
        have_attributes(organization_id: organization.id, event_category: "read", outcome: "denied", http_status: 404,
          resource_type: "TaxClient", resource_id: "77"),
        have_attributes(organization_id: nil, outcome: "denied", http_status: 403)
      ])
    end

    it "fails a denial closed with a 503, never a 500 or the data, when its audit write fails" do
      allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "database unavailable")

      get :forbidden_before_scope, params: { organization_id: organization.id }
      expect_unavailable

      get :missing_in_scope, params: { organization_id: organization.id, client_id: "77" }
      expect_unavailable
    end

    it "records an anonymous actor when nobody is signed in" do
      request.headers["X-Spec-User"] = nil
      get :forbidden_before_scope, params: { organization_id: organization.id }

      expect(entries).to contain_exactly(have_attributes(actor_type: "anonymous", actor_user_id: nil, outcome: "denied"))
    end
  end

  # A Tax base controller that includes the concern before declaring its scope
  # callback, so the scope's around_action is the inner one.
  describe "a base controller's around_action scope declared after the include" do
    controller(ActionController::API) do
      include TaxAuditable

      before_action do
        Current.user = User.find_by(id: request.headers["X-Spec-User"]) if request.headers["X-Spec-User"]
        @tax_audit_organization_id = params[:organization_id].to_i
      end
      around_action :with_tax_staff_scope

      def index
        tax_audit("read", organization_id: params[:audit_organization_id].presence&.to_i || @tax_audit_organization_id)
        render json: { taxpayer: "Taxpayer data", scope: TenantScope.current&.mode }
      end

      def show
        tax_audit("read", resource_type: "TaxClient", resource_id: params[:id])
        raise ActiveRecord::RecordNotFound, "TaxClient not found"
      end

      private

      def with_tax_staff_scope(&)
        TenantScope.with_tax_staff(@tax_audit_organization_id, &)
      end
    end

    before do
      routes.draw do
        get "index" => "anonymous#index"
        get "show/:id" => "anonymous#show"
      end
    end

    it "writes the deferred entry inside the Tax scope" do
      modes = []
      allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **args|
        modes << TenantScope.current&.mode if args[:event_category] == "read"
        original.call(**args)
      end

      get :index, params: { organization_id: organization.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("scope" => "tax_staff")
      expect(modes).to eq(%w[tax_staff])
      expect(entries).to contain_exactly(have_attributes(organization_id: organization.id, outcome: "success", http_status: 200))
    end

    it "fails closed on PostgreSQL's 42501 for another organization inside the scope" do
      get :index, params: { organization_id: organization.id, audit_organization_id: other_organization.id }

      expect_unavailable
      expect(entries).to be_empty
    end

    it "records a 404 denial for RecordNotFound before re-raising it" do
      expect { get :show, params: { organization_id: organization.id, id: "55" } }.to raise_error(ActiveRecord::RecordNotFound)

      expect(entries).to contain_exactly(have_attributes(organization_id: organization.id, event_category: "read",
        outcome: "denied", http_status: 404, resource_type: "TaxClient", resource_id: "55"))
    end
  end
end
