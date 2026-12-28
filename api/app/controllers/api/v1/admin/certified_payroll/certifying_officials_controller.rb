# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # A company's certifying officials (docs/certified-payroll/BUILD_PLAN.md
        # CP-1.7): the people who may sign its weekly certified payrolls'
        # Statement of Compliance. Dark with the rest of certified payroll.
        # Writes go through ::CertifiedPayroll::CertifyingOfficials, which
        # re-checks the switch under lock and audit-logs each change.
        class CertifyingOfficialsController < BaseController
          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ]) do
              officials = CertifiedPayrollCertifyingOfficial.where(company_id: current_company.id).includes(:user, :designated_by, :revoked_by)
                .order(Arel.sql("revoked_at IS NOT NULL"), :designated_at).to_a
              render json: {
                officials: officials.map { |official| official_json(official) },
                # People who could be designated: they can run payroll for this company.
                candidates: candidates.map { |user| { id: user.id, name: user.name } }
              }
            end
          end

          # user_id, title, phone, email.
          def create
            official = ::CertifiedPayroll::CertifyingOfficials.designate!(company: current_company, actor: current_user,
              attrs: params.permit(:user_id, :title, :phone, :email).to_h, session_claims: @clerk_token_payload, revalidate: revalidate)
            render json: { official: official_json(official) }, status: :created
          end

          # Revokes the designation; it is kept on record.
          def destroy
            official = CertifiedPayrollCertifyingOfficial.where(company_id: current_company.id).find(params[:id])
            official = ::CertifiedPayroll::CertifyingOfficials.revoke!(official: official, actor: current_user, revalidate: revalidate)
            render json: { official: official_json(official) }
          end

          private

          CANDIDATE_LIMIT = 500

          # Only roles that can hold payroll_operations (it can't be delegated, so the role list is exact) are read, with
          # what eligibility checks preloaded; eligibility is filtered before the cap, so other logins can't crowd out
          # payroll staff. Read-only: eligible? never deactivates a closed practice login.
          def candidates
            eligible = []
            User.active.where(organization_id: current_company.organization_id, role: StaffRolePolicy::CAPABILITY_ROLES.fetch(:payroll_operations))
              .preload(organization: :companies, company_assignments: :company).order(:name, :id).each do |user|
              eligible << user if ::CertifiedPayroll::CertifyingOfficials.eligible?(current_company, user)
              break if eligible.size >= CANDIDATE_LIMIT
            end
            eligible
          end

          def official_json(official)
            {
              id: official.id, user_id: official.user_id, name: official.user.name, title: official.title, phone: official.phone,
              email: official.email, active: official.active?, designated_at: official.designated_at.iso8601,
              designated_by_name: official.designated_by&.name, revoked_at: official.revoked_at&.iso8601,
              revoked_by_name: official.revoked_by&.name, is_you: official.user_id == current_user.id
            }
          end
        end
      end
    end
  end
end
