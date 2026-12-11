# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Numbered Tax document transmittals (#978). Every Tax staff role may
      # list, read, create, edit, advance and download them, in a Tax-only
      # organization too: nothing here needs Firm Operations or a company.
      #
      # A new transmittal is numbered PREFIX-YYYY-NNNN under the
      # organization's settings lock, so concurrent creates never collide; a
      # number taken some other way is a logged 422, never a 500. Only a
      # draft can be edited or deleted. Status moves forward through
      # transition (draft, sent, acknowledged), which may add a Tax Practice
      # notification when the organization's settings ask for one.
      #
      # Every read, download, change and refusal is logged to tax_audit_logs
      # with field names only.
      class TaxTransmittalsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        EDITABLE = %i[tax_return_id transmittal_date notes recipient_name recipient_email].freeze
        ITEM_FIELDS = %i[kind title description quantity amount_cents].freeze
        ID_FIELDS = %w[tax_client_id tax_return_id].freeze
        ID_FILTERS = %i[tax_client_id tax_return_id].freeze
        NOTIFY = {
          "sent" => [ :notify_on_transmittal_sent, "transmittal_sent", "marked sent" ],
          "acknowledged" => [ :notify_on_transmittal_acknowledged, "transmittal_acknowledged", "acknowledged" ]
        }.freeze
        # status=open lists what is still in hand (draft and sent).
        OPEN_STATUSES = %w[draft sent].freeze
        PDF_HEADERS = { "Cache-Control" => "private, no-store", "X-Content-Type-Options" => "nosniff" }.freeze

        before_action :set_transmittal, only: %i[show update destroy transition pdf]

        # GET /api/v1/tax_practice/transmittals
        # Filters: q, status (draft, sent, acknowledged or open), tax_client_id, tax_return_id.
        def index
          page = bounded_integer(params[:page], 1, 10_000) || 1
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          scope = filtered_scope
          return unless scope

          total = scope.count
          transmittals = scope.includes(:tax_client, :tax_return, :created_by).ordered
            .offset((page - 1) * per_page).limit(per_page).to_a
          # The search text may hold a name, so only whether one was sent is logged.
          tax_audit("read", metadata: { result_count: transmittals.size, total: total, searched: params[:q].present?,
            filters: (ID_FILTERS + [ :status ]).select { |key| params[key].present? }.map(&:to_s) })
          render json: { transmittals: transmittals.map { |transmittal| TaxTransmittalPayload.summary(transmittal) },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # GET /api/v1/tax_practice/transmittals/:id
        def show
          tax_audit("read", resource: @transmittal)
          render json: { transmittal: TaxTransmittalPayload.detail(@transmittal) }
        end

        # POST /api/v1/tax_practice/transmittals
        def create
          return unless valid_reference_ids? && valid_items_shape?

          client = find_tax_record!(TaxClient, params.dig(:transmittal, :tax_client_id))
          return unless client

          @tax_audit_tax_client_id = client.id
          if client.archived?
            return render_tax_refused(code: "tax_client_archived", resource_type: "TaxTransmittal",
              error: "Transmittals can't be added to an archived client")
          end

          transmittal = nil
          TaxTransmittal.transaction do
            transmittal = TaxTransmittal.create_numbered!(
              transmittal_params.merge(tax_client: client, created_by: current_user, status: "draft"),
              organization: tax_organization
            )
            record_mutation!(transmittal, created: true, metadata: { transmittal_number: transmittal.transmittal_number })
          end
          render json: { transmittal: TaxTransmittalPayload.detail(transmittal) }, status: :created
        rescue ActiveRecord::RecordInvalid => error
          refuse_invalid(error.record)
        rescue TaxTransmittal::NumberingFailed
          render_tax_refused(code: "transmittal_numbering_exhausted", resource_type: "TaxTransmittal",
            error: "This year's transmittal numbers are used up")
        rescue ActiveRecord::RecordNotUnique
          render_tax_refused(code: "transmittal_number_conflict", resource_type: "TaxTransmittal",
            error: "That transmittal number is already taken. Try again.")
        rescue ActiveRecord::CheckViolation
          refuse_check_violation
        end

        # PATCH /api/v1/tax_practice/transmittals/:id
        # Drafts only. An edit that changes nothing is logged as a read.
        def update
          if params[:transmittal].respond_to?(:key?) && params[:transmittal].key?(:status)
            return render_tax_refused(code: "use_transition", resource_type: "TaxTransmittal",
              error: "Change a transmittal's status with POST /transmittals/:id/transition",
              metadata: { tax_transmittal_id: @transmittal.id })
          end
          return unless valid_reference_ids? && valid_items_shape?

          result = guarded_write do
            @transmittal.lock!
            next :not_editable unless @transmittal.editable?

            @transmittal.assign_attributes(transmittal_params)
            @transmittal.save!
            next :unchanged unless @transmittal.saved_changes?

            record_mutation!(@transmittal)
          end
          return if performed?
          return refuse_not_editable if result == :not_editable

          tax_audit("read", resource: @transmittal, metadata: { unchanged: true }) if result == :unchanged
          render json: { transmittal: TaxTransmittalPayload.detail(@transmittal) }
        end

        # DELETE /api/v1/tax_practice/transmittals/:id
        # Drafts only; the number isn't reused.
        def destroy
          result = guarded_write do
            @transmittal.lock!
            next :not_editable unless @transmittal.editable?
            next :has_notifications if @transmittal.notifications.exists?

            @transmittal.destroy!
            record_tax_audit!("mutation", resource_type: "TaxTransmittal", resource_id: @transmittal.id,
              metadata: { deleted: true, transmittal_number: @transmittal.transmittal_number })
          end
          return if performed?
          return refuse_not_editable if result == :not_editable
          if result == :has_notifications
            return render_tax_refused(code: "transmittal_has_notifications", record: @transmittal,
              error: "This transmittal has notifications, so it can't be deleted")
          end

          head :no_content
        end

        # POST /api/v1/tax_practice/transmittals/:id/transition
        # { status: "sent" | "acknowledged" }. Entering the status it already
        # has changes nothing and is logged as a read.
        def transition
          target = params[:status].to_s
          unless TaxTransmittal::STATUSES.include?(target)
            return render_tax_refused(code: "invalid_status", resource_type: "TaxTransmittal", error: "Unknown status",
              metadata: { tax_transmittal_id: @transmittal.id })
          end

          previous = nil
          guarded_write do
            @transmittal.lock!
            previous = @transmittal.status
            next if previous == target

            @transmittal.advance_to(target)
            @transmittal.save!
            notification = notify_transition(target)
            record_mutation!(@transmittal, metadata: { from_status: previous, to_status: target,
              notification_id: notification&.id }.compact)
          end
          return if performed?

          tax_audit("read", resource: @transmittal, metadata: { already_in_status: true }) if previous == target
          render json: { transmittal: TaxTransmittalPayload.detail(@transmittal), previous_status: previous }
        end

        # GET /api/v1/tax_practice/transmittals/:id/pdf
        # The download is logged whatever happens while the PDF is built: a
        # layout failure is a 422 recorded on the same download entry.
        def pdf
          generator = TaxTransmittalPdfGenerator.new(@transmittal, organization: tax_organization)
          tax_audit("download", resource: @transmittal, metadata: { transmittal_number: @transmittal.transmittal_number,
            status: @transmittal.status, demo: generator.demo? })
          bytes = generator.generate
          PDF_HEADERS.each { |name, value| response.headers[name] = value }
          send_data bytes, filename: generator.filename, type: "application/pdf", disposition: "attachment"
        rescue Prawn::Errors::CannotFit
          render json: { error: "This transmittal can't be laid out as a PDF; shorten its items or notes",
            code: "transmittal_pdf_unrenderable" }, status: :unprocessable_content
        end

        private

        def set_transmittal
          @transmittal = find_tax_record!(TaxTransmittal, params[:id])
          @tax_audit_tax_client_id = @transmittal&.tax_client_id
        end

        def transmittal_params
          permitted = params.require(:transmittal).permit(*EDITABLE, items: ITEM_FIELDS)
          permitted[:items] = [] if params[:transmittal].key?(:items) && params[:transmittal][:items].blank?
          permitted[:tax_return_id] = tax_record_id(permitted[:tax_return_id]) if permitted.key?(:tax_return_id)
          permitted
        end

        # Runs the block in a transaction. A refusal (from the model, the
        # database's lifecycle guard or a check constraint) is logged and
        # rendered as 422 after the transaction has rolled back.
        def guarded_write(&)
          TaxTransmittal.transaction(&)
        rescue ActiveRecord::RecordInvalid => error
          refuse_invalid(error.record)
        rescue ActiveRecord::CheckViolation => error
          return refuse_check_violation unless error.message.include?(TaxTransmittalGuards::LIFECYCLE_ERROR)

          render_tax_refused(code: "transmittal_not_editable", record: @transmittal,
            error: "A sent transmittal can't be edited, deleted or moved back")
        end

        def refuse_invalid(record)
          if record.is_a?(TaxPracticeSetting)
            return render_tax_refused(code: "tax_practice_settings_invalid", record: record,
              error: "The organization's Tax Practice settings are invalid; a Tax admin must fix them first")
          end

          code = record.errors.where(:status).any? ? "invalid_status_transition" : "tax_transmittal_invalid"
          render_tax_refused(code: code, record: record)
        end

        # A row the model accepted but a database check refused (for example
        # items whose stored size exceeds the limit): a logged 422, never a 500.
        def refuse_check_violation
          render_tax_refused(code: "tax_transmittal_invalid", resource_type: "TaxTransmittal",
            error: "The transmittal was refused by a database check", metadata: { tax_transmittal_id: @transmittal&.id }.compact)
        end

        def refuse_not_editable
          render_tax_refused(code: "transmittal_not_editable", record: @transmittal,
            error: "Only a draft transmittal can be edited or deleted")
        end

        def record_mutation!(transmittal, created: false, metadata: {})
          record_tax_audit!("mutation", resource: transmittal, tax_client_id: transmittal.tax_client_id, metadata: {
            changed_fields: (transmittal.saved_changes.keys - %w[id updated_at created_at]).sort, created: created
          }.merge(metadata))
        end

        # The notification the organization's settings ask for, if any. No
        # taxpayer name goes in its subject.
        def notify_transition(target)
          flag, kind, verb = NOTIFY.fetch(target)
          return unless TaxPracticeSetting.current_for(tax_organization).public_send(flag)

          TaxPracticeNotification.create!(organization: tax_organization, tax_client_id: @transmittal.tax_client_id,
            tax_return_id: @transmittal.tax_return_id, tax_transmittal: @transmittal, kind: kind, channel: "in_app",
            subject: "Transmittal #{@transmittal.transmittal_number} #{verb}", created_by: current_user,
            metadata: { transmittal_number: @transmittal.transmittal_number, status: target })
        end

        # items, when sent, must be blank (clears them) or a list of objects
        # with only the known fields; anything else is refused rather than
        # ignored, filtered or emptied.
        def valid_items_shape?
          body = params[:transmittal]
          return true unless body.respond_to?(:key?) && body.key?(:items)

          raw = body[:items]
          return true if raw.nil? || raw == "" || raw == []
          known = ITEM_FIELDS.map(&:to_s)
          return true if raw.is_a?(Array) && raw.all? do |item|
            (item.is_a?(ActionController::Parameters) || item.is_a?(Hash)) && (item.keys.map(&:to_s) - known).empty?
          end

          render_tax_refused(code: "transmittal_items_invalid", resource_type: "TaxTransmittal",
            error: "items must be a list of objects with kind, title, description, quantity and amount_cents only",
            metadata: { invalid_fields: %w[items], tax_transmittal_id: @transmittal&.id }.compact)
          false
        end

        def valid_reference_ids?
          body = params[:transmittal]
          return true unless body.respond_to?(:key?)

          invalid = ID_FIELDS.select { |field| body.key?(field) && body[field].present? && tax_record_id(body[field]).nil? }
          return true if invalid.empty?

          render_tax_refused(code: "invalid_reference_id", resource_type: "TaxTransmittal", error: "Invalid record ID",
            metadata: { invalid_fields: invalid })
          false
        end

        def filtered_scope
          scope = TaxTransmittal.for_organization(tax_organization).search(params[:q])
          if params[:status] == "open"
            scope = scope.where(status: OPEN_STATUSES)
          elsif params[:status].present?
            return refuse_filter(:status) unless TaxTransmittal::STATUSES.include?(params[:status])

            scope = scope.where(status: params[:status])
          end
          ID_FILTERS.each do |key|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(key => id)
          end
          scope
        end

        def refuse_filter(key)
          tax_audit("read", metadata: { invalid_filter: key.to_s })
          render json: { error: "Unknown #{key} filter", code: "invalid_filter" }, status: :unprocessable_content
          nil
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
