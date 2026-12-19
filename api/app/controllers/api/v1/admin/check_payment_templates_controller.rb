# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Saved starting points for recurring standalone payments (Checks &
      # payments Phase D). Listing and prefilling need payroll operations;
      # creating, editing, deactivating and reactivating need client check
      # settings access (StaffRolePolicy). Prefill only reads: it creates no
      # payment and reserves no check number.
      class CheckPaymentTemplatesController < BaseController
        class InvalidLockVersion < StandardError
          attr_reader :code

          def initialize(message, code: nil)
            @code = code
            super(message)
          end
        end

        rescue_from InvalidLockVersion do |error|
          payload = { errors: [ error.message ] }
          payload[:code] = error.code if error.code
          render json: payload, status: :unprocessable_entity
        end

        rescue_from ActiveRecord::StaleObjectError do
          render_stale_template
        end

        before_action :set_template, only: %i[update deactivate reactivate prefill]
        # Real changes are audited explicitly under the client's organization.
        # A no-op (an unchanged update, a repeated deactivate or
        # reactivate) changes nothing, and the generic request audit would file
        # the client's names under the actor's organization, so skip it.
        before_action :skip_default_audit_log!, only: %i[create update deactivate reactivate]

        # A client that moves organization mid-save (CheckWriteLock::OrganizationChanged)
        # gets ApplicationController's refresh-and-retry conflict; nothing is saved.

        # GET /api/v1/admin/check_payment_templates
        def index
          templates = CheckPaymentTemplate.where(company_id: current_company_id).includes(:check_payee).ordered
          templates = templates.active unless params[:include_inactive] == "true"

          render json: {
            check_payment_templates: templates.map { |template| template_payload(template) },
            memo_placeholders: CheckPaymentTemplate::MEMO_TOKENS.keys,
            can_manage: can_manage?
          }
        end

        # POST /api/v1/admin/check_payment_templates
        def create
          template = CheckPaymentTemplate.transaction do
            lock_company_and_revalidate_write_access!
            template = CheckPaymentTemplate.new(template_attributes.merge(company_id: current_company_id,
              created_by_user: current_user, updated_by_user: current_user))
            template.save!
            audit!(template, "check_payment_templates.created", fields: template_fields(template))
            template
          end

          render json: { check_payment_template: template_payload(template) }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render_invalid(e.record)
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Name is already used by another template" ] }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/check_payment_templates/:id
        def update
          CheckPaymentTemplate.transaction do
            lock_company_and_revalidate_write_access!
            expected_lock_version = expected_lock_version_param(:check_payment_template)
            @template.lock!
            raise ActiveRecord::StaleObjectError.new(@template, "update") if @template.lock_version != expected_lock_version

            @template.assign_attributes(template_attributes)
            changes = @template.changes_to_save.except("updated_by_user_id", "updated_at", "lock_version")
            # An unchanged save writes nothing: no new editor, no timestamp, no version bump.
            if changes.any?
              @template.updated_by_user = current_user
              @template.save!
              audit!(@template, "check_payment_templates.updated", changes: changes)
            end
          end

          render json: { check_payment_template: template_payload(@template) }
        rescue ActiveRecord::RecordInvalid => e
          render_invalid(e.record)
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Name is already used by another template" ] }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/check_payment_templates/:id/deactivate
        def deactivate
          CheckPaymentTemplate.transaction do
            lock_company_and_revalidate_write_access!
            expected_lock_version = expected_lock_version_param(:check_payment_template)
            @template.lock!
            raise ActiveRecord::StaleObjectError.new(@template, "deactivate") if @template.lock_version != expected_lock_version

            if @template.active?
              @template.update!(active: false, deactivated_at: Time.current, updated_by_user: current_user)
              audit!(@template, "check_payment_templates.deactivated")
            end
          end

          render json: { check_payment_template: template_payload(@template) }
        end

        # POST /api/v1/admin/check_payment_templates/:id/reactivate
        def reactivate
          CheckPaymentTemplate.transaction do
            lock_company_and_revalidate_write_access!
            expected_lock_version = expected_lock_version_param(:check_payment_template)
            @template.lock!
            raise ActiveRecord::StaleObjectError.new(@template, "reactivate") if @template.lock_version != expected_lock_version

            unless @template.active?
              # Lock the payee too, so it can't be deactivated meanwhile.
              @template.check_payee.lock!
              @template.update!(active: true, deactivated_at: nil, updated_by_user: current_user)
              audit!(@template, "check_payment_templates.reactivated")
            end
          end

          render json: { check_payment_template: template_payload(@template) }
        rescue ActiveRecord::RecordInvalid => e
          render_invalid(e.record)
        end

        # GET /api/v1/admin/check_payment_templates/:id/prefill
        # Optional tax_year with tax_month or tax_quarter; without them the
        # period defaults to the last full month, quarter or year.
        def prefill
          period = params.permit(:tax_year, :tax_month, :tax_quarter).to_h.symbolize_keys
          render json: { prefill: @template.prefill(**period) }
        rescue ArgumentError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        private

        def set_template
          @template = CheckPaymentTemplate.where(company_id: current_company_id).includes(:check_payee).find_by(id: params[:id])
          render json: { error: "Template not found" }, status: :not_found unless @template
        end

        # The payee must be one of this company's saved payees. It is locked
        # so a concurrent deactivation can't leave an active template on an
        # inactive payee; the composite foreign key backs this up.
        def template_attributes
          attrs = params.require(:check_payment_template)
            .permit(:name, :check_payee_id, :check_type, :payment_period_type, :memo_pattern, :default_description).to_h
          if attrs.key?("check_payee_id")
            payee = CheckPayee.where(company_id: current_company_id).lock.find_by(id: attrs.delete("check_payee_id"))
            raise ActiveRecord::RecordInvalid, invalid_payee_record unless payee

            attrs["check_payee"] = payee
          elsif @template&.check_payee
            @template.check_payee.lock!
          end
          attrs
        end

        def invalid_payee_record
          CheckPaymentTemplate.new.tap { |record| record.errors.add(:check_payee, "must be one of this client's saved payees") }
        end

        # The check write lock first (organization FOR KEY SHARE, then the
        # company), the order every check writer and an organization transfer
        # use, so an audited write here can't deadlock with a transfer that
        # holds the organization. Then reload the company and revalidate, so
        # a workspace sealed, archived or otherwise changed after the
        # request's first authorization is seen here. Company before payee or
        # template, the same order the seeder uses.
        def lock_company_and_revalidate_write_access!
          raise CompanyWriteAccessChanged unless current_company

          CheckWriteLock.lock!(company_id: current_company.id)
          current_company.reload
          revalidate_current_company_write_access!
        end

        # True only when a write would be allowed: the capability and, on a
        # practice copy, the workspace's write rules (a read-only copy says no).
        def can_manage?
          !Current.view_as_grant &&
            StaffRolePolicy.allowed?(current_user, :manage_client_check_settings, company: current_company) &&
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: current_company, request_method: "PATCH",
              capability: :manage_client_check_settings)
        end

        def template_fields(template)
          template.attributes.slice("name", "check_payee_id", "check_type", "payment_period_type", "memo_pattern", "default_description")
        end

        def template_payload(template)
          example = CheckPaymentTemplate.default_period(template.payment_period_type)
          {
            id: template.id,
            name: template.name,
            check_payee_id: template.check_payee_id,
            payee_name: template.check_payee.name,
            payee_active: template.check_payee.active,
            check_type: template.check_type,
            payment_period_type: template.payment_period_type,
            memo_pattern: template.memo_pattern,
            memo_example: template.render_memo(**example),
            default_description: template.default_description,
            active: template.active,
            deactivated_at: template.deactivated_at&.iso8601,
            lock_version: template.lock_version,
            created_at: template.created_at.iso8601,
            updated_at: template.updated_at.iso8601
          }
        end

        def expected_lock_version_param(nested_key = nil)
          nested = nested_key && params[nested_key].respond_to?(:key?) ? params[nested_key] : nil
          raw = if nested&.key?(:lock_version)
            nested[:lock_version]
          elsif params.key?(:lock_version)
            params[:lock_version]
          end
          parse_expected_lock_version!(raw)
        end

        def parse_expected_lock_version!(raw)
          if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
            raise InvalidLockVersion.new("Refresh and try again: this request is missing the record's current version.",
              code: "lock_version_required")
          end

          case raw
          when Integer
            raise InvalidLockVersion, "Lock version must be a whole number zero or greater." if raw.negative?

            raw
          when String
            raise InvalidLockVersion, "Lock version must be a whole number zero or greater." unless raw.match?(/\A\d+\z/)

            raw.to_i
          else
            raise InvalidLockVersion, "Lock version must be a whole number zero or greater."
          end
        end

        def render_stale_template
          latest = ActiveRecord::Base.uncached do
            CheckPaymentTemplate.where(company_id: current_company_id).includes(:check_payee).find_by(id: @template&.id)
          end
          payload = {
            error: "Someone else changed this payment template since you opened it. Nothing was saved. Review the latest saved details before trying again.",
            code: "stale_object"
          }
          payload[:check_payment_template] = template_payload(latest) if latest
          render json: payload, status: :conflict
        end

        def render_invalid(record)
          render json: { errors: record.errors.full_messages }, status: :unprocessable_entity
        end

        def audit!(template, action, **metadata)
          AuditLog.record!(organization_id: current_company.organization_id, company_id: current_company_id,
            action: action, record_type: "CheckPaymentTemplate",
            record_id: template.id, subject_name: template.name, metadata: metadata)
        end
      end
    end
  end
end
