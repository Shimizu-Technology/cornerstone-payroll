# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # "New return" in one save, for every Tax staff role: a new client or one
      # the firm has, their return with its fee, and the papers to ask for.
      # Everything is saved or nothing is, history, audit entries and the
      # client's email included.
      #
      # The fields, checks, audit entries and refusals are the ones of adding a
      # client, adding a return and asking for documents (TaxClientWrites,
      # TaxReturnWrites, TaxDocumentRequestWrites, TaxReturns::DocumentRequests).
      # This adds only what joining them needs:
      #
      # - A new client with the name or phone of one the firm has is offered
      #   back (409 tax_client_exists, with matches) until confirmed_client_ids
      #   names every match, so the second yes is about clients staff have seen.
      # - request_key makes a person's repeated request answer with what their
      #   first one saved (200, repeated), or 409 start_already_saved when the
      #   details changed in between. It is kept in the return's "created" history
      #   entry, which nothing can edit, with a keyed digest of the details.
      # - Starts in one firm take turns, so two people can't both miss the other.
      class TaxReturnStartsController < BaseController
        include TaxClientWrites
        include TaxReturnWrites
        include TaxDocumentRequestWrites

        LOCK_NAMESPACE = 0x54535254
        MAX_MATCHES = 20
        DIGEST_SALT = "tax return start request v1"

        # What stopped the start, once its transaction has rolled back.
        class Stopped < StandardError
          attr_reader :render

          def initialize(&render)
            @render = render
            super("Tax return start stopped")
          end
        end

        # POST /api/v1/tax_practice/returns/start
        # { request_key, tax_client_id or client: {...}, confirmed_client_ids: [...],
        #   tax_return: {...}, requests: [{ label, category, note, needed_by }],
        #   letter: { agency, subject, printed_on, no_answer_by } }
        def create
          return unless valid_start?

          items = params[:requests].blank? ? [] : requested_items
          return unless items

          client = TaxClient.new(client_params.merge(organization: tax_organization)) if new_client?
          tax_return = TaxReturn.new
          requests = []
          notice = nil
          TaxReturn.transaction(requires_new: true) do
            take_turns!
            stop_if_repeated!
            client = client ? add_client!(client) : existing_client!
            tax_return.assign_attributes(return_attributes(client))
            refuse_future_dates!(tax_return)
            add_return!(tax_return)
            requests = ask_for(tax_return, items) { |recorded| notice = recorded } if items.any?
          end
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization) if new_client?
          render json: payload(tax_return, requests: requests, notice: notice), status: :created
        rescue Stopped => stopped
          stopped.render.call
        rescue TaxReturns::DocumentRequests::Refused => error
          render_tax_refused(code: error.code, error: error.message, resource_type: "TaxDocumentRequest",
            metadata: { invalid_fields: error.fields.presence }.compact)
        rescue ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid => error
          if error.is_a?(ActiveRecord::RecordInvalid) && error.record.is_a?(TaxClient)
            return render_tax_refused(code: "tax_client_invalid", record: error.record)
          end

          render_return_refused(tax_return, error)
        end

        private

        def new_client?
          params[:tax_client_id].blank?
        end

        def request_key
          params[:request_key]
        end

        def valid_start?
          unless request_key.is_a?(String) && request_key.match?(TaxReturnPayment::REQUEST_KEY)
            return refuse("request_key_invalid", "Send a request key")
          end
          if params[:client].respond_to?(:permit) != new_client?
            return refuse("tax_client_required", "Choose the client, or add someone new")
          end
          if new_client? && names_payroll_company?
            refuse_payroll_link
            return false
          end
          if params.key?(:service_type_ids) || (new_client? && params[:client].key?(:service_type_ids))
            return refuse("service_types_not_accepted", "Choose services on the client's page")
          end
          return refuse("tax_return_required", "Say which return to start") unless params[:tax_return].respond_to?(:permit)

          valid_reference_ids? && valid_fee_line_items_shape? && valid_letter?
        end

        def letter_details
          return unless params[:letter].respond_to?(:permit)

          params[:letter].permit(:agency, :subject, :printed_on, :no_answer_by).to_h
        end

        def valid_letter?
          return true unless params.key?(:letter)

          letter = letter_details
          unless letter && params.dig(:tax_return, :return_type) == "notice"
            return refuse("letter_invalid", "Choose what the letter is about")
          end
          return refuse("letter_agency_invalid", "Choose who sent the letter") unless TaxReturns::LetterDetails::AGENCIES.key?(letter["agency"])
          unless letter["subject"].is_a?(String) && letter["subject"].squish.length.between?(1, 200)
            return refuse("letter_subject_invalid", "Enter what the letter is about")
          end
          if letter["printed_on"].present? && !TaxReturns::LetterDetails.date?(letter["printed_on"])
            return refuse("letter_printed_on_invalid", TaxReturns::LetterDetails::DATE_MESSAGE)
          end

          unless TaxReturns::LetterDetails.date?(params.dig(:tax_return, :notice_received_on))
            return refuse("letter_received_on_invalid", TaxReturns::LetterDetails::DATE_MESSAGE)
          end

          answer_by = params.dig(:tax_return, :due_on)
          if answer_by.present? && !TaxReturns::LetterDetails.date?(answer_by)
            return refuse("letter_answer_by_invalid", TaxReturns::LetterDetails::DATE_MESSAGE)
          end
          if letter["no_answer_by"] == true ? answer_by.present? : answer_by.blank?
            return refuse("letter_answer_by_required", "Enter the answer-by date or say the letter has no date")
          end
          true
        end

        def refuse(code, error)
          render_tax_refused(code: code, error: error, resource_type: "TaxReturn")
          false
        end

        # One start at a time in a firm, until this transaction ends.
        def take_turns!
          TaxReturn.connection.execute(
            TaxReturn.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, hashint8(?))", LOCK_NAMESPACE, tax_organization.id ])
          )
        end

        # Only among this person's own starts: a key is theirs, and their
        # entries are found by index while the firm's lock is held.
        def stop_if_repeated!
          event = TaxReturn.uncached do
            TaxReturnWorkflowEvent.for_organization(tax_organization)
              .where(actor_user_id: current_user.id, event_type: "return_created")
              .find_by("tax_return_workflow_events.metadata ->> 'request_key' = ?", request_key)
          end
          return unless event

          same = ActiveSupport::SecurityUtils.secure_compare(event.metadata["request_digest"].to_s, request_digest)
          raise Stopped.new { same ? render_repeated(event.tax_return) : render_already_saved(event.tax_return) }
        end

        def existing_client!
          id = tax_record_id(params[:tax_client_id])
          client = id && TaxClient.for_organization(tax_organization).lock("FOR SHARE").find_by(id: id)
          raise Stopped.new { find_tax_record!(TaxClient, nil) } unless client

          @tax_audit_tax_client_id = client.id
          raise Stopped.new { refuse_archived_client } if client.archived?

          client
        end

        def add_client!(client)
          client.valid? || raise(ActiveRecord::RecordInvalid, client)
          known = TaxClient.for_organization(tax_organization).possible_matches(client)
            .where.not(id: confirmed_client_ids).order(:id).limit(MAX_MATCHES).to_a
          raise Stopped.new { render_matches(client, known) } if known.any?

          create_tax_client!(client)
          client
        end

        def confirmed_client_ids
          ids = params[:confirmed_client_ids]
          ids.is_a?(Array) ? ids.filter_map { |id| tax_record_id(id) } : []
        end

        def return_attributes(client)
          attributes = return_params.merge(organization: tax_organization, tax_client: client,
            tax_workflow_stage_id: tax_record_id(params.dig(:tax_return, :tax_workflow_stage_id)))
          letter = letter_details
          return attributes unless letter

          # Keep the existing return uniqueness rule. Two physical letters can
          # have the same subject, so use a distinct form label on a collision.
          form = letter["subject"].squish.first(60)
          same_year = TaxReturn.for_organization(tax_organization).where(
            tax_client_id: client.id, tax_year: attributes[:tax_year], return_type: "notice"
          )
          if same_year.exists?(form_type: form)
            stem = form.first(42)
            number = 2
            number += 1 while same_year.exists?(form_type: "#{stem} · Letter #{number}")
            form = "#{stem} · Letter #{number}"
          end
          attributes.merge(TaxReturns::LetterDetails.attributes(letter).merge(form_type: form,
            jurisdiction: TaxReturns::LetterDetails::AGENCIES.fetch(letter["agency"])))
        end

        def add_return!(tax_return)
          lock_stage_for_share!(tax_return)
          tax_return.save!
          metadata = { request_key: request_key, request_digest: request_digest }
          record_return_write!(tax_return, created: true, event_metadata: metadata)
        end

        def ask_for(tax_return, items)
          TaxReturns::DocumentRequests.new(tax_return: tax_return, actor: current_user).ask!(items) do |requests, notice|
            requests.each { |request| audit_document_request!(request, %w[category label needed_by note status], notice: notice) }
            yield notice
          end
        end

        # Keyed, because the details hold a name, a phone and a birth date.
        def request_digest
          @request_digest ||= OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key(DIGEST_SALT, 32),
            JSON.generate(TimeTracking::CanonicalPayload.canonicalize(
              tax_client_id: params[:tax_client_id].to_s, client: (client_params.to_h if new_client?),
              tax_return: return_params.to_h, stage: params.dig(:tax_return, :tax_workflow_stage_id).to_s,
              requests: (params[:requests].presence || []).map { |item| item.permit(*DOCUMENT_REQUEST_FIELDS).to_h },
              **(letter_details ? { letter: letter_details } : {})
            )))
        end

        def render_repeated(tax_return)
          tax_audit("read", resource: tax_return, tax_client_id: tax_return.tax_client_id, metadata: { repeated: true })
          render json: payload(tax_return, requests: tax_return.document_requests.ordered.to_a, repeated: true)
        end

        def render_already_saved(tax_return)
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: tax_return,
            tax_client_id: tax_return.tax_client_id, reason: "A start with this key is already saved",
            metadata: { code: "start_already_saved" })
          render json: { error: "This return was already started before your last changes. Open it to change it.",
            code: "start_already_saved", return: TaxReturnPayload.summary(tax_return) }, status: :conflict
        end

        def render_matches(client, known)
          record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource_type: "TaxClient",
            reason: "A client with this name or phone exists", metadata: { code: "tax_client_exists", matched_client_ids: known.map(&:id) })
          same_name = known.find { |match| match.spoken_name.casecmp?(client.spoken_name) }
          error = same_name ? "We already have a #{same_name.spoken_name}." :
            "We already have #{known.first.spoken_name} with the same phone or business."
          render json: { error: error, code: "tax_client_exists", matches: known.map { |match|
            { id: match.id, name: match.spoken_name, client_type: match.client_type, business_name: match.business_name, phone: match.phone,
              archived: match.archived? }
          } }, status: :conflict
        end

        def payload(tax_return, requests:, notice: nil, repeated: false)
          { return: TaxReturnPayload.summary(tax_return), client: TaxClientPayload.summary(tax_return.tax_client),
            document_requests: requests.map { |request| TaxDocumentRequestPayload.summary(request) },
            client_email: notice && TaxReturns::StageNotice.payload(notice), repeated: repeated }
        end
      end
    end
  end
end
