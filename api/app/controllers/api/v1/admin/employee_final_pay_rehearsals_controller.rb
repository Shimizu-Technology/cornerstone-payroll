# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Final pay rehearsal for a separated worker (p3.11): calculation from time
      # earned before separation, timely delivery evidence and the disputed-wage
      # record. Dark-gated to demo companies with the phone clock on. Nothing
      # here pays anyone.
      class EmployeeFinalPayRehearsalsController < BaseController
        include FinalPayRehearsalAccess

        # GET /api/v1/admin/employees/:employee_id/final_pay_rehearsals
        def index
          skip_default_audit_log!
          ensure_enabled!
          rehearsals = TimekeepingFinalPayRehearsal.where(company_id: current_company_id, employee_id: params[:employee_id])
            .order(:id)
          render json: { final_pay_rehearsals: rehearsals.map { |row| Timekeeping::FinalPayRehearsal.present(row) } }
        end

        # GET /api/v1/admin/employees/:employee_id/final_pay_rehearsals/:id
        def show
          skip_default_audit_log!
          ensure_enabled!
          render json: { final_pay_rehearsal: Timekeeping::FinalPayRehearsal.present(find_rehearsal!, events: true) }
        end

        # POST /api/v1/admin/employees/:employee_id/final_pay_rehearsals
        def create
          skip_default_audit_log!
          result = rehearsal_service.create!(employee_id: params[:employee_id], pay_period_id: params[:pay_period_id],
            separation_kind: params[:separation_kind], notice_given_at: params[:notice_given_at])
          render json: { replayed: result.replayed, final_pay_rehearsal: present(result.rehearsal) },
            status: result.replayed ? :ok : :created
        end

        # POST .../:id/delivery
        def delivery
          skip_default_audit_log!
          render json: { final_pay_rehearsal: present(rehearsal_service.record_delivery!(rehearsal_id: params[:id],
            method: params[:method], delivered_at: params[:delivered_at], reference: params[:reference],
            proof_reference: params[:proof_reference])) }
        end

        # POST .../:id/dispute
        def dispute
          skip_default_audit_log!
          render json: { final_pay_rehearsal: present(rehearsal_service.open_dispute!(rehearsal_id: params[:id],
            total_claimed_cents: params[:total_claimed_cents], conceded_amount_cents: params[:conceded_amount_cents],
            unconditional: params[:unconditional], release_required: params[:release_required])) }
        end

        # POST .../:id/notices
        def notices
          skip_default_audit_log!
          render json: { final_pay_rehearsal: present(rehearsal_service.record_notice!(rehearsal_id: params[:id],
            recipient: params[:recipient], recorded_at: params[:recorded_at], reference: params[:reference])) }
        end

        # POST .../:id/conceded_payment
        def conceded_payment
          skip_default_audit_log!
          render json: { final_pay_rehearsal: present(rehearsal_service.record_conceded_payment!(rehearsal_id: params[:id],
            amount_cents: params[:amount_cents], method: params[:method], delivered_at: params[:delivered_at],
            reference: params[:reference], unconditional: params[:unconditional], release_required: params[:release_required],
            proof_reference: params[:proof_reference])) }
        end

        # POST .../:id/resolution
        def resolution
          skip_default_audit_log!
          render json: { final_pay_rehearsal: present(rehearsal_service.resolve!(rehearsal_id: params[:id],
            resolution_kind: params[:resolution_kind], note: params[:note], reference: params[:reference])) }
        end

        private

        def present(rehearsal)
          Timekeeping::FinalPayRehearsal.present(rehearsal.reload, events: true)
        end

        def ensure_enabled!
          return if Timekeeping::FinalPayRehearsal.enabled_for?(current_company)

          raise Timekeeping::FinalPayRehearsal::Error.new("module_switched_off",
            "Final pay rehearsal is switched off for this company.", status: :not_found)
        end

        def find_rehearsal!
          TimekeepingFinalPayRehearsal.where(company_id: current_company_id, employee_id: params[:employee_id])
            .find_by(id: params[:id]) or
            raise Timekeeping::FinalPayRehearsal::Error.new("rehearsal_not_found", "Final pay rehearsal not found.", status: :not_found)
        end
      end
    end
  end
end
