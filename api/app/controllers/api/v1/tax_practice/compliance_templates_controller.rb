# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Editable, versioned Tax compliance templates (p4.01):
      # - Tax staff (any active Tax staff grant) may read active/effective
      #   templates via index/show when collecting consents.
      # - Tax admins only may create drafts, edit drafts, publish versions
      #   (validated by TaxComplianceTemplateLinter), and delete drafts.
      # - Published (active) and superseded templates are immutable and cannot
      #   be edited or deleted (409 Conflict).
      class ComplianceTemplatesController < BaseController
        before_action :require_tax_admin!, only: %i[create update publish destroy]

        # GET /api/v1/tax_practice/compliance_templates
        def index
          key_filter = params[:template_key].to_s.strip.downcase.presence
          if key_filter && !TaxComplianceTemplate::TEMPLATE_KEYS.include?(key_filter)
            return render_tax_refused(code: "tax_compliance_template_invalid", resource_type: "TaxComplianceTemplate",
              error: "Unknown compliance template key")
          end

          keys = key_filter ? [ key_filter ] : TaxComplianceTemplate::TEMPLATE_KEYS
          records = TaxComplianceTemplate.for_organization(tax_organization)
          records = records.where(template_key: key_filter) if key_filter
          records = records.where(status: "active") unless current_tax_grant&.admin?
          all_records = records.ordered.to_a
          active_by_key = all_records.select(&:active?).index_by(&:template_key)

          effective = keys.map do |key|
            active_by_key[key] || TaxComplianceTemplate.builtin_default_for(organization: tax_organization, template_key: key)
          end

          tax_audit("read", resource_type: "TaxComplianceTemplate",
            metadata: { template_key: key_filter }.compact)
          render json: {
            effective_templates: effective.map { |template| serialize(template) },
            templates: all_records.map { |template| serialize(template) },
            template_keys: TaxComplianceTemplate::TEMPLATE_KEYS
          }
        end

        # GET /api/v1/tax_practice/compliance_templates/:id
        def show
          key = params[:id].to_s.strip.downcase
          if TaxComplianceTemplate::TEMPLATE_KEYS.include?(key)
            template = TaxComplianceTemplate.effective_for(organization: tax_organization, template_key: key)
            tax_audit("read", resource_type: "TaxComplianceTemplate",
              resource_id: template.id,
              metadata: { template_key: template.template_key, source: template.source })
            return render json: { compliance_template: serialize(template) }
          end

          template = find_tax_record!(TaxComplianceTemplate, params[:id])
          return unless template
          unless current_tax_grant&.admin? || template.active?
            return render_tax_denied(:forbidden, reason: "Only Tax Practice admins can read draft or superseded compliance templates", code: "tax_admin_required")
          end

          tax_audit("read", resource: template, metadata: { template_key: template.template_key, status: template.status })
          render json: { compliance_template: serialize(template) }
        end

        # POST /api/v1/tax_practice/compliance_templates
        def create
          attributes = create_params
          publish_now = truthy_param?(params[:publish]) || truthy_param?(params.dig(:compliance_template, :publish))
          template = TaxComplianceTemplate.new(attributes.merge(
            organization: tax_organization,
            status: "draft",
            created_by: current_user
          ))

          TaxComplianceTemplate.transaction do
            template.save!
            if publish_now
              template.publish!(actor: current_user, change_note: attributes[:change_note]) do |published, metadata|
                record_tax_audit!("mutation", resource: published, metadata: metadata)
              end
            else
              record_tax_audit!("mutation", resource: template,
                metadata: {
                  template_key: template.template_key,
                  version: template.version,
                  status: template.status,
                  body_sha256: template.body_sha256
                })
            end
          end

          render json: { compliance_template: serialize(template) }, status: :created
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_compliance_template_invalid", record: error.record,
            metadata: { template_key: template.template_key }.compact)
        rescue ActiveRecord::RecordNotUnique
          template.errors.add(:version, "has already been taken for this template")
          render_tax_refused(code: "tax_compliance_template_invalid", record: template,
            metadata: { template_key: template.template_key }.compact)
        end

        # PATCH /api/v1/tax_practice/compliance_templates/:id
        def update
          template = find_tax_record!(TaxComplianceTemplate, params[:id])
          return unless template
          return render_immutable!(template, "Only draft compliance templates can be edited. Create a new version instead.") unless template.draft?

          immutable = false
          changed = TaxComplianceTemplate.transaction do
            template.lock!
            unless template.draft?
              immutable = true
              raise ActiveRecord::Rollback
            end

            template.assign_attributes(update_params)
            raise ActiveRecord::Rollback unless template.changed?

            template.save!
            record_tax_audit!("mutation", resource: template,
              metadata: {
                template_key: template.template_key,
                version: template.version,
                changed_fields: (template.saved_changes.keys - %w[id updated_at created_at]).sort
              })
            true
          end
          if immutable
            return render_immutable!(template, "Only draft compliance templates can be edited. Create a new version instead.")
          end

          unless changed
            tax_audit("read", resource: template, metadata: { unchanged: true })
          end
          render json: { compliance_template: serialize(template) }
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_compliance_template_invalid", record: error.record,
            metadata: { template_key: template.template_key })
        rescue ActiveRecord::RecordNotUnique
          template.errors.add(:version, "has already been taken for this template")
          render_tax_refused(code: "tax_compliance_template_invalid", record: template,
            metadata: { template_key: template.template_key })
        end

        # POST /api/v1/tax_practice/compliance_templates/:id/publish
        def publish
          template = find_tax_record!(TaxComplianceTemplate, params[:id])
          return unless template
          return render_immutable!(template, "Only draft compliance templates can be published.", code: "tax_compliance_template_not_draft") unless template.draft?

          note = params[:change_note]
          note = params.dig(:compliance_template, :change_note) if note.nil? && params[:compliance_template].respond_to?(:[])

          template.publish!(actor: current_user, change_note: note) do |published, metadata|
            record_tax_audit!("mutation", resource: published, metadata: metadata)
          end
          render json: { compliance_template: serialize(template) }
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "tax_compliance_template_invalid", record: error.record,
            metadata: { template_key: template.template_key })
        rescue ActiveRecord::RecordNotUnique
          template.errors.add(:status, "another version was published concurrently")
          render_tax_refused(code: "tax_compliance_template_invalid", record: template,
            metadata: { template_key: template.template_key })
        end

        # DELETE /api/v1/tax_practice/compliance_templates/:id
        def destroy
          template = find_tax_record!(TaxComplianceTemplate, params[:id])
          return unless template
          return render_immutable!(template, "Published or superseded compliance templates cannot be deleted.") unless template.draft?

          immutable = false
          TaxComplianceTemplate.transaction do
            template.lock!
            unless template.draft?
              immutable = true
              raise ActiveRecord::Rollback
            end

            metadata = { template_key: template.template_key, version: template.version, deleted: true }
            template.destroy!
            record_tax_audit!("mutation", resource_type: "TaxComplianceTemplate", resource_id: template.id, metadata: metadata)
          end
          if immutable
            return render_immutable!(template, "Published or superseded compliance templates cannot be deleted.")
          end

          head :no_content
        end

        private

        def create_params
          params.require(:compliance_template).permit(:template_key, :version, :title, :body_text, :default_expiry_days, :change_note)
        end

        def update_params
          params.require(:compliance_template).permit(:version, :title, :body_text, :default_expiry_days, :change_note)
        end

        def truthy_param?(value)
          value == true || value.to_s.strip.downcase == "true"
        end

        def render_immutable!(template, message, code: "tax_compliance_template_immutable")
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: template, reason: message,
            metadata: { code: code, template_key: template.template_key, status: template.status })
          render json: { error: message, code: code, status: template.status }, status: :conflict
        end

        def serialize(template)
          {
            id: template.id,
            source: template.source,
            template_key: template.template_key,
            consent_kind: template.consent_kind,
            version: template.version,
            status: template.status,
            title: template.title,
            body_text: template.body_text,
            body_sha256: template.body_sha256,
            default_expiry_days: template.default_expiry_days,
            change_note: template.change_note,
            supersedes_id: template.supersedes_id,
            effective_at: template.effective_at&.iso8601,
            superseded_at: template.superseded_at&.iso8601,
            created_by_id: template.created_by_id,
            published_by_id: template.published_by_id,
            created_at: template.created_at&.iso8601,
            updated_at: template.updated_at&.iso8601
          }
        end
      end
    end
  end
end
