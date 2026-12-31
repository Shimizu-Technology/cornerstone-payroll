# frozen_string_literal: true

module TaxReturns
  # What Tax staff do with the documents they ask a client for (p2.56): ask
  # for one or several, mark one received (with a file already on the return,
  # or on paper), cancel one, and ask again.
  #
  # Every change locks the return first, then the request (and before it the
  # file, when one is chosen), so two people working on one return take
  # turns, and a client's upload or a finished virus check waits its turn on
  # the request's row. Staff send the status and ask_round they were looking
  # at; if the request has moved on since (the client just sent it, say) the
  # change is refused as stale rather than undoing what happened.
  #
  # The return is locked FOR NO KEY UPDATE: that still makes them take turns,
  # but never blocks a row that only points at the return (a consent being
  # recorded while it holds the file), which would be a deadlock.
  #
  # Call it inside the Tax staff scope. Each method runs in one transaction
  # and yields what it changed there, so the caller's audit entry rolls back
  # with it.
  class DocumentRequests
    MAX_PER_ASK = 20
    MAX_OPEN = 50

    class Refused < StandardError
      attr_reader :code, :status, :fields, :request_id

      def initialize(code, message, status: :unprocessable_content, fields: [], request_id: nil)
        @code = code
        @status = status
        @fields = fields
        @request_id = request_id
        super(message)
      end
    end

    def initialize(tax_return:, actor:)
      @tax_return = tax_return
      @actor = actor
    end

    # items: [{ label, category, note, needed_by }]. All of them are asked
    # for, or none.
    def ask!(items)
      raise refused("document_requests_required", "Say what you need", %w[requests]) if items.empty?
      raise refused("too_many_document_requests", "Ask for up to #{MAX_PER_ASK} at a time", %w[requests]) if items.size > MAX_PER_ASK

      with_locked_return do
        refuse_archived!
        now = Time.current
        requests = items.map { |item| build(item, now) }
        labels = requests.map { |request| label_key(request.label) }
        if (repeated = labels.find { |label| labels.count(label) > 1 })
          raise refused("document_request_repeated", "You listed “#{requests[labels.index(repeated)].label}” twice", %w[label])
        end

        open = scope.needed.pluck(:label).map { |label| label_key(label) }
        if (already = requests.find { |request| open.include?(label_key(request.label)) })
          raise refused("document_request_already_open", "You’re already waiting for “#{already.label}”", %w[label])
        end
        raise too_many_open if open.size + requests.size > MAX_OPEN

        requests.each(&:save!)
        notice = DocumentRequestNotice.enqueue(@tax_return, requests: requests, actor: @actor, now: now)
        yield requests, notice
        requests
      end
    end

    # document_id: a file already on this return; nil means on paper.
    def receive!(id, document_id:, expected:)
      with_locked_return do
        document = document_id && lock_document!(document_id)
        request = lock_request!(id, expected, from: %w[needed])
        request.receive!(via: document ? "staff_file" : "paper", document: document, by: @actor)
        yield request
        request
      end
    end

    def cancel!(id, expected:)
      with_locked_return do
        request = lock_request!(id, expected, from: %w[needed])
        request.update!(status: "cancelled", cancelled_at: Time.current, cancelled_by: @actor, file_problem: nil)
        yield request
        request
      end
    end

    # Asking again for something already in needs a reason the client can act
    # on ("the picture was blurry"); a reminder for one still needed doesn't.
    # A new reason for one still needed starts a new round, like reopening it,
    # so a file chosen for the old instruction isn't taken as the answer. A
    # reminder with no reason leaves the client's instruction as it was.
    # needed_by: a new date, nil to clear it, or :unchanged.
    def ask_again!(id, reason:, expected:, needed_by: :unchanged)
      with_locked_return do
        refuse_archived!
        request = lock_request!(id, expected, from: TaxDocumentRequest::STATUSES)
        reason = reason.to_s.squish.presence
        if request.received? && reason.nil?
          raise refused("ask_again_reason_required", "Tell the client why you need it again", %w[reason], request)
        end

        reopening = !request.needed?
        new_round = reopening || (reason.present? && reason != request.ask_again_reason)
        raise too_many_open(request) if reopening && scope.needed.count >= MAX_OPEN

        now = Time.current
        request.assign_attributes(TaxDocumentRequest.needed_again_attributes) if reopening
        request.assign_attributes(ask_again_reason: reason || (request.ask_again_reason unless reopening), asked_at: now, asked_by: @actor,
          ask_round: request.ask_round + (new_round ? 1 : 0))
        request.needed_by = needed_by unless needed_by == :unchanged
        save_or_refuse!(request)
        notice = DocumentRequestNotice.enqueue(@tax_return, requests: [ request ], actor: @actor, now: now)
        yield request, notice
        request
      end
    end

    private

    def with_locked_return
      TaxReturn.transaction do
        @tax_return.lock!("FOR NO KEY UPDATE")
        yield
      end
    rescue ActiveRecord::RecordNotUnique
      # The one_open_label index: asking again for something already asked for under the same name.
      raise refused("document_request_already_open", "You’re already waiting for something with that name", %w[label])
    end

    def refuse_archived!
      return unless @tax_return.tax_client.archived_at

      raise refused("client_archived", "This client is archived, so you can’t ask them for anything")
    end

    def scope
      TaxDocumentRequest.for_organization(@tax_return.organization_id).where(tax_return_id: @tax_return.id)
    end

    def build(item, now)
      request = TaxDocumentRequest.new(organization_id: @tax_return.organization_id, tax_client_id: @tax_return.tax_client_id,
        tax_return: @tax_return, label: item[:label], category: item[:category], note: item[:note], needed_by: item[:needed_by],
        asked_at: now, asked_by: @actor)
      return request if request.valid?

      raise invalid(request)
    end

    def save_or_refuse!(request)
      raise invalid(request) unless request.valid?

      request.save!
    end

    def invalid(request)
      fields = request.errors.attribute_names.map(&:to_s).uniq.sort
      message = if fields.include?("label") then "Give each document a short name (up to #{TaxDocumentRequest::MAX_LABEL} letters)"
      elsif fields.include?("note") then "A note can be up to #{TaxDocumentRequest::MAX_NOTE} letters"
      elsif fields.include?("ask_again_reason") then "The reason can be up to #{TaxDocumentRequest::MAX_REASON} letters"
      elsif fields.include?("category") then "Choose a valid document type"
      else "That couldn’t be saved"
      end
      refused("document_request_invalid", message, fields, (request if request.persisted?))
    end

    def lock_request!(id, expected, from:)
      request = id && scope.lock.find_by(id: id)
      raise Refused.new("document_request_not_found", "That request isn’t on this return", status: :not_found) unless request

      current = from.include?(request.status) && expected[:status] == request.status && expected[:ask_round] == request.ask_round
      return request if current

      message = case request.status
      when "received" then "“#{request.label}” has come in since you opened this page. Nothing was changed."
      when "cancelled" then "“#{request.label}” is no longer being asked for. Nothing was changed."
      else "“#{request.label}” changed since you opened this page. Nothing was changed."
      end
      raise Refused.new("document_request_changed", message, status: :conflict, request_id: request.id)
    end

    def lock_document!(id)
      document = TaxReturnDocument.live.for_organization(@tax_return.organization_id).where(tax_return_id: @tax_return.id)
        .lock.find_by(id: id)
      raise refused("document_not_on_return", "Choose a file that is on this return", %w[document_id]) unless document
      if %w[infected error].include?(document.scan_status)
        raise refused("document_not_usable", "That file didn’t pass the virus check. Choose another file.", %w[document_id])
      end

      document
    end

    def too_many_open(request = nil)
      refused("too_many_document_requests", "This return is already waiting for #{MAX_OPEN} documents", %w[requests], request)
    end

    def label_key(label)
      label.to_s.squish.downcase
    end

    def refused(code, message, fields = [], request = nil)
      Refused.new(code, message, fields: fields, request_id: request&.id)
    end
  end
end
