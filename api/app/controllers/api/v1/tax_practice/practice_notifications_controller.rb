# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Tax Practice notifications (#978), for Tax admins only: list, read,
      # record, edit, mark read and dismiss the organization's notifications.
      # A notification may name a tax client and one of the client's returns
      # or transmittals, never another client's or organization's.
      #
      # Nothing here sends email. Recording an email notification as sent
      # for a demo organization is refused (422 demo_recipient_refused) unless
      # DemoOutbound allows the address. Audit entries carry field names, never
      # subjects, bodies or addresses. A change that changes nothing is logged
      # as a read.
      class PracticeNotificationsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        CREATE_FIELDS = %i[
          kind channel status recipient_email subject body_preview failure_reason tax_client_id tax_return_id tax_transmittal_id
        ].freeze
        UPDATE_FIELDS = %i[status recipient_email subject body_preview failure_reason].freeze
        ID_FIELDS = %w[tax_client_id tax_return_id tax_transmittal_id].freeze
        FILTERS = {
          status: TaxPracticeNotification::STATUSES, channel: TaxPracticeNotification::CHANNELS,
          kind: TaxPracticeNotification::KINDS
        }.freeze
        ID_FILTERS = %i[tax_client_id tax_return_id tax_transmittal_id].freeze

        before_action :require_tax_admin!
        before_action :set_notification, only: %i[show update mark_read dismiss]

        # GET /api/v1/tax_practice/notifications
        def index
          page = bounded_integer(params[:page], 1, 10_000) || 1
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          scope = filtered_scope
          return unless scope

          total = scope.count
          notifications = scope.ordered.offset((page - 1) * per_page).limit(per_page).to_a
          tax_audit("read", metadata: { result_count: notifications.size, total: total,
            filters: (FILTERS.keys + ID_FILTERS).select { |key| params[key].present? }.map(&:to_s) })
          render json: { notifications: notifications.map { |item| TaxTransmittalPayload.notification(item) },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # GET /api/v1/tax_practice/notifications/:id
        def show
          tax_audit("read", resource: @notification)
          render json: { notification: TaxTransmittalPayload.notification(@notification) }
        end

        # POST /api/v1/tax_practice/notifications
        def create
          return unless valid_reference_ids?

          notification = TaxPracticeNotification.new(notification_params(CREATE_FIELDS).merge(
            organization: tax_organization, created_by: current_user
          ))
          @tax_audit_tax_client_id = notification.tax_client_id || notification.tax_return&.tax_client_id ||
            notification.tax_transmittal&.tax_client_id
          save_notification!(notification, created: true)
          render json: { notification: TaxTransmittalPayload.notification(notification) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/notifications/:id
        def update
          change_notification!(notification_params(UPDATE_FIELDS))
        end

        # POST /api/v1/tax_practice/notifications/:id/mark_read
        def mark_read
          change_notification!(status: "read")
        end

        # POST /api/v1/tax_practice/notifications/:id/dismiss
        def dismiss
          change_notification!(status: "dismissed")
        end

        private

        # Automatic client status emails (dedupe_key set) belong to their
        # return's Client emails panel and are never listed or changed here.
        def staff_notifications
          TaxPracticeNotification.where(dedupe_key: nil)
        end

        def set_notification
          @notification = find_tax_record!(staff_notifications, params[:id])
          @tax_audit_tax_client_id = @notification&.tax_client_id
        end

        # Only the fields given; metadata, when sent, is taken whole and
        # checked by the model (an object of plain values) rather than filtered.
        def notification_params(fields)
          body = params.require(:notification)
          permitted = body.permit(*fields).to_h.symbolize_keys
          ID_FIELDS.each { |field| permitted[field.to_sym] = tax_record_id(permitted[field.to_sym]) if permitted.key?(field.to_sym) }
          if body.key?(:metadata)
            raw = body[:metadata]
            permitted[:metadata] = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
          end
          permitted
        end

        def change_notification!(attributes)
          @notification.with_lock do
            @notification.assign_attributes(attributes)
            save_notification!(@notification)
          end
          return if performed?

          tax_audit("read", resource: @notification, metadata: { unchanged: true }) unless @notification.saved_changes?
          render json: { notification: TaxTransmittalPayload.notification(@notification) }
        end

        # Saves and logs the mutation, or logs and renders the refusal (422).
        def save_notification!(notification, created: false)
          unless notification.demo_delivery_permitted?(tax_organization)
            notification.refuse_demo_delivery!
            return render_tax_refused(code: "demo_recipient_refused", record: notification,
              error: "A demo organization can only record email to allow-listed addresses")
          end

          # A savepoint, so a database refusal leaves the caller's row lock
          # transaction usable for the refusal's audit entry.
          TaxPracticeNotification.transaction(requires_new: true) do
            notification.save!
            next unless notification.saved_changes?

            record_tax_audit!("mutation", resource: notification, tax_client_id: notification.tax_client_id, metadata: {
              changed_fields: (notification.saved_changes.keys - %w[id updated_at created_at]).sort, created: created,
              status: notification.status
            })
          end
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: notification.errors.where(:status).any? ? "invalid_status_transition" : "notification_invalid",
            record: notification)
        rescue ActiveRecord::CheckViolation
          render_tax_refused(code: "notification_invalid", resource_type: "TaxPracticeNotification",
            error: "The notification was refused by a database check",
            metadata: { tax_practice_notification_id: notification.id }.compact)
        end

        def valid_reference_ids?
          body = params[:notification]
          return true unless body.respond_to?(:key?)

          invalid = ID_FIELDS.select { |field| body.key?(field) && body[field].present? && tax_record_id(body[field]).nil? }
          return true if invalid.empty?

          render_tax_refused(code: "invalid_reference_id", resource_type: "TaxPracticeNotification", error: "Invalid record ID",
            metadata: { invalid_fields: invalid })
          false
        end

        def filtered_scope
          scope = staff_notifications.for_organization(tax_organization)
          FILTERS.each do |key, allowed|
            value = params[key].presence
            next unless value
            return refuse_filter(key) unless allowed.include?(value)

            scope = scope.where(key => value)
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
