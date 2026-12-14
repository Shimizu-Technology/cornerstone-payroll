# frozen_string_literal: true

module Api
  module V1
    module Admin
      # "Employee app legal text": the Employee App Terms, Privacy Notice and
      # e-delivery consent wording, with version history and review notes
      # (EmployeeLegalText). The wording is shared by every organization and
      # company, like the terms and disclosure rows it publishes, so only a
      # platform administrator changes it; organization admins can read it
      # (StaffRolePolicy). Never in a support view or a Clerk "act" session,
      # and never written from a test workspace (TestWorkspaceSafetyPolicy).
      class EmployeeLegalTextsController < BaseController
        include RecentVerification

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :forbid_view_as!
        before_action :require_reader!, only: :index
        before_action :require_platform_admin!, except: :index
        before_action :forbid_write_maintenance!, except: :index
        before_action :set_text, only: %i[update destroy publish]
        before_action :require_draft!, only: %i[update destroy]

        # GET /api/v1/admin/employee_legal_texts
        def index
          skip_default_audit_log!
          texts = EmployeeLegalText.includes(:created_by, :updated_by, :published_by)
            .order(Arel.sql("version_number DESC NULLS FIRST"), updated_at: :desc).group_by(&:kind)
          render json: {
            documents: EmployeeLegalText::KINDS.map { |kind| document_json(kind, texts.fetch(kind, [])) },
            can_manage: can_manage?
          }
        end

        # POST /api/v1/admin/employee_legal_texts
        def create
          kind = params[:kind].to_s
          return render json: { error: "Choose which document to edit" }, status: :unprocessable_entity unless EmployeeLegalText::KINDS.include?(kind)
          if EmployeeLegalText.for_kind(kind).where(status: "draft").exists?
            return render json: { error: "This document already has a draft. Edit or delete it first." }, status: :conflict
          end

          start = starting_wording(kind)
          text = EmployeeLegalText.new(kind: kind, status: "draft", title: start[:title], body: start[:body],
            created_by: current_user, updated_by: current_user)
          save_and_audit(text, :created)
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "This document already has a draft. Edit or delete it first." }, status: :conflict
        end

        # PATCH /api/v1/admin/employee_legal_texts/:id
        def update
          @text.assign_attributes(text_params.merge(updated_by: current_user))
          save_and_audit(@text, :ok)
        end

        # DELETE /api/v1/admin/employee_legal_texts/:id
        def destroy
          EmployeeLegalText.transaction do
            audit!(@text, "destroy")
            @text.destroy!
          end
          head :no_content
        end

        # POST /api/v1/admin/employee_legal_texts/:id/publish
        def publish
          skip_default_audit_log!
          EmployeeLegalTexts::Publish.call(text: @text, effective_on: params[:effective_on],
            review_status: params[:review_status], review_notes: params[:review_notes], actor: current_user)
          render json: { text: text_json(@text.reload) }
        rescue EmployeeLegalTexts::Publish::Error => error
          render json: { error: error.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => error
          render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        private

        def rls_system_reason
          "Manage shared employee app legal text"
        end

        def can_manage?
          current_user.super_admin? && !current_company&.contained?
        end

        def forbid_view_as!
          return unless impersonated_session?

          render json: { error: "Employee app legal text can't be opened while viewing as another user." }, status: :forbidden
        end

        def require_reader!
          return if current_user.super_admin? || current_user.org_admin?

          render json: { error: "Only an administrator can view the employee app legal text." }, status: :forbidden
        end

        def require_platform_admin!
          return if can_manage?

          render json: { error: "Only a platform administrator can change the employee app legal text." }, status: :forbidden
        end

        def forbid_write_maintenance!
          render_write_maintenance if WriteMaintenance.enabled?
        end

        def set_text
          @text = EmployeeLegalText.find_by(id: params[:id])
          render json: { error: "Version not found" }, status: :not_found unless @text
        end

        def require_draft!
          return if @text.draft?

          render json: { error: "A published version can't be changed. Start a new draft instead." }, status: :unprocessable_entity
        end

        def text_params
          params.permit(:title, :body, :review_notes).to_h.symbolize_keys
        end

        # A new draft starts from the wording in effect: the latest published
        # version, else the current e-delivery disclosure. Terms and Privacy
        # start blank when they are still the static pages.
        def starting_wording(kind)
          current = EmployeeLegalText.current_for(kind) || EmployeeLegalText.for_kind(kind).published.latest_first.first
          return { title: current.title, body: current.body } if current

          disclosure = DeliveryDisclosure.current_for(kind) if DeliveryDisclosure::KINDS.include?(kind)
          return { title: disclosure.title, body: disclosure.text } if disclosure

          { title: EmployeeLegalText::DEFAULT_TITLES.fetch(kind), body: "## #{EmployeeLegalText::DEFAULT_TITLES.fetch(kind)}\n\nWrite the wording here." }
        end

        def save_and_audit(text, status)
          saved = EmployeeLegalText.transaction do
            next false unless text.save

            audit!(text, action_name)
            true
          end
          return render json: { text: text_json(text) }, status: status if saved

          render json: { error: text.errors.full_messages.to_sentence, details: text.errors.messages }, status: :unprocessable_entity
        end

        def audit!(text, action)
          skip_default_audit_log!
          AuditLog.record!(user: current_user, organization_id: current_user.organization_id, company_id: nil,
            action: "employee_legal_texts##{action}", record_type: "EmployeeLegalText", record_id: text.id,
            subject_name: "#{text.title} #{text.label}",
            metadata: { kind: text.kind, status: text.status, digest: text.digest, review_notes: text.review_notes }.compact)
        end

        def document_json(kind, texts)
          current = EmployeeLegalText.current_for(kind)
          {
            kind: kind,
            name: EmployeeLegalText::DEFAULT_TITLES.fetch(kind),
            current_text_id: current&.id,
            # What employees see when no version was published here yet.
            fallback: current ? nil : fallback_json(kind),
            versions: texts.map { |text| text_json(text) }
          }
        end

        def fallback_json(kind)
          if EmployeeLegalText::TERMS_KINDS.include?(kind)
            terms = EmployeeLegalTexts::Publish.static_terms_version
            url = terms&.public_send(:"#{kind}_url") || EmployeeLegalTexts::Publish::STATIC_PATHS.fetch(kind)
            { source: "static_page", version: terms&.version, status: terms&.status, url: url }
          else
            disclosure = DeliveryDisclosure.current_for(kind)
            disclosure && { source: "disclosure", version: disclosure.version, status: disclosure.status,
              title: disclosure.title, body: disclosure.text }
          end
        end

        def text_json(text)
          {
            id: text.id, kind: text.kind, status: text.status, version_number: text.version_number, label: text.label,
            title: text.title, body: text.body, review_status: text.review_status, review_notes: text.review_notes,
            effective_at: text.effective_at&.iso8601, published_at: text.published_at&.iso8601,
            updated_at: text.updated_at.iso8601, public_path: (text.public_path if text.published?),
            created_by: text.created_by&.name, updated_by: text.updated_by&.name,
            published_by: text.published_by&.name
          }
        end
      end
    end
  end
end
