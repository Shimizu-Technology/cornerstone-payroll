# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TaxConfigsController < BaseController
        include Auditable
        audit_actions :activate, :update_filing_status, :update_brackets
        before_action :require_admin!
        before_action :set_tax_config, only: [ :show, :update, :destroy, :activate, :audit_logs, :verify, :replace_withholding ]

        # GET /api/v1/admin/tax_configs
        def index
          @configs = AnnualTaxConfig.includes(
            filing_status_configs: :tax_brackets
          ).order(tax_year: :desc)

          render json: {
            tax_configs: @configs.map { |c| serialize_config(c) }
          }
        end

        # GET /api/v1/admin/tax_configs/:id
        def show
          render json: {
            tax_config: serialize_config(@config, include_brackets: true),
            previous_year: AnnualTaxConfig.for_year(@config.tax_year - 1)&.then { |previous| serialize_config(previous, include_brackets: true) }
          }
        end

        # POST /api/v1/admin/tax_configs
        # Creates a new tax year config, optionally copying from previous year
        def create
          if params[:copy_from_year]
            @config = AnnualTaxConfig.create_from_previous(
              params[:tax_year].to_i,
              source_year: params[:copy_from_year].to_i
            )
          else
            @config = AnnualTaxConfig.new(config_params)
            @config.save!
          end

          TaxConfigAuditLog.log_created(@config, user_id: current_user_id, ip_address: request.remote_ip)

          render json: {
            tax_config: serialize_config(@config, include_brackets: true),
            message: "Tax configuration for #{@config.tax_year} created successfully"
          }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/tax_configs/:id/verify
        def verify
          @config.with_lock do
            @config.verify!(actor: current_user, source_note: params[:source_note], reviewed_digest: params[:reviewed_digest])
            review = "verified: #{params[:source_note]}"
            review += " / review SHA-256: #{params[:reviewed_digest]}" if @config.worksheet_1a_year?
            TaxConfigAuditLog.log_updated(
              @config, field_name: "verification_status", old_value: "draft", new_value: review,
              user_id: current_user_id, ip_address: request.remote_ip
            )
          end
          render json: { tax_config: serialize_config(@config, include_brackets: true), message: "#{@config.tax_year} tax tables verified" }
        rescue AnnualTaxConfig::StaleReviewError => e
          render json: { error: e.message, code: "tax_configuration_changed" }, status: :conflict
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # Explicit replacement supports years seeded without unpublished tables.
        def replace_withholding
          tables = params.require(:filing_statuses)
          unless tables.is_a?(Array) && tables.size == 3 && tables.all?(ActionController::Parameters) &&
              tables.map { |table| table[:filing_status].to_s }.sort == FilingStatusConfig::FILING_STATUSES.sort
            raise ArgumentError, "Provide withholding tables for single, married and head_of_household"
          end
          @config.with_lock do
            require_editable_rules!

            tables.each do |table|
              filing = @config.filing_status_configs.find_or_initialize_by(filing_status: table[:filing_status])
              filing.update!(standard_deduction: table[:standard_deduction])
              replace_schedule!(filing, "standard", table[:brackets], worksheet: @config.worksheet_1a_year?)
              if @config.worksheet_1a_year?
                replace_schedule!(filing, "step2", table[:step2_brackets], worksheet: true)
              end
            end
            TaxConfigAuditLog.log_updated(@config, field_name: "withholding_tables", old_value: "previous tables", new_value: "draft replacement",
                                         user_id: current_user_id, ip_address: request.remote_ip)
          end
          render json: { tax_config: serialize_config(@config.reload, include_brackets: true), message: "Draft withholding tables saved; review and verify before payroll" }
        rescue ActionController::ParameterMissing, ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/tax_configs/:id
        def update
          updated = @config.with_lock do
            require_editable_rules!
            changes = track_changes(@config, config_params)
            next false unless @config.update(config_params)

            # Log each changed field
            changes.each do |field, (old_val, new_val)|
              TaxConfigAuditLog.log_updated(
                @config,
                field_name: field,
                old_value: old_val,
                new_value: new_val,
                user_id: current_user_id,
                ip_address: request.remote_ip
              )
            end

            true
          end
          if updated
            render json: {
              tax_config: serialize_config(@config, include_brackets: true),
              message: "Tax configuration updated"
            }
          else
            render json: { error: @config.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/tax_configs/:id
        def destroy
          @config.with_lock(requires_new: true) do
            raise ArgumentError, "Payroll already used the #{@config.tax_year} tax tables." if PayrollItem.exists?(annual_tax_config_id: @config.id)

            require_editable_rules!
            raise ArgumentError, "Cannot delete the active tax configuration" if @config.is_active

            @config.destroy!
          end
          render json: { message: "Tax configuration for #{@config.tax_year} deleted" }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::InvalidForeignKey
          # The foreign key also covers payroll items outside this request's
          # company scope and a reference written by concurrent payroll.
          render json: { error: "Payroll already used the #{@config.tax_year} tax tables." }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/tax_configs/:id/activate
        def activate
          old_active = AnnualTaxConfig.find_by(is_active: true)

          @config.activate!

          TaxConfigAuditLog.log_deactivated(old_active, user_id: current_user_id, ip_address: request.remote_ip) if old_active && old_active != @config
          TaxConfigAuditLog.log_activated(@config, user_id: current_user_id, ip_address: request.remote_ip)

          render json: {
            tax_config: serialize_config(@config),
            message: "#{@config.tax_year} is now the active tax configuration"
          }
        end

        # GET /api/v1/admin/tax_configs/:id/audit_logs
        def audit_logs
          logs = @config.audit_logs.order(created_at: :desc).limit(100)

          render json: {
            audit_logs: logs.map { |log| serialize_audit_log(log) }
          }
        end

        # PATCH /api/v1/admin/tax_configs/:id/filing_status/:filing_status
        def update_filing_status
          @config = AnnualTaxConfig.find(params[:id])
          fsc = @config.filing_status_configs.find_by!(filing_status: params[:filing_status])

          old_std_deduction = fsc.standard_deduction

          updated = @config.with_lock do
            require_editable_rules!
            fsc.update(filing_status_params)
          end
          if updated
            if old_std_deduction != fsc.standard_deduction
              TaxConfigAuditLog.log_updated(
                @config,
                field_name: "#{params[:filing_status]}_standard_deduction",
                old_value: old_std_deduction,
                new_value: fsc.standard_deduction,
                user_id: current_user_id,
                ip_address: request.remote_ip
              )
            end

            render json: {
              filing_status_config: serialize_filing_status(fsc),
              message: "Filing status config updated"
            }
          else
            render json: { error: fsc.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/tax_configs/:id/brackets/:filing_status
        def update_brackets
          @config = AnnualTaxConfig.find(params[:id])
          fsc = @config.filing_status_configs.find_by!(filing_status: params[:filing_status])

          @config.with_lock do
            require_editable_rules!
            params[:brackets].each do |bracket_data|
              bracket = fsc.tax_brackets.find_by!(bracket_order: bracket_data[:bracket_order])
              bracket.update!(
                min_income: bracket_data[:min_income],
                max_income: bracket_data[:max_income],
                rate: bracket_data[:rate]
              )
            end
          end

          TaxConfigAuditLog.log_updated(
            @config,
            field_name: "#{params[:filing_status]}_brackets",
            old_value: "multiple brackets",
            new_value: "updated",
            user_id: current_user_id,
            ip_address: request.remote_ip
          )

          render json: {
            filing_status_config: serialize_filing_status(fsc, include_brackets: true),
            message: "Tax brackets updated"
          }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def require_editable_rules!
          return unless @config.worksheet_1a_year?

          if @config.verified?
            raise ArgumentError, "Use the reviewed manifest import to replace verified Worksheet 1A rules"
          end
          if @config.withholding_source.present?
            raise ArgumentError, "Use the reviewed manifest import to revise imported Worksheet 1A rules"
          end
        end

        def replace_schedule!(filing, schedule, brackets, worksheet:)
          unless brackets.is_a?(Array) && brackets.size.between?(1, 100) &&
              brackets.all? { |row| row.is_a?(ActionController::Parameters) }
            raise ArgumentError, "Each filing status requires 1–100 #{schedule} brackets"
          end

          fields = worksheet ? TaxBracket::WORKSHEET_FIELDS : %w[min_income max_income rate]
          rows = brackets.map { |row| row.permit(*fields).to_h }
          filing.replace_schedule!(schedule, rows)
          valid = if worksheet
            Worksheet1a.complete_schedule?(filing.withholding_brackets(schedule).reload.map { |bracket| Worksheet1a.row(bracket) })
          else
            @config.complete_withholding?(filing)
          end
          raise ArgumentError, "Withholding brackets must cover all income without gaps and include all published worksheet values" unless valid
        end

        def set_tax_config
          @config = AnnualTaxConfig.includes(filing_status_configs: [ :tax_brackets, :step2_tax_brackets ]).find(params[:id])
        end

        def config_params
          params.permit(:tax_year, :ss_wage_base, :ss_rate, :medicare_rate,
                        :additional_medicare_rate, :additional_medicare_threshold,
                        :supplemental_flat_rate, :supplemental_mandatory_rate, :supplemental_mandatory_threshold)
        end

        def filing_status_params
          params.permit(:standard_deduction)
        end

        def track_changes(record, new_params)
          changes = {}
          new_params.each do |key, value|
            old_value = record.send(key)
            changes[key] = [ old_value, value ] if old_value.to_s != value.to_s
          end
          changes
        end

        def serialize_config(config, include_brackets: false)
          return serialize_config_values(config, include_brackets: false) unless include_brackets

          # All rule writers lock the year. Return the displayed values and their
          # review token from the same shared-lock snapshot.
          config.with_lock("FOR SHARE") { serialize_config_values(config, include_brackets: true) }
        end

        def serialize_config_values(config, include_brackets:)
          hold_message = AnnualTaxConfig.unverified_message(config.tax_year) unless AnnualTaxConfig.supported_withholding_year?(config.tax_year)
          payroll_hold_reason = config.withholding_hold_reason
          {
            id: config.id,
            tax_year: config.tax_year,
            ss_wage_base: config.ss_wage_base.to_f,
            ss_rate: config.ss_rate.to_f,
            medicare_rate: config.medicare_rate.to_f,
            additional_medicare_rate: config.additional_medicare_rate.to_f,
            additional_medicare_threshold: config.additional_medicare_threshold.to_f,
            # Decimal strings, so the rates and the money threshold stay exact.
            supplemental_flat_rate: config.supplemental_flat_rate.to_d.to_s("F"),
            supplemental_mandatory_rate: config.supplemental_mandatory_rate.to_d.to_s("F"),
            supplemental_mandatory_threshold: config.supplemental_mandatory_threshold.to_d.to_s("F"),
            is_active: config.is_active,
            usable_for_payroll: payroll_hold_reason.nil?,
            payroll_hold_reason: payroll_hold_reason,
            can_delete: !config.is_active && (!config.worksheet_1a_year? || (!config.verified? && config.withholding_source.blank?)),
            verification_status: config.verification_status,
            verification_hold_message: hold_message,
            verified_by: config.verified_by,
            verified_at: config.verified_at,
            source_references: config.source_references,
            withholding_source: config.withholding_source,
            final_worksheet_1a: include_brackets && config.worksheet_1a_year? ? config.final_worksheet_1a? : nil,
            review_digest: include_brackets ? config.review_digest : nil,
            created_at: config.created_at,
            updated_at: config.updated_at,
            filing_statuses: config.filing_status_configs.map { |fsc| serialize_filing_status(fsc, include_brackets: include_brackets) }
          }
        end

        def serialize_filing_status(fsc, include_brackets: false)
          data = {
            id: fsc.id,
            filing_status: fsc.filing_status,
            standard_deduction: fsc.standard_deduction.to_f
          }

          if include_brackets
            data[:brackets] = fsc.tax_brackets.map { |b| serialize_bracket(b) }
            if fsc.annual_tax_config.worksheet_1a_year?
              data[:step2_brackets] = fsc.step2_tax_brackets.map { |b| serialize_bracket(b) }
            end
          end

          data
        end

        def serialize_bracket(bracket)
          {
            id: bracket.id,
            bracket_order: bracket.schedule_order,
            base_tax: bracket.base_tax&.to_f,
            excess_threshold: bracket.excess_threshold&.to_f,
            min_income: bracket.min_income.to_f,
            max_income: bracket.max_income&.to_f,
            rate: bracket.rate.to_f,
            rate_percent: (bracket.rate * 100).round(1)
          }
        end

        def serialize_audit_log(log)
          {
            id: log.id,
            action: log.action,
            field_name: log.field_name,
            old_value: log.old_value,
            new_value: log.new_value,
            user_id: log.user_id,
            ip_address: log.ip_address,
            created_at: log.created_at
          }
        end
      end
    end
  end
end
