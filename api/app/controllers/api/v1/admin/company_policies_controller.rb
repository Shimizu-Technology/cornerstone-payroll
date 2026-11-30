# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompanyPoliciesController < BaseController
        include CompanyPolicyActions

        def create
          policy, version = CompanyPolicies::Manager.create_with_initial_version!(
            company: current_company,
            actor: current_user,
            policy_attrs: policy_params,
            version_attrs: version_params
          ) { revalidate_current_company_write_access! }

          render json: serialize_policy(policy.reload, names: { current_user.id => current_user.name }, ack_counts: { version.id => 0 }),
            status: :created
        end

        def update
          policy = CompanyPolicy.where(company_id: current_company_id).find(params[:id])
          updated = CompanyPolicies::Manager.update_policy!(
            policy: policy,
            actor: current_user,
            attrs: policy_params
          ) { revalidate_current_company_write_access! }

          versions = updated.versions.to_a
          names = User.where(id: versions.map(&:published_by_id).uniq).pluck(:id, :name).to_h
          ack_counts = versions.any? ? PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: versions.map(&:id)).group(:company_policy_version_id).count : {}
          render json: serialize_policy(updated, names: names, ack_counts: ack_counts)
        end

        def publish_version
          policy = CompanyPolicy.where(company_id: current_company_id).find(params[:id])
          CompanyPolicies::Manager.publish_version!(
            policy: policy,
            actor: current_user,
            version_attrs: version_params
          ) { revalidate_current_company_write_access! }

          policy.reload
          versions = policy.versions.to_a
          names = User.where(id: versions.map(&:published_by_id).uniq).pluck(:id, :name).to_h
          ack_counts = PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: versions.map(&:id)).group(:company_policy_version_id).count
          render json: serialize_policy(policy, names: names, ack_counts: ack_counts), status: :created
        end

        private

        def client_audience?
          false
        end

        def can_manage_policies?(active)
          active && !Current.view_as_grant &&
            StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
        end

        def policy_params
          permitted = params.permit(:title, :owner_party, :ack_due_days, :status).to_h.symbolize_keys
          if params.key?(:audience_rule)
            raw = params[:audience_rule]
            permitted[:audience_rule] = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
          end
          permitted
        end

        def version_params
          params.permit(:version_label, :effective_on, :summary, :master_copy_location, :requires_reacknowledgment)
            .to_h.symbolize_keys
        end
      end
    end
  end
end
