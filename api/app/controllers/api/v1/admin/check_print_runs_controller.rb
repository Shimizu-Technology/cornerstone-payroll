# frozen_string_literal: true

require "digest"

module Api
  module V1
    module Admin
      class CheckPrintRunsController < BaseController
        before_action :set_pay_period, only: [ :queue, :index, :create ]
        before_action :set_run, only: [ :pdf ]

        def queue
          render json: CheckPrintQueueService.new(pay_period: @pay_period, actor: current_user).call
        rescue ArgumentError => e
          render json: { error: e.message }, status: :conflict
        end

        def index
          runs = @pay_period.check_print_runs
            .includes(:company, :created_by, :confirmed_by, :pay_period)
            .order(generated_at: :desc, id: :desc)
            .limit(50)
          confirmation_states = CheckPrintRunHistoryVerifier.new(runs: runs).call

          render json: {
            check_print_runs: runs.map do |run|
              run_payload(run, confirmation_state: confirmation_states.fetch(run.id))
            end
          }
        end

        def create
          run = CheckPrintRunGenerationService.new(
            pay_period: @pay_period,
            actor: current_user,
            payroll_item_ids: params[:payroll_item_ids],
            non_employee_check_ids: params[:non_employee_check_ids],
            starting_slot: params[:starting_slot],
            printer_profile_id: params[:printer_profile_id],
            printer_profile_lock_version: params[:printer_profile_lock_version],
            ip_address: request.remote_ip
          ).call

          render json: { check_print_run: run_payload(run) }, status: :created
        rescue ArgumentError, CheckPrintRunGenerationService::InvalidSelectionError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue PdfUnicodeFont::UnprintableName => e
          render json: { error: e.message, code: "unprintable_name" }, status: :unprocessable_entity
        rescue StandardError => e
          Rails.logger.error(
            "[check_print_runs#create] pay_period=#{@pay_period&.id} request_id=#{request.request_id} " \
            "#{e.class}: #{e.message}"
          )
          render json: {
            error: "The check package could not be generated. No checks were prepared. Please try again."
          }, status: :service_unavailable
        end

        def pdf
          # p5.04: a package holding a detached AIRE check is served only after locked verification.
          return send_detached_package if Timekeeping::Retirement::DetachedCheckCorrectionGate.flag_on? &&
            Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.print_run_applies?(@run)

          ids = @run.manifest.select { |entry| entry["source_type"] == "payroll_item" }.map { |entry| entry["source_id"] }
          # One native-time verification under the release fence covers the
          # whole package (p2.10).
          CheckPrintRun.transaction do
            PayrollSourceFreshness.fence_release!(@run.pay_period) do
              PayrollItem.where(id: ids, company_id: current_company_id).each do |item|
                item.ensure_financial_source_payment_ready! unless item.voided?
              end
            end
          end
          if @run.prepared?
            state, issue = CheckPrintRunHistoryVerifier.new(runs: [ @run ]).call.fetch(@run.id)
            return render json: { error: issue }, status: :conflict if state == "outdated"
          elsif !@run.confirmed?
            CheckPrintRunSelectionVerifier.new(run: @run).call
          end

          data = R2StorageService.new.download(@run.storage_key)
          return render json: { error: "The generated check package is unavailable" }, status: :not_found unless data
          unless data.bytesize == @run.byte_size && Digest::SHA256.hexdigest(data) == @run.sha256
            return render json: { error: "The generated check package failed its integrity check" }, status: :unprocessable_entity
          end

          send_data data,
                    filename: @run.filename,
                    type: "application/pdf",
                    disposition: params[:disposition] == "attachment" ? "attachment" : "inline"
        rescue ArgumentError, PayrollSourceFreshness::Error => e
          render json: { error: e.message }, status: :conflict
        rescue CheckPrintRunSelectionVerifier::StaleSelectionError => e
          render json: { error: e.message }, status: :conflict
        rescue StandardError => e
          Rails.logger.error(
            "[check_print_runs#pdf] run=#{@run&.id} request_id=#{request.request_id} " \
            "#{e.class}: #{e.message}"
          )
          render json: {
            error: "The generated check package could not be downloaded. Please try again."
          }, status: :service_unavailable
        end

        private

        # The stored bytes are read and integrity-checked first, outside any
        # lock. Then, in one transaction, the check write lock before the
        # release fence, and every paycheck in the manifest verified against
        # its locked row; the bytes are sent only after that passes.
        def send_detached_package
          if @run.prepared?
            state, issue = CheckPrintRunHistoryVerifier.new(runs: [ @run ]).call.fetch(@run.id)
            return render json: { error: issue }, status: :conflict if state == "outdated"
          elsif !@run.confirmed?
            CheckPrintRunSelectionVerifier.new(run: @run).call
          end

          data = R2StorageService.new.download(@run.storage_key)
          return render json: { error: "The generated check package is unavailable" }, status: :not_found unless data
          unless data.bytesize == @run.byte_size && Digest::SHA256.hexdigest(data) == @run.sha256
            return render json: { error: "The generated check package failed its integrity check" }, status: :unprocessable_entity
          end

          policy = Timekeeping::Retirement::DetachedInstrumentRetirementPolicy
          ids = policy.print_run_item_ids(@run)
          CheckPrintRun.transaction do
            CheckWriteLock.lock!(company_id: @run.company_id, pay_period_ids: [ @run.pay_period_id ])
            PayrollSourceFreshness.fence_release!(@run.pay_period) do
              PayrollItem.where(id: ids, company_id: current_company_id).order(:id).each do |item|
                item.ensure_financial_source_payment_ready! unless item.voided?
              end
              policy.verify_print_run!(@run)
            end
          end

          send_data data,
                    filename: @run.filename,
                    type: "application/pdf",
                    disposition: params[:disposition] == "attachment" ? "attachment" : "inline"
        end

        def set_pay_period
          @pay_period = PayPeriod.where(company_id: current_company_id).find(params[:pay_period_id])
        end

        def set_run
          @run = CheckPrintRun.where(company_id: current_company_id).find(params[:id])
        end

        def audit_pay_period_id
          @pay_period&.id || @run&.pay_period_id
        end

        def audit_record_metadata(_record)
          return {} unless action_name == "pdf" && @run

          {
            package_number: @run.package_number,
            access_type: params[:disposition] == "attachment" ? "download" : "view"
          }
        end

        def run_payload(run, confirmation_state: nil)
          confirmation_state, confirmation_issue = confirmation_state || confirmation_state_for(run)
          {
            id: run.id,
            pay_period_id: run.pay_period_id,
            status: run.status,
            check_stock_type: run.check_stock_type,
            printer_profile_id: run.printer_profile_id,
            printer_profile_name: run.calibration_snapshot["printer_profile_name"],
            printer_profile_lock_version: run.calibration_snapshot["printer_profile_lock_version"],
            calibration_digest: run.calibration_snapshot["calibration_digest"],
            starting_slot: run.starting_slot,
            selected_count: run.selected_count,
            manifest: run.manifest,
            filename: run.filename,
            sha256: run.sha256,
            byte_size: run.byte_size,
            generated_at: run.generated_at,
            confirmed_at: run.confirmed_at,
            created_by_id: run.created_by_id,
            created_by_name: run.created_by&.name,
            confirmed_by_id: run.confirmed_by_id,
            confirmed_by_name: run.confirmed_by&.name,
            confirmation_state: confirmation_state,
            confirmation_issue: confirmation_issue
          }
        end

        def confirmation_state_for(run)
          return [ "confirmed", nil ] if run.confirmed?
          return [ "prepared", nil ] if run.prepared?

          CheckPrintRunSelectionVerifier.new(run: run).call
          [ "legacy", "This package predates automatic preparation. Generate a new package to prepare these checks." ]
        rescue CheckPrintRunSelectionVerifier::StaleSelectionError => e
          [ "outdated", e.message ]
        end
      end
    end
  end
end
