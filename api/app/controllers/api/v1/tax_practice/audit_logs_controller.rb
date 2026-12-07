# frozen_string_literal: true

require "csv"

module Api
  module V1
    module TaxPractice
      # The Tax audit log viewer and export (#981), for Tax admins only. It
      # reads tax_audit_logs inside the Tax staff scope, so PostgreSQL shows
      # only this organization's entries; the query names the organization
      # too. Payroll's audit_logs are never read or written here.
      #
      # - index: newest first, a keyset cursor (next_cursor) and at most
      #   MAX_PER_PAGE entries a page. Filters: event_category, action_prefix
      #   (the start of an action, such as "api/v1/tax_practice/clients";
      #   Rails reserves "action"), outcome (success,
      #   denied, error), actor_user_id, tax_client_id, resource_type, and
      #   from/to as Guam (ChST) calendar dates. The read is logged.
      # - export: the same filters as CSV or JSON (export_format), at most
      #   MAX_EXPORT_ROWS entries; more is refused (422), never cut short.
      #   The export is recorded in tax_audit_logs, with its filters and row
      #   count, before the file is sent; if that entry can't be written the
      #   file is withheld (503).
      #
      # A refused filter is logged with its name, never its value.
      class AuditLogsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 200
        MAX_EXPORT_ROWS = 5_000
        MAX_RANGE_DAYS = 366
        EXPORT_FORMATS = %w[csv json].freeze
        ACTION_FORMAT = %r{\A[a-z0-9_/#:.-]{1,200}\z}
        RESOURCE_TYPE_FORMAT = /\A[A-Z][A-Za-z0-9:]{0,99}\z/
        CURSOR_FORMAT = /\A(\d{1,20})\.(\d{1,19})\z/
        # Spreadsheet formula triggers (CWE-1236): a leading control character,
        # or =, +, - or @ after any whitespace (no-break space included),
        # control or invisible format characters. Such a cell is written with
        # a leading apostrophe.
        FORMULA_PREFIX = /\A(?:[\x00-\x1f]|[\p{Space}\p{Cc}\p{Cf}]*[=+\-@])/
        CSV_COLUMNS = %w[
          id occurred_at occurred_at_chst event_category action outcome http_status actor_type actor_user_id actor_name
          resource_type resource_id tax_client_id tax_client_name reason request_id ip_address metadata
        ].freeze
        EXPORT_HEADERS = { "Cache-Control" => "private, no-store", "X-Content-Type-Options" => "nosniff" }.freeze

        before_action :require_tax_admin!

        # GET /api/v1/tax_practice/audit_logs
        def index
          scope = filtered_scope
          return unless scope

          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          if params[:cursor].present?
            cursor = parse_cursor(params[:cursor])
            return refuse_filter(:cursor) unless cursor

            scope = scope.where("(tax_audit_logs.occurred_at, tax_audit_logs.id) < (?, ?)", *cursor)
          end
          rows = scope.newest_first.limit(per_page + 1).to_a
          more = rows.size > per_page
          entries = rows.first(per_page)
          tax_audit("read", resource_type: "TaxAuditLog", metadata: { result_count: entries.size, filters: @filters,
            paged: params[:cursor].present? })
          render json: { audit_logs: payloads(entries),
            meta: { per_page: per_page, has_more: more, next_cursor: (cursor_for(entries.last) if more), time_zone: "Pacific/Guam" },
            filter_options: { event_categories: TaxAuditLog::EVENT_CATEGORIES, outcomes: TaxAuditLog::OUTCOMES } }
        end

        # GET /api/v1/tax_practice/audit_logs/export
        def export
          export_format = params[:export_format].presence || "csv"
          return refuse_filter(:export_format) unless EXPORT_FORMATS.include?(export_format)

          scope = filtered_scope
          return unless scope

          rows = scope.newest_first.limit(MAX_EXPORT_ROWS + 1).to_a
          if rows.size > MAX_EXPORT_ROWS
            record_tax_audit!("export", outcome: "denied", http_status: 422, reason: "Export larger than #{MAX_EXPORT_ROWS} entries",
              resource_type: "TaxAuditLog", metadata: { format: export_format, filters: @filters, limit: MAX_EXPORT_ROWS })
            return render json: { error: "More than #{MAX_EXPORT_ROWS} entries match. Narrow the dates or filters, then export again.",
              code: "audit_export_too_large", limit: MAX_EXPORT_ROWS }, status: :unprocessable_content
          end

          entries = payloads(rows)
          body = export_format == "csv" ? csv_for(entries) : JSON.generate({ audit_logs: entries, exported_at: Time.current.utc.iso8601,
            row_count: entries.size, filters: @filters, time_zone: "Pacific/Guam" })
          # Fail closed: the export is on record before a byte of it leaves.
          record_tax_audit!("export", resource_type: "TaxAuditLog", http_status: 200,
            metadata: { format: export_format, row_count: entries.size, filters: @filters })
          EXPORT_HEADERS.each { |name, value| response.headers[name] = value }
          send_data body, filename: export_filename(export_format), disposition: "attachment",
            type: export_format == "csv" ? "text/csv; charset=utf-8" : "application/json; charset=utf-8"
        end

        private

        # The organization's entries narrowed by the filters, or nil after a
        # logged refusal. @filters holds what was applied, for the audit entry.
        def filtered_scope
          @filters = {}
          scope = TaxAuditLog.where(organization_id: tax_organization.id)
          { event_category: TaxAuditLog::EVENT_CATEGORIES, outcome: TaxAuditLog::OUTCOMES }.each do |key, allowed|
            next if params[key].blank?
            return refuse_filter(key) unless allowed.include?(params[key])

            scope = scope.where(key => params[key])
            @filters[key] = params[key]
          end
          %i[actor_user_id tax_client_id].each do |key|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(key => id)
            @filters[key] = id
          end
          if params[:action_prefix].present?
            return refuse_filter(:action_prefix) unless params[:action_prefix].to_s.match?(ACTION_FORMAT)

            scope = scope.where("tax_audit_logs.action LIKE ?", "#{TaxAuditLog.sanitize_sql_like(params[:action_prefix])}%")
            @filters[:action_prefix] = params[:action_prefix]
          end
          if params[:resource_type].present?
            return refuse_filter(:resource_type) unless params[:resource_type].to_s.match?(RESOURCE_TYPE_FORMAT)

            scope = scope.where(resource_type: params[:resource_type])
            @filters[:resource_type] = params[:resource_type]
          end
          date_scope(scope)
        end

        # from/to are Guam calendar days, both inclusive.
        def date_scope(scope)
          from = params[:from].present? ? iso_date(params[:from]) : nil
          to = params[:to].present? ? iso_date(params[:to]) : nil
          return refuse_filter(:from) if params[:from].present? && from.nil?
          return refuse_filter(:to) if params[:to].present? && (to.nil? || (from && (to < from || (to - from).to_i >= MAX_RANGE_DAYS)))

          zone = PayrollBusinessClock.zone
          if from
            scope = scope.where("tax_audit_logs.occurred_at >= ?", zone.local(from.year, from.month, from.day))
            @filters[:from] = from.iso8601
          end
          if to
            next_day = to + 1
            scope = scope.where("tax_audit_logs.occurred_at < ?", zone.local(next_day.year, next_day.month, next_day.day))
            @filters[:to] = to.iso8601
          end
          scope
        end

        def refuse_filter(key)
          tax_audit(action_name == "export" ? "export" : "read", resource_type: "TaxAuditLog", metadata: { invalid_filter: key.to_s })
          render json: { error: "Invalid #{key} filter", code: "invalid_filter" }, status: :unprocessable_content
          nil
        end

        def iso_date(value)
          text = value.to_s
          return nil unless text.match?(TaxPracticeRecord::ISO_DATE)

          date = Date.iso8601(text)
          date if date.year.between?(2000, 2100)
        rescue Date::Error
          nil
        end

        def bounded_integer(value, min, max)
          return nil if value.blank?

          integer = Integer(value.to_s, 10)
          integer if integer.between?(min, max)
        rescue ArgumentError
          nil
        end

        # "<microseconds since the epoch>.<id>" of the last entry shown.
        def cursor_for(entry)
          "#{(entry.occurred_at.to_r * 1_000_000).to_i}.#{entry.id}"
        end

        # nil unless the id is a positive bigint and the time falls in the
        # years the date filters accept, so PostgreSQL never sees an
        # out-of-range timestamp.
        def parse_cursor(value)
          match = value.to_s.match(CURSOR_FORMAT)
          return nil unless match && match[2].to_i.positive? && match[2].to_i <= 2**63 - 1

          time = Time.at(Rational(match[1].to_i, 1_000_000)).utc
          [ time, match[2].to_i ] if time.year.between?(2000, 2100)
        end

        # Staff names for this organization's users (a legacy entry keeps its
        # migrated name) and client display names; never anything else.
        def payloads(entries)
          user_ids = entries.filter_map(&:actor_user_id).uniq
          names = user_ids.empty? ? {} : User.where(id: user_ids, organization_id: tax_organization.id).pluck(:id, :name).to_h
          client_ids = entries.filter_map(&:tax_client_id).uniq
          clients = client_ids.empty? ? {} : TaxClient.for_organization(tax_organization).where(id: client_ids).index_by(&:id)
          entries.map do |entry|
            {
              id: entry.id, occurred_at: entry.occurred_at.utc.iso8601(3),
              occurred_at_chst: entry.occurred_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
              event_category: entry.event_category, action: entry.action, outcome: entry.outcome, http_status: entry.http_status,
              actor_type: entry.actor_type, actor_user_id: entry.actor_user_id,
              actor_name: names[entry.actor_user_id] || entry.legacy_actor_name,
              resource_type: entry.resource_type, resource_id: entry.resource_id, tax_client_id: entry.tax_client_id,
              tax_client_name: clients[entry.tax_client_id]&.display_name, reason: entry.reason, request_id: entry.request_id,
              ip_address: entry.ip_address, user_agent: entry.user_agent, metadata: entry.metadata
            }
          end
        end

        def csv_for(entries)
          CSV.generate do |csv|
            csv << CSV_COLUMNS
            entries.each do |entry|
              csv << CSV_COLUMNS.map do |column|
                value = entry[column.to_sym]
                csv_cell(column == "metadata" ? JSON.generate(value || {}) : value)
              end
            end
          end
        end

        def csv_cell(value)
          return nil if value.nil?

          text = value.to_s
          text.match?(FORMULA_PREFIX) ? "'#{text}" : text
        end

        def export_filename(export_format)
          stamp = Time.current.in_time_zone(PayrollBusinessClock::TIME_ZONE).strftime("%Y%m%d-%H%M")
          "tax-audit-log-#{stamp}-chst.#{export_format}"
        end
      end
    end
  end
end
