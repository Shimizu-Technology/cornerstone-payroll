# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Tax returns and Notice Responses (#972). Every Tax staff role may
      # list, filter, search, read, create, edit and move returns between
      # stages. A return changes stage only through transition, which locks
      # the return and the stage it enters.
      #
      # Signature before filing: entering a stage flagged
      # requires_signature_before_entry, or recording a filed status or
      # filed_at, is refused (422 signature_required_before_filing) unless
      # signature_status is signed or waived, whatever the stage is called.
      # The refusal is logged; the database enforces the same rule.
      #
      # Every change appends tax_return_workflow_events and logs a mutation
      # with field names only. Bulk changes (POST /returns/bulk) apply the
      # same rules one return at a time and report each return's result.
      class TaxReturnsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        MAX_EVENTS = 500
        EDITABLE = %i[
          tax_year return_type form_type jurisdiction priority due_on assigned_to_id reviewed_by_id filing_status filed_at
          drt_confirmation irs_confirmation signature_status signed_at tax_outcome_status tax_outcome_amount_cents tax_outcome_notes
          base_fee_cents discount_amount_cents discount_reason amount_paid_cents payment_status payment_notes
          portal_visible documents_enabled bill_shared bill_due_on notes received_at notice_category notice_number notice_received_on
          payroll_notice_reference related_tax_return_id
        ].freeze
        FEE_LINE_FIELDS = %i[label amount_cents notes].freeze
        ID_FIELDS = %w[tax_client_id tax_workflow_stage_id assigned_to_id reviewed_by_id related_tax_return_id].freeze
        SUMMARY_PREVIEW = 10
        SIGNATURE_REFUSAL = "signature_required_before_filing"

        before_action :set_tax_return, only: %i[show update transition approve send_back events]

        # GET /api/v1/tax_practice/returns
        # Every filter the Returns list offers runs here, in SQL (see
        # TaxReturnListQuery), so the list and its total stay right at any size.
        def index
          page = bounded_integer(params[:page], 1, 10_000) || 1
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          scope = filtered_scope
          return unless scope

          total = scope.count
          returns = load_rows(list_query.ordered(scope, params).offset((page - 1) * per_page).limit(per_page))
          # The search text may hold a name, so only whether one was sent is logged.
          tax_audit("read", metadata: { result_count: returns.size, total: total, searched: params[:q].present?,
            filters: applied_filters })
          meta = { page: page, per_page: per_page, total: total }
          # What each chip above the list would show, read with the list itself.
          meta[:counts] = list_query.chip_counts(params) if ActiveModel::Type::Boolean.new.cast(params[:counts])
          render json: { returns: summaries(returns), meta: meta }
        end

        # GET /api/v1/tax_practice/returns/summary
        # The Tax Home counts for the whole practice, plus the first late
        # returns and the first returns waiting for the signed-in reviewer.
        def summary
          query = list_query
          counts = query.counts
          late = load_rows(query.late(query.base).order(due_on: :asc, id: :asc).limit(SUMMARY_PREVIEW))
          waiting = load_rows(query.waiting_for_my_review(query.base)
            .order(Arel.sql("tax_returns.due_on ASC NULLS LAST, tax_returns.id ASC")).limit(SUMMARY_PREVIEW))
          tax_audit("read", metadata: { summary: true, total: counts[:total], result_count: late.size + waiting.size })
          render json: {
            counts: counts.except(:by_stage), by_stage: counts[:by_stage], today: query.today.iso8601,
            late_returns: summaries(late), waiting_for_my_review: summaries(waiting)
          }
        end

        # POST /api/v1/tax_practice/returns/bulk
        # { bulk_action, value, ids: [...] } or { bulk_action, value,
        # filters: {...index filters}, expected_total }. The same permission
        # as editing one return. A filter selection whose size changed since
        # the person confirmed it is refused (409) with the new total.
        #
        # Every accepted change is a TaxReturnBulkRun row, created with its
        # audit entry in one transaction before any return changes (a failed
        # audit write is a 503 and nothing runs). Up to INLINE_LIMIT returns
        # change now and the finished run comes back (200); more are queued
        # (202) and report progress at GET /returns/bulk/:token. Once returns
        # start changing the response is always the run, done or failed,
        # never an error that hides changes already made.
        def bulk
          action = params[:bulk_action].to_s
          value = TaxReturnBulkUpdate.normalize_value!(action, params[:value], tax_organization)
          ids, selection = bulk_ids
          return if performed?
          active = TaxReturnBulkRun.active_for(tax_organization, current_user)
          return refuse_active_bulk_run(active) if active

          run = create_bulk_run!(action, value, selection, ids)
          return refuse_active_bulk_run(TaxReturnBulkRun.active_for(tax_organization, current_user)) unless run
          return run_bulk_inline(run) if ids.size <= TaxReturnBulkUpdate::INLINE_LIMIT

          begin
            TaxReturnBulkUpdateJob.perform_later(tax_organization.id, run.id)
          rescue StandardError => error
            Rails.error.report(error, handled: true, severity: :error, context: { event: "tax_return_bulk_enqueue_failed" })
            begin
              run.finish!([], status: "failed", error_code: "enqueue_failed")
            rescue TaxReturnBulkRun::Fenced
              # A worker took the run after all (the enqueue failed late):
              # it's running, so answer with it as queued work, not an error.
              return render json: { run: run.reload.payload }, status: :accepted
            end
            return render json: { run: run.payload }
          end
          render json: { run: run.payload }, status: :accepted
        rescue TaxReturnBulkUpdate::InvalidRequest => error
          render_tax_refused(code: error.code, resource_type: "TaxReturn", error: error.message,
            metadata: { bulk_action: params[:bulk_action].to_s.first(40) })
        end

        # GET /api/v1/tax_practice/returns/bulk/:token
        # Only the person who started the run can read it; anyone else gets
        # the same 404 as a token that doesn't exist.
        def bulk_status
          run = TaxReturnBulkRun.find_for(tax_organization, params[:token])
          unless run && run.requested_by_id == current_user.id
            return render_tax_denied(:not_found, reason: "Bulk change not found for this person")
          end

          # The same stale rule as a new request: a run whose worker went
          # quiet is closed as stopped here, so checking on it always ends.
          run.close_if_stale!
          tax_audit("read", resource: run, metadata: { bulk_status: true, status: run.status })
          render json: { run: run.payload }
        end

        # GET /api/v1/tax_practice/returns/options
        # The supported values and the Notice Response routing cue, for forms.
        def options
          tax_audit("read", resource_type: "TaxReturn")
          render json: {
            return_types: TaxReturn::RETURN_TYPES, jurisdictions: TaxReturn::JURISDICTIONS, priorities: TaxReturn::PRIORITIES,
            filing_statuses: TaxReturn::FILING_STATUSES, filed_statuses: TaxReturn::FILED_STATUSES,
            signature_statuses: TaxReturn::SIGNATURE_STATUSES, tax_outcome_statuses: TaxReturn::TAX_OUTCOME_STATUSES,
            payment_statuses: TaxReturn::PAYMENT_STATUSES, notice_categories: TaxReturn::NOTICE_CATEGORIES,
            income_source_types: TaxReturnIncomeSource::SOURCE_TYPES, notice_routing: TaxReturn::NOTICE_ROUTING
          }
        end

        # GET /api/v1/tax_practice/returns/:id
        def show
          tax_audit("read", resource: @tax_return)
          render json: { return: detail(@tax_return) }
        end

        # GET /api/v1/tax_practice/returns/:id/events
        def events
          events = @tax_return.workflow_events.chronological.limit(MAX_EVENTS).to_a
          tax_audit("read", resource: @tax_return, metadata: { result_count: events.size, events: true })
          render json: { events: events.map { |event| TaxReturnPayload.event(event) } }
        end

        # POST /api/v1/tax_practice/returns
        def create
          return unless valid_reference_ids? && valid_fee_line_items_shape?

          client = find_tax_record!(TaxClient, params.dig(:tax_return, :tax_client_id))
          return unless client

          @tax_audit_tax_client_id = client.id
          if client.archived?
            return render_tax_refused(code: "tax_client_archived", resource_type: "TaxReturn",
              error: "Returns can't be added to an archived client")
          end

          tax_return = TaxReturn.new(return_params.merge(organization: tax_organization, tax_client: client,
            tax_workflow_stage_id: tax_record_id(params.dig(:tax_return, :tax_workflow_stage_id))))
          save_return!(tax_return) do
            lock_stage_for_share!(tax_return)
            tax_return.save!
          end
          render json: { return: detail(tax_return) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/returns/:id
        # An edit that changes nothing is logged as a read.
        def update
          if params[:tax_return].respond_to?(:key?) && params[:tax_return].key?(:tax_workflow_stage_id)
            return render_tax_refused(code: "use_transition", record: nil, resource_type: "TaxReturn",
              error: "Move a return between stages with POST /returns/:id/transition",
              metadata: { tax_return_id: @tax_return.id })
          end
          return unless valid_reference_ids? && valid_fee_line_items_shape?

          save_return!(@tax_return) do
            @tax_return.lock!
            @tax_return.assign_attributes(return_params)
            refuse_future_signing!
            refuse_typed_total!
            refuse_waiver_beside_invoice!
            lock_stage_for_share!(@tax_return)
            @tax_return.save!
          end
          return if performed?

          tax_audit("read", resource: @tax_return, metadata: { unchanged: true }) unless @tax_return.saved_changes?
          render json: { return: detail(@tax_return) }
        end

        # POST /api/v1/tax_practice/returns/:id/transition
        # { tax_workflow_stage_id }: the stage must be active and in this
        # organization. Entering the stage the return is already in changes
        # nothing and is logged as a read.
        def transition
          stage = find_tax_record!(TaxWorkflowStage, params[:tax_workflow_stage_id])
          return unless stage

          previous_stage_id = nil
          unchanged = false
          client_email = nil
          # The client email is recorded in the move's transaction, under the
          # return's lock, so a stale concurrent move can't skip it.
          after_record = -> { client_email = client_email_after_move(previous_stage_id) }
          save_return!(@tax_return, stage_change: true, after_record: after_record) do
            @tax_return.lock!
            previous_stage_id = @tax_return.tax_workflow_stage_id
            # FOR SHARE keeps an admin from changing the stage's flags while
            # this return is checked against them.
            locked_stage = TaxWorkflowStage.for_organization(tax_organization).lock("FOR SHARE").find(stage.id)
            unchanged = @tax_return.tax_workflow_stage_id == locked_stage.id
            @tax_return.stage = locked_stage
            @tax_return.save! unless unchanged
          end
          return if performed?

          tax_audit("read", resource: @tax_return, metadata: { already_in_stage: true }) if unchanged
          render json: { return: detail(@tax_return), previous_stage_id: previous_stage_id, client_email: client_email }
        end

        def approve
          client_email = nil
          message = nil
          previous_stage_id = nil
          after_record = lambda do
            client_email = client_email_after_move(previous_stage_id) if @tax_return.tax_workflow_stage_id != previous_stage_id
          end
          save_return!(@tax_return, stage_change: true, after_record: after_record) do
            @tax_return.lock!
            lock_stage_for_share!(@tax_return)
            previous_stage_id = @tax_return.tax_workflow_stage_id
            move = ActiveModel::Type::Boolean.new.cast(params[:move_to_next_stage]) != false
            expected_stage_id = params.key?(:expected_next_stage_id) ? tax_record_id(params[:expected_next_stage_id]) : :unspecified
            message = review(@tax_return).approve!(version: params[:expected_updated_at], reason: params[:review_reason],
              move_to_next_stage: move, expected_stage_id: expected_stage_id)
          end
          return if performed?

          render json: { return: detail(@tax_return), previous_stage_id: previous_stage_id, client_email: client_email, message: message }
        end

        def send_back
          note = nil
          after_record = lambda do
            TaxReturnWorkflowEvent.record!(@tax_return, current_user, "sent_back", "Sent back: #{note}")
          end
          save_return!(@tax_return, stage_change: true, after_record: after_record) do
            @tax_return.lock!
            lock_stage_for_share!(@tax_return)
            note = review(@tax_return).send_back!(version: params[:expected_updated_at], note: params[:send_back_note])
          end
          render json: { return: detail(@tax_return) } unless performed?
        end

        private

        def review(tax_return)
          TaxReturns::Review.new(tax_return, actor: current_user, admin: current_tax_grant.admin?)
        end

        # The client status email for the move (TaxReturns::StageNotice), or
        # nil. skip_client_email: true records it as skipped by staff. It runs
        # in one savepoint, so a failure is reported and never undoes the move.
        def client_email_after_move(previous_stage_id)
          notice = TaxReturn.transaction(requires_new: true) do
            TaxReturns::StageNotice.enqueue_for(@tax_return, from: previous_stage_id, to: @tax_return.stage,
              actor: current_user, skip: ActiveModel::Type::Boolean.new.cast(params[:skip_client_email]) == true)
          end
          notice && TaxReturns::StageNotice.payload(notice)
        rescue StandardError => error
          Rails.error.report(error, handled: true, context: { tax_return_id: @tax_return.id, area: "tax_stage_notice" })
          nil
        end

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        # Staff may say which day the taxpayer signed (a paper form is often
        # recorded later). It never falls after today in Guam.
        def refuse_future_signing!
          return unless @tax_return.signed_at_changed? && @tax_return.signed_at.present?
          return if @tax_return.signed_at <= Time.current.in_time_zone("Pacific/Guam").end_of_day

          @tax_return.errors.add(:signed_at, "can't be in the future")
          raise ActiveRecord::RecordInvalid, @tax_return
        end

        def return_params
          permitted = params.require(:tax_return).permit(*EDITABLE, fee_line_items: FEE_LINE_FIELDS)
          permitted[:fee_line_items] = [] if params[:tax_return].key?(:fee_line_items) && params[:tax_return][:fee_line_items].blank?
          permitted
        end

        # The return's stage, locked FOR SHARE so an admin can't change its
        # flags while the return is checked against them (the database
        # trigger takes the same lock). A stage outside the organization isn't
        # found and is left for validation to refuse.
        def lock_stage_for_share!(tax_return)
          return if tax_return.tax_workflow_stage_id.blank?

          locked = TaxWorkflowStage.for_organization(tax_organization).lock("FOR SHARE").find_by(id: tax_return.tax_workflow_stage_id)
          tax_return.stage = locked if locked
        end

        # fee_line_items, when sent, must be blank (clears them) or a list of
        # objects; anything else is refused rather than ignored or emptied.
        def valid_fee_line_items_shape?
          body = params[:tax_return]
          return true unless body.respond_to?(:key?) && body.key?(:fee_line_items)

          raw = body[:fee_line_items]
          return true if raw.nil? || raw == "" || raw == []
          return true if raw.is_a?(Array) && raw.all? { |item| item.is_a?(ActionController::Parameters) || item.is_a?(Hash) }

          render_tax_refused(code: "fee_line_items_invalid", resource_type: "TaxReturn",
            error: "fee_line_items must be a list of objects with label and amount_cents",
            metadata: { invalid_fields: %w[fee_line_items], tax_return_id: @tax_return&.id }.compact)
          false
        end

        # IDs in the body must be positive bigints; a missing record is a
        # validation error (or a logged 404 for the client).
        def valid_reference_ids?
          body = params[:tax_return]
          return true unless body.respond_to?(:key?)

          invalid = ID_FIELDS.select { |field| body.key?(field) && body[field].present? && tax_record_id(body[field]).nil? }
          return true if invalid.empty?

          render_tax_refused(code: "invalid_reference_id", resource_type: "TaxReturn", error: "Invalid record ID",
            metadata: { invalid_fields: invalid })
          false
        end

        # Runs the block in a transaction, then records the return's workflow
        # events and the mutation, then after_record (still in the transaction).
        # A refusal is logged and rendered as 422.
        def save_return!(tax_return, stage_change: false, after_record: nil)
          created = tax_return.new_record?
          TaxReturn.transaction(requires_new: true) do
            yield
            next unless tax_return.saved_changes?

            TaxReturnWorkflowEvent.record_return_changes!(tax_return, actor: current_user)
            record_tax_audit!("mutation", resource: tax_return, tax_client_id: tax_return.tax_client_id, metadata: {
              changed_fields: (tax_return.saved_changes.keys - %w[id updated_at created_at]).sort, created: created,
              stage_id: (tax_return.tax_workflow_stage_id if stage_change || created)
            }.compact)
            after_record&.call
          end
        rescue TaxReturns::Review::Refusal => error
          render_tax_refused(code: error.code, record: tax_return, error: error.message)
        rescue ActiveRecord::RecordInvalid
          if tax_return.signature_refused?
            render_signature_refused(tax_return)
          elsif (code = tax_return.review_refusal)
            render_review_refused(tax_return, code)
          else
            render_tax_refused(code: "tax_return_invalid", record: tax_return)
          end
        rescue ActiveRecord::RecordNotUnique
          tax_return.errors.add(:tax_year, "already has a return of this type and form for the client")
          render_tax_refused(code: "tax_return_duplicate", record: tax_return)
        rescue ActiveRecord::StatementInvalid => error
          message = error.message
          if message.include?(TaxReturnReviewGuards::EDIT_ERROR)
            return render_review_refused(tax_return, TaxReturn::REVIEW_EDIT_BLOCKED)
          end
          if message.include?(TaxReturnReviewGuards::REVIEW_ERROR) || message.include?(TaxReturnReviewGuards::FILING_CHECK)
            return render_review_refused(tax_return, TaxReturn::REVIEW_REQUIRED)
          end
          if message.include?(TaxReturnReviewGuards::APPROVAL_ERROR)
            return render_tax_refused(code: "tax_review_stale", record: tax_return,
              error: "This approval couldn’t be saved. Reload the return and review it again.")
          end
          raise unless signature_violation?(error)

          tax_return.errors.add(:signature_status, TaxReturn::SIGNATURE_REQUIRED, message: "must be signed or waived first")
          render_signature_refused(tax_return)
        end

        # amount_paid_cents is a total: once payments are listed one by one (or
        # belong to the return's invoice), a typed total would silently change
        # "Paid before" or be lost at the next sync. A page opened before that
        # may still send the total it loaded, so only a different one is refused.
        def refuse_typed_total!
          return unless @tax_return.will_save_change_to_amount_paid_cents?
          return unless @tax_return.linked_invoice_id ||
            TaxReturnPayment.active.where(organization_id: tax_organization.id, tax_return_id: @tax_return.id).exists?

          @tax_return.errors.add(:base,
            "Payments on this return are now listed one by one. Reload the page to record or correct one.")
          raise ActiveRecord::RecordInvalid, @tax_return
        end

        # An issued invoice is still owed whatever the return says, and a draft
        # would be once somebody issues it, so the fee isn't waived beside
        # either. A voided one bills nothing.
        def refuse_waiver_beside_invoice!
          return unless @tax_return.will_save_change_to_payment_status?(to: "waived")

          invoice = TaxReturns::Bill.invoices_for([ @tax_return ])[@tax_return.linked_invoice_id]
          return if invoice.nil? || invoice.voided?

          @tax_return.errors.add(:base, invoice.draft? ? "This return has a draft invoice. Unlink it under Invoice, then waive the fee." :
            "Void the invoice first, then waive the fee.")
          raise ActiveRecord::RecordInvalid, @tax_return
        end

        def render_review_refused(tax_return, code)
          render_tax_refused(code: code.to_s, record: tax_return, error: TaxReturn::REVIEW_MESSAGES.fetch(code),
            metadata: { stage_id: tax_return.tax_workflow_stage_id })
        end

        def render_signature_refused(tax_return)
          render_tax_refused(code: SIGNATURE_REFUSAL, record: tax_return,
            error: "The return needs a signed or waived signature before it can be filed or enter this stage",
            metadata: { stage_id: tax_return.tax_workflow_stage_id })
        end

        def signature_violation?(error)
          message = error.message.to_s
          message.include?(TaxReturnWorkflowGuards::SIGNATURE_ERROR) || message.include?("tax_returns_signature_before_filing")
        end

        def detail(tax_return)
          tax_return.reload if tax_return.saved_changes?
          TaxReturnPayload.detail(tax_return, income_sources: tax_return.income_sources.ordered.to_a,
            events: tax_return.workflow_events.chronological.limit(MAX_EVENTS).to_a,
            document_count: tax_return.documents.for_organization(tax_organization).live.count, steps: next_steps).merge(review: review(tax_return).payload)
        end

        # The returns with their bill, client, stage and people. Preparers and
        # reviewers are read together, so the number of queries never depends
        # on who is on the page.
        def load_rows(scope)
          returns = TaxReturns::BillSql.with_bill(scope).includes(:tax_client, :stage).to_a
          people = User.where(id: returns.flat_map { |row| [ row.assigned_to_id, row.reviewed_by_id ] }.compact.uniq).index_by(&:id)
          returns.each do |row|
            row.association(:assigned_to).target = people[row.assigned_to_id]
            row.association(:reviewed_by).target = people[row.reviewed_by_id]
          end
        end

        def summaries(returns)
          steps = next_steps.for(returns)
          returns.map { |tax_return| TaxReturnPayload.summary(tax_return, next_step: steps.fetch(tax_return.id)) }
        end

        # What each return needs next, for the signed-in person.
        def next_steps
          TaxReturns::NextStep.new(organization: tax_organization, actor: current_user, admin: current_tax_grant.admin?,
            stages: @list_query&.stages)
        end

        def list_query
          @list_query ||= TaxReturnListQuery.new(organization: tax_organization, user_id: current_user.id)
        end

        def filtered_scope(filters = params)
          list_query.filtered(filters)
        rescue TaxReturnListQuery::InvalidFilter => error
          refuse_filter(error.key)
        end

        def applied_filters
          list_query.applied_filters(params)
        end

        def refuse_filter(key)
          tax_audit("read", metadata: { invalid_filter: key.to_s })
          render json: { error: "Unknown #{key} filter", code: "invalid_filter" }, status: :unprocessable_content
          nil
        end

        # [ids, selection]: the IDs sent, or every return matching filters
        # once its count matches expected_total. Renders the refusal otherwise.
        def bulk_ids
          return bulk_ids_from_filters if params.key?(:filters)

          raw = params[:ids]
          ids = raw.is_a?(Array) ? raw.map { |id| tax_record_id(id) } : []
          return refuse_bulk_ids("ids") if ids.empty? || ids.any?(&:nil?) || ids.size > TaxReturnBulkUpdate::MAX_ROWS

          [ ids.uniq, "ids" ]
        end

        # Every return matching filters, read in one query capped one past
        # MAX_ROWS, once its count matches the expected_total the person
        # confirmed. An empty selection is refused like ids: [].
        def bulk_ids_from_filters
          filters = params[:filters].respond_to?(:permit) ? params[:filters] : ActionController::Parameters.new({})
          scope = filtered_scope(filters)
          return [ [], "filter" ] unless scope

          ids = list_query.ordered(scope, filters).limit(TaxReturnBulkUpdate::MAX_ROWS + 1).pluck(:id)
          if ids.size > TaxReturnBulkUpdate::MAX_ROWS
            render_tax_refused(code: "bulk_too_many", resource_type: "TaxReturn",
              error: "Choose at most #{TaxReturnBulkUpdate::MAX_ROWS} returns at a time")
            return [ [], "filter" ]
          end
          expected = bounded_integer(params[:expected_total], 0, TaxReturnBulkUpdate::MAX_ROWS)
          return refuse_bulk_ids("filter") if ids.empty? || expected.to_i.zero?

          if expected != ids.size
            record_tax_audit!("mutation", outcome: "denied", http_status: 409, reason: "Bulk selection changed",
              resource_type: "TaxReturn", metadata: { code: "bulk_selection_changed", total: ids.size })
            render json: { error: "The list changed. Check the new count and confirm again.", code: "bulk_selection_changed",
              total: ids.size }, status: :conflict
            return [ [], "filter" ]
          end
          [ ids, "filter" ]
        end

        def refuse_bulk_ids(selection)
          render_tax_refused(code: "bulk_ids_invalid", resource_type: "TaxReturn",
            error: "Choose between 1 and #{TaxReturnBulkUpdate::MAX_ROWS} returns")
          [ [], selection ]
        end

        # One unfinished run per person: a second request (or a double tap)
        # waits for the first, and gets its token to check on it.
        def refuse_active_bulk_run(active)
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, reason: "Bulk change already running",
            resource_type: "TaxReturnBulkRun", resource_id: active&.id, metadata: { code: "bulk_run_active" })
          render json: { error: "Your last change to several returns is still running. Check on it before starting another.",
            code: "bulk_run_active", run: active&.payload }.compact, status: :conflict
        end

        # The run and its audit entry, together or not at all. Nil when another
        # request started this person's run first (the unique active-run index).
        def create_bulk_run!(action, value, selection, ids)
          TaxReturnBulkRun.transaction(requires_new: true) do
            run = TaxReturnBulkRun.create!(organization: tax_organization, requested_by: current_user, bulk_action: action,
              value: value, selection: selection, return_ids: ids, total: ids.size,
              expected_total: (ids.size if selection == "filter"), status: "queued")
            record_tax_audit!("mutation", resource: run, metadata: { bulk: true, bulk_requested: true, bulk_action: action,
              selection: selection, total: ids.size, queued: ids.size > TaxReturnBulkUpdate::INLINE_LIMIT,
              filters: (applied_bulk_filters if selection == "filter") }.compact)
            run
          end
        rescue ActiveRecord::RecordNotUnique => error
          raise unless error.message.include?("idx_tax_return_bulk_runs_one_active_per_requester")

          nil
        end

        # Runs the change now. Whatever happens once returns start changing,
        # the response is the run as it ended.
        # Claimed and fenced like the job: each return commits with a heartbeat.
        def run_bulk_inline(run)
          results = []
          claimed = TaxReturnBulkRun.claim(TaxReturnBulkRun.for_organization(tax_organization), run.id)
          raise TaxReturnBulkRun::Fenced, "Bulk run #{run.id} was taken before it started" unless claimed

          run = claimed
          bulk_updater(run).run(run.return_ids, results: results)
          run.finish!(results, status: "done")
          render json: { run: run.payload }
        rescue TaxReturnBulkRun::Fenced
          render json: { run: run.reload.payload }
        rescue StandardError => error
          Rails.error.report(error, handled: true, severity: :error,
            context: { event: "tax_return_bulk_inline_stopped", bulk_run_id: run.id })
          begin
            run.finish!(results, status: "failed", error_code: "stopped")
          rescue TaxReturnBulkRun::Fenced
            run.reload
          end
          render json: { run: run.payload }
        end

        def bulk_updater(run)
          TaxReturnBulkUpdate.new(organization: tax_organization, actor: current_user, action: run.bulk_action,
            value: run.value, audit_context: bulk_audit_context, selection: run.selection, run_id: run.id,
            row_guard: -> { run.heartbeat! })
        end

        def bulk_audit_context
          { ip_address: request.remote_ip, user_agent: request.user_agent, request_id: request.request_id }
        end

        def applied_bulk_filters
          filters = params[:filters]
          filters.respond_to?(:key?) ? list_query.applied_filters(filters) : []
        end

        def bounded_integer(value, min, max)
          return nil if value.blank?

          integer = Integer(value.to_s, 10)
          integer if integer.between?(min, max)
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
