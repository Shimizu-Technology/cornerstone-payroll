# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The organization's Tax workflow stages (#972). Every Tax staff role
      # may list them (the returns pipeline needs them); only Tax admins
      # seed, create, edit, reorder, activate or deactivate one. Stages are
      # never deleted. Seeding and reordering run under the organization's
      # lock, so concurrent requests can't duplicate a default or interleave
      # positions; a seed or state change that changes nothing is logged as
      # a read.
      class WorkflowStagesController < BaseController
        PERMITTED = %i[
          name slug description color position notify_client is_active requires_signature_before_entry
          requests_signature_on_entry is_terminal portal_action_kind requires_review_before_entry
        ].freeze
        MAX_STAGES = TaxWorkflowStage::MAX_PER_ORGANIZATION

        before_action :require_tax_admin!, except: :index
        before_action :set_stage, only: %i[update activate deactivate]

        # GET /api/v1/tax_practice/workflow_stages
        def index
          scope = TaxWorkflowStage.for_organization(tax_organization).ordered
          scope = scope.active if params[:active].to_s == "true"
          stages = scope.limit(MAX_STAGES).to_a
          tax_audit("read", metadata: { result_count: stages.size, active_only: params[:active].to_s == "true" })
          render json: { workflow_stages: stages.map { |stage| TaxReturnPayload.stage(stage) } }
        end

        # POST /api/v1/tax_practice/workflow_stages
        def create
          stage = TaxWorkflowStage.new(stage_params.merge(organization: tax_organization))
          TaxWorkflowStage.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            if TaxWorkflowStage.for_organization(tax_organization).count >= MAX_STAGES
              stage.errors.add(:base, "An organization can have at most #{MAX_STAGES} stages")
              raise ActiveRecord::RecordInvalid, stage
            end
            stage.save!
            record_mutation!(stage, stage.saved_changes.keys)
          end
          render json: { workflow_stage: TaxReturnPayload.stage(stage) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "workflow_stage_invalid", record: stage)
        rescue ActiveRecord::RecordNotUnique
          stage.errors.add(:slug, "is already used by another stage")
          render_tax_refused(code: "workflow_stage_invalid", record: stage)
        end

        # PATCH /api/v1/tax_practice/workflow_stages/:id
        # Renaming a stage or changing its slug never changes what it
        # enforces; only its behavior flags do, and they are logged by name.
        # Turning on requires_signature_before_entry is refused while the
        # stage holds an unsigned return, checked under the stage's row lock;
        # a return entering the stage locks it FOR SHARE, so neither can slip
        # past the other. An edit that changes nothing is logged as a read.
        def update
          unsigned = false
          TaxWorkflowStage.transaction(requires_new: true) do
            @stage.lock!
            @stage.assign_attributes(stage_params)
            if @stage.requires_signature_before_entry && !@stage.requires_signature_before_entry_in_database &&
                @stage.unsigned_returns?
              unsigned = true
              raise ActiveRecord::Rollback
            end
            if @stage.will_save_change_to_requires_review_before_entry?(to: true) && @stage.unapproved_returns?
              @stage.errors.add(:base, :stage_has_unapproved_returns)
              raise ActiveRecord::RecordInvalid, @stage
            end
            @stage.save!
            if @stage.saved_changes?
              record_mutation!(@stage, @stage.saved_changes.keys, behavior_flags: @stage.changed_behavior_flags)
            end
          end
          if unsigned
            @stage.restore_attributes
            return render_tax_refused(code: "stage_has_unsigned_returns", resource_type: "TaxWorkflowStage",
              error: "Returns in this stage still need a signed or waived signature", metadata: { stage_id: @stage.id })
          end

          tax_audit("read", resource: @stage, metadata: { unchanged: true }) unless @stage.saved_changes?
          render json: { workflow_stage: TaxReturnPayload.stage(@stage) }
        rescue ActiveRecord::RecordInvalid
          return refuse_unapproved_returns if @stage.errors.of_kind?(:base, :stage_has_unapproved_returns)

          render_tax_refused(code: "workflow_stage_invalid", record: @stage)
        rescue ActiveRecord::RecordNotUnique
          @stage.errors.add(:slug, "is already used by another stage")
          render_tax_refused(code: "workflow_stage_invalid", record: @stage)
        rescue ActiveRecord::StatementInvalid => error
          raise unless error.message.include?(TaxReturnReviewGuards::STAGE_ERROR)

          refuse_unapproved_returns
        end

        # POST /api/v1/tax_practice/workflow_stages/:id/activate
        def activate
          set_active(true)
        end

        # POST /api/v1/tax_practice/workflow_stages/:id/deactivate
        # Returns already in the stage stay there; none can enter it.
        def deactivate
          set_active(false)
        end

        # POST /api/v1/tax_practice/workflow_stages/seed_defaults
        # Adds the universal platform defaults the organization has never had.
        # Seeding again (or concurrently) adds nothing.
        def seed_defaults
          created = []
          TaxWorkflowStage.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            created = TaxWorkflowStage.seed_defaults!(tax_organization)
            if created.any?
              record_tax_audit!("mutation", resource_type: "TaxWorkflowStage", metadata: {
                seeded_default_keys: created.map(&:platform_default_key), created_ids: created.map(&:id)
              })
            end
          end
          tax_audit("read", resource_type: "TaxWorkflowStage", metadata: { seeded_default_keys: [] }) if created.empty?
          stages = TaxWorkflowStage.for_organization(tax_organization).ordered.to_a
          render json: { seeded_count: created.size, workflow_stages: stages.map { |stage| TaxReturnPayload.stage(stage) } },
            status: created.any? ? :created : :ok
        rescue TaxWorkflowStage::LimitReached => error
          render_tax_refused(code: "workflow_stage_limit", resource_type: "TaxWorkflowStage", error: error.message)
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
          render_tax_refused(code: "workflow_stage_seed_conflict", resource_type: "TaxWorkflowStage",
            error: "A default stage conflicts with an existing stage")
        end

        # POST /api/v1/tax_practice/workflow_stages/reorder
        # stage_ids lists every one of the organization's stages, in order.
        def reorder
          ids = Array(params[:stage_ids]).map { |value| tax_record_id(value) }
          stages = []
          refused = false
          TaxWorkflowStage.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            stages = TaxWorkflowStage.for_organization(tax_organization).order(:id).lock.to_a
            if ids.include?(nil) || ids.uniq.size != ids.size || ids.sort != stages.map(&:id).sort
              refused = true
              next
            end
            by_id = stages.index_by(&:id)
            ids.each_with_index { |id, index| by_id.fetch(id).update!(position: [ index * 10, 10_000 ].min) }
            record_tax_audit!("mutation", resource_type: "TaxWorkflowStage", metadata: { reordered_ids: ids })
            stages = ids.map { |id| by_id.fetch(id) }
          end
          if refused
            return render_tax_refused(code: "workflow_stage_order_invalid", resource_type: "TaxWorkflowStage",
              error: "stage_ids must list each of the organization's stages exactly once")
          end

          render json: { workflow_stages: stages.map { |stage| TaxReturnPayload.stage(stage) } }
        end

        private

        def refuse_unapproved_returns
          render_tax_refused(code: "stage_has_unapproved_returns", resource_type: "TaxWorkflowStage",
            error: "Returns in this stage still need approval.", metadata: { stage_id: @stage.id })
        end

        def set_stage
          @stage = find_tax_record!(TaxWorkflowStage, params[:id])
        end

        def stage_params
          params.require(:workflow_stage).permit(*PERMITTED)
        end

        def set_active(active)
          changed = false
          TaxWorkflowStage.transaction do
            @stage.lock!
            next if @stage.is_active == active

            @stage.update!(is_active: active)
            changed = true
            record_mutation!(@stage, %w[is_active])
          end
          tax_audit("read", resource: @stage, metadata: { already_active: active }) unless changed
          render json: { workflow_stage: TaxReturnPayload.stage(@stage) }
        end

        def record_mutation!(stage, fields, behavior_flags: nil)
          record_tax_audit!("mutation", resource: stage, metadata: {
            changed_fields: (fields - %w[updated_at created_at]).sort, behavior_flags_changed: behavior_flags.presence
          }.compact)
        end
      end
    end
  end
end
