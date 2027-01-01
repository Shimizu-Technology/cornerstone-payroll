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
        include TaxReturnWrites
        include TaxReturnRows

        PER_PAGE = 50
        MAX_PER_PAGE = 100
        MAX_EVENTS = 500
        SUMMARY_PREVIEW = 10
        # As many stages as a firm can have, and returns with none.
        MAX_LANES = 101
        # What can be saved with a move: the signed form, or the filing.
        MOVE_FACTS = %w[signature_status signed_at filing_status filed_at drt_confirmation irs_confirmation].freeze

        before_action :set_tax_return, only: %i[show update transition approve send_back events]

        # GET /api/v1/tax_practice/returns
        # Every filter the Returns list offers runs here, in SQL (see
        # TaxReturnListQuery), so the list and its total stay right at any size.
        # refresh: an open page read its list again; the audit entry says so.
        def index
          page = bounded_integer(params[:page], 1, 10_000) || 1
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          scope = filtered_scope
          return unless scope

          total = scope.count
          returns = load_rows(list_query.ordered(scope, params).offset((page - 1) * per_page).limit(per_page))
          # The search text may hold a name, so only whether one was sent is logged.
          tax_audit("read", metadata: { result_count: returns.size, total: total, searched: params[:q].present?,
            filters: applied_filters }.merge(page_refresh_metadata))
          meta = { page: page, per_page: per_page, total: total }
          # What each chip above the list would show, read with the list itself.
          meta[:counts] = list_query.chip_counts(params) if ActiveModel::Type::Boolean.new.cast(params[:counts])
          render json: { returns: summaries(returns), meta: meta }
        end

        # GET /api/v1/tax_practice/returns/board
        # The list's open returns in one lane per stage (TaxReturns::Board),
        # with the list's filters. Each lane has its true total and its first
        # returns. Finished returns are never here; the chips count them.
        # show: "3:40,none:60", how many to send of a lane somebody asked more
        # of (none: no stage yet). lane: only that lane. first: a return just
        # moved, kept at the top of its lane. refresh: as on the list.
        def board
          show = lane_sizes
          lane = board_lane
          first = tax_record_id(params[:first]) if params[:first].present?
          return if performed?
          return refuse_filter(:first) if params[:first].present? && first.nil?

          filters = params.to_unsafe_h.merge("state" => "open")
          scope = filtered_scope(filters)
          return unless scope

          lanes = TaxReturns::Board.new(query: list_query, load_rows: method(:load_rows)).call(scope, show: show, lanes: lane, first: first)
          cards = lanes.flat_map(&:cards)
          steps = next_steps.for(cards.map(&:tax_return))
          tax_audit("read", resource_type: "TaxReturn", metadata: { board: true, result_count: cards.size, total: lanes.sum(&:total),
            lanes: lanes.size, one_lane: lane.present?, searched: params[:q].present?, filters: applied_filters - %w[state] }
            .merge(page_refresh_metadata))
          meta = { per_lane: TaxReturns::Board::PER_LANE, max_per_lane: TaxReturns::Board::MAX_PER_LANE, total: lanes.sum(&:total) }
          meta[:counts] = list_query.chip_counts(filters, open_only: true) unless lane
          render json: { lanes: lanes.map { |entry| lane_payload(entry, steps) }, meta: meta }
        end

        # GET /api/v1/tax_practice/returns/summary
        # The counts for the whole practice, plus the first late returns and the
        # first returns waiting for the signed-in reviewer. Tax Home reads
        # GET /home now (p2.85); a page left open from before still reads this.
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
        # refresh: an open page asked by itself. With the version it already
        # shows (known_version), it gets { unchanged: true } and no facts while
        # nothing changed, so nothing was read and nothing is logged. A changed
        # return is sent whole, and logged as a page refreshing itself.
        def show
          payload = detail(@tax_return)
          refresh = page_refresh_metadata
          return render json: { unchanged: true } if refresh.any? && params[:known_version] == payload[:version]

          tax_audit("read", resource: @tax_return, metadata: refresh)
          render json: { return: payload }
        end

        # GET /api/v1/tax_practice/returns/:id/events
        def events
          events = @tax_return.workflow_events.chronological.limit(MAX_EVENTS).to_a
          tax_audit("read", resource: @tax_return, metadata: { result_count: events.size, events: true }.merge(page_refresh_metadata))
          render json: { events: events.map { |event| TaxReturnPayload.event(event) } }
        end

        # POST /api/v1/tax_practice/returns
        def create
          return unless valid_reference_ids? && valid_fee_line_items_shape?

          client = find_tax_record!(TaxClient, params.dig(:tax_return, :tax_client_id))
          return unless client

          @tax_audit_tax_client_id = client.id
          return refuse_archived_client if client.archived?

          tax_return = TaxReturn.new(return_params.merge(organization: tax_organization, tax_client: client,
            tax_workflow_stage_id: tax_record_id(params.dig(:tax_return, :tax_workflow_stage_id))))
          save_return!(tax_return) do
            refuse_future_dates!(tax_return)
            lock_stage_for_share!(tax_return)
            tax_return.save!
          end
          render json: { return: detail(tax_return) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/returns/:id
        # An edit that changes nothing is logged as a read. The optional
        # expected is the same as for a move.
        def update
          if params[:tax_return].respond_to?(:key?) && params[:tax_return].key?(:tax_workflow_stage_id)
            return render_tax_refused(code: "use_transition", record: nil, resource_type: "TaxReturn",
              error: "Move a return between stages with POST /returns/:id/transition",
              metadata: { tax_return_id: @tax_return.id })
          end
          return unless valid_reference_ids? && valid_fee_line_items_shape?

          letter_edit = params.key?(:letter)
          letter = params[:letter].permit(:subject, :printed_on, :agency).to_h if params[:letter].respond_to?(:permit)
          if letter_edit && (letter.blank? || (letter.key?("subject") && (!letter["subject"].is_a?(String) || letter["subject"].blank?)))
            return render_tax_refused(code: "letter_invalid", resource_type: "TaxReturn", error: "Enter what the letter is about.")
          end

          save_return!(@tax_return) do
            @tax_return.lock!
            attributes = params[:tax_return].is_a?(ActionController::Parameters) && params[:tax_return].empty? ? {} : return_params.to_h
            next_type = attributes.fetch("return_type", @tax_return.return_type)
            if letter_edit && next_type != "notice" && !params.key?(:expected_fields)
              next render_tax_refused(code: "letter_invalid", record: @tax_return, error: "These details are only for a letter.")
            end
            if letter_edit
              attributes.merge!(TaxReturns::LetterDetails.attributes(letter))
              attributes["jurisdiction"] = TaxReturns::LetterDetails::AGENCIES[letter["agency"]] if letter["agency"]
            elsif @tax_return.notice? && next_type != "notice"
              TaxReturns::LetterDetails::FIELDS.each_key { |field| attributes[field] = nil }
              attributes["form_type"] ||= "general" if @tax_return.letter_subject.present?
            end

            baseline = TaxReturnPayload.edit_fields(@tax_return)
            @tax_return.assign_attributes(attributes)
            conflict = edit_conflicts(baseline, letter_edit)
            next refuse_conflicting_edit(conflict) if conflict.any?
            if letter_edit && next_type != "notice"
              next render_tax_refused(code: "letter_invalid", record: @tax_return, error: "These details are only for a letter.")
            end

            refuse_future_dates!(@tax_return)
            refuse_typed_total!
            refuse_waiver_beside_invoice!
            overtaken = overtaken_facts
            next refuse_overtaken(overtaken) if overtaken.any?

            lock_stage_for_share!(@tax_return)
            @tax_return.save!
          end
          return if performed?

          tax_audit("read", resource: @tax_return, metadata: { unchanged: true }) unless @tax_return.saved_changes?
          render json: { return: detail(@tax_return) }
        end

        # POST /api/v1/tax_practice/returns/:id/transition
        # { tax_workflow_stage_id, tax_return }: the stage must be active and
        # in this organization. Entering the stage the return is already in
        # changes nothing and is logged as a read. The optional tax_return
        # holds the signature (signed or waived) or the filing details that go
        # with the move (MOVE_FACTS): both are saved, or neither is. The optional
        # expected holds the stage_id and facts the person was looking at: a
        # move that would undo what somebody else saved since is refused (409).
        def transition
          facts = move_facts
          return if performed?

          stage = find_tax_record!(TaxWorkflowStage, params[:tax_workflow_stage_id])
          return unless stage

          previous_stage_id = nil
          unchanged = false
          client_email = nil
          # The client email is recorded in the move's transaction, under the
          # return's lock, so a stale concurrent move can't skip it.
          after_record = -> { client_email = client_email_after_move(previous_stage_id) unless unchanged }
          save_return!(@tax_return, stage_change: true, after_record: after_record) do
            @tax_return.lock!
            previous_stage_id = @tax_return.tax_workflow_stage_id
            # FOR SHARE keeps an admin from changing the stage's flags while
            # this return is checked against them.
            locked_stage = TaxWorkflowStage.for_organization(tax_organization).lock("FOR SHARE").find(stage.id)
            unchanged = @tax_return.tax_workflow_stage_id == locked_stage.id
            @tax_return.stage = locked_stage
            @tax_return.assign_attributes(facts)
            refuse_future_dates!(@tax_return)
            overtaken = overtaken_facts
            next refuse_overtaken(overtaken) if overtaken.any?

            @tax_return.save! unless unchanged && facts.empty?
          end
          return if performed?

          if unchanged && !@tax_return.saved_changes?
            tax_audit("read", resource: @tax_return, metadata: { already_in_stage: true })
          end
          client_email ||= client_email_already_recorded if unchanged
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

        # The facts sent with a move, or a rendered refusal. Rails copies a
        # plain { tax_workflow_stage_id } into tax_return, so that one is fine.
        def move_facts
          body = params[:tax_return]
          return {} if body.nil?

          if body.respond_to?(:permit)
            unknown = body.keys - MOVE_FACTS - %w[tax_workflow_stage_id]
            unknown << "signature_status" if body.key?(:signature_status) &&
              TaxReturn::SIGNATURE_COMPLETE_STATUSES.exclude?(body[:signature_status])
            return body.permit(*MOVE_FACTS) if unknown.empty?
          else
            unknown = %w[tax_return]
          end

          render_tax_refused(code: "move_facts_invalid", resource_type: "TaxReturn",
            error: "Only a signed or waived signature, or the filing details, can be saved with a move",
            metadata: { tax_return_id: @tax_return.id, invalid_fields: unknown.first(10).sort })
        end

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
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

        def edit_conflicts(baseline, letter_edit)
          expected = params[:expected_fields]
          return [] unless expected.respond_to?(:key?) || letter_edit

          fields = @tax_return.changed & baseline.keys
          # A letter edit cannot follow a change to the type of this record.
          fields |= [ "return_type" ] if letter_edit || fields.intersect?(TaxReturn::NOTICE_FIELDS)
          fields.select { |field| !expected.respond_to?(:key?) || !expected.key?(field) || expected[field] != baseline[field] }
        end

        def refuse_conflicting_edit(fields)
          @tax_return.reload
          record_tax_audit!("mutation", resource: @tax_return, outcome: "denied", http_status: 409,
            reason: "Return details changed", metadata: { changed_fields: fields })
          render json: { code: "letter_stale", error: "Someone changed these details while you were editing.",
            changed_fields: fields, return: detail(@tax_return) }, status: :conflict
        end

        # The fields this save would change that no longer hold what the person
        # was looking at. The same request sent again changes nothing, so it is
        # never refused.
        def overtaken_facts
          shown = params[:expected]
          return [] unless shown.respond_to?(:key?)

          fields = MOVE_FACTS.select do |field|
            next false unless shown.key?(field) && @tax_return.will_save_change_to_attribute?(field)

            saved = @tax_return.attribute_in_database(field)
            # Typed text is tidied as it is saved, so the same request again
            # brings what is there already.
            next false if saved.is_a?(String) && @tax_return[field].to_s.squish == saved

            (saved.respond_to?(:iso8601) ? saved.iso8601 : saved).presence != shown[field].presence
          end
          moved = shown.key?(:stage_id) && @tax_return.will_save_change_to_tax_workflow_stage_id? &&
            @tax_return.attribute_in_database(:tax_workflow_stage_id) != tax_record_id(shown[:stage_id])
          moved ? [ "tax_workflow_stage_id", *fields ] : fields
        end

        def refuse_overtaken(fields)
          @tax_return.reload
          record_tax_audit!("mutation", resource: @tax_return, outcome: "denied", http_status: 409,
            reason: "Return changed", metadata: { code: "return_changed", changed_fields: fields })
          render json: { code: "return_changed", error: "Someone else changed this return while you had this open.",
            changed_fields: fields, return: detail(@tax_return) }, status: :conflict
        end

        # version names everything in the payload, as the signed-in person sees
        # it; papers_version, what was asked for and every file's state. Each
        # paper counts on its own: two virus checks can finish in the other
        # order than their times say, which leaves the latest time as it was.
        def detail(tax_return)
          payload = return_detail(tax_return)
          payload[:papers_version] = papers_version(tax_return)
          payload.merge(version: Digest::SHA256.hexdigest(payload.to_json).first(32))
        end

        def papers_version(tax_return)
          [ tax_return.documents.for_organization(tax_organization),
            TaxDocumentRequest.for_organization(tax_organization).where(tax_return_id: tax_return.id) ].map do |papers|
            papers.pick(Arel.sql("COUNT(*) || '-' || COALESCE(MD5(STRING_AGG(id || '@' || EXTRACT(EPOCH FROM updated_at), ',' ORDER BY id)), '')"))
          end.join("/")
        end

        def return_detail(tax_return)
          tax_return.reload if tax_return.saved_changes?
          bill = TaxReturns::Bill.for(tax_return)
          bill_delivery = TaxReturns::BillDelivery.payload(tax_return, TaxReturns::BillDelivery.latest(tax_return),
            organization: tax_organization, bill: bill)
          TaxReturnPayload.detail(tax_return, income_sources: tax_return.income_sources.ordered.to_a,
            events: tax_return.workflow_events.chronological.limit(MAX_EVENTS).to_a,
            document_count: tax_return.documents.for_organization(tax_organization).live.count, steps: next_steps,
            bill: bill).merge(review: review(tax_return).payload, bill_delivery: bill_delivery)
        end

        def lane_payload(lane, steps)
          {
            stage_id: lane.stage&.id, name: lane.stage&.name, color: lane.stage&.color, is_active: lane.stage.nil? || lane.stage.is_active,
            total: lane.total, waiting_on_me: lane.own,
            returns: lane.cards.map do |card|
              TaxReturnPayload.summary(card.tax_return, next_step: steps.fetch(card.tax_return.id))
                .merge(new_paper: card.new_paper, days_in_stage: card.days_in_stage)
            end
          }
        end

        # show as { stage ID or nil => how many }.
        def lane_sizes
          pairs = params[:show].to_s.split(",").map do |part|
            id, size = part.split(":", 2)
            [ id == "none" ? nil : tax_record_id(id) || :invalid, bounded_integer(size, 1, TaxReturns::Board::MAX_PER_LANE) ]
          end
          return pairs.to_h if pairs.size <= MAX_LANES && pairs.none? { |id, size| id == :invalid || size.nil? }

          refuse_filter(:show)
        end

        # The one lane asked for, as a list of stage IDs, or nil for every lane.
        def board_lane
          return if performed? || params[:lane].blank?
          return [ nil ] if params[:lane] == "none"

          id = tax_record_id(params[:lane])
          return [ id ] if id && list_query.stages.any? { |stage| stage.id == id && !stage.is_terminal }

          refuse_filter(:lane)
        end

        def lane_payload(lane, steps)
          {
            stage_id: lane.stage&.id, name: lane.stage&.name, color: lane.stage&.color, is_active: lane.stage.nil? || lane.stage.is_active,
            total: lane.total, waiting_on_me: lane.own,
            returns: lane.cards.map do |card|
              TaxReturnPayload.summary(card.tax_return, next_step: steps.fetch(card.tax_return.id))
                .merge(new_paper: card.new_paper, days_in_stage: card.days_in_stage)
            end
          }
        end

        # show as { stage ID or nil => how many }.
        def lane_sizes
          pairs = params[:show].to_s.split(",").map do |part|
            id, size = part.split(":", 2)
            [ id == "none" ? nil : tax_record_id(id) || :invalid, bounded_integer(size, 1, TaxReturns::Board::MAX_PER_LANE) ]
          end
          return pairs.to_h if pairs.size <= MAX_LANES && pairs.none? { |id, size| id == :invalid || size.nil? }

          refuse_filter(:show)
        end

        # The one lane asked for, as a list of stage IDs, or nil for every lane.
        def board_lane
          return if performed? || params[:lane].blank?
          return [ nil ] if params[:lane] == "none"

          id = tax_record_id(params[:lane])
          return [ id ] if id && list_query.stages.any? { |stage| stage.id == id && !stage.is_terminal }

          refuse_filter(:lane)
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
