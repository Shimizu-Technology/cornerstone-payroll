# frozen_string_literal: true

require "securerandom"
require "set"

module Timekeeping
  module Cutover
    # A kiosk-only worker's pay stub request, made through the real services
    # for the rolled-back statement rehearsals (p4.02 continuity, p5.03
    # retirement). The caller runs every method inside the company scope and
    # a savepoint it rolls back: a paired kiosk and a worker session are made
    # the way a real one is, then the kiosk statement request, the staff view
    # of it and the blind delivery contract run through
    # Timekeeping::KioskStatementRequests and WorkerStatements::Delivery.
    # Sending itself is never tried; the request is dismissed instead.
    class KioskStatementRehearsal
      MAX_CANDIDATES = 50
      KIOSK_RESPONSE_KEYS = %w[status message].freeze
      STAFF_REQUEST_KEYS = %i[id employee_id full_name source status requested_at resolved_at].freeze
      STAFF_WORKER_KEYS = %i[employee_id full_name email_on_file open_request_id].freeze
      STAFF_STATEMENT_KEYS = %i[id pay_date period_start period_end sent_today sent_total can_send].freeze
      LEGACY_READ_PATTERN = /\b(?:FROM|JOIN)\s+"?((?:time_tracking|aire)_\w+)"?/i
      LEGACY_WRITE_PATTERN = /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+"?((?:time_tracking|aire)_\w+)"?/i
      # The live legacy clock: its connection, its imports and everything
      # AIRE. Frozen paid-hours history (allocations) is payroll data a pay
      # stub's own reads may touch; nothing may write any legacy table.
      LEGACY_CLOCK_TABLES = /\A(?:time_tracking_sources|time_tracking_imports|aire_\w+)\z/

      attr_reader :company

      def initialize(company:, now:, label:)
        @company = company
        @now = now
        @label = label
      end

      def operator
        User.where(organization_id: company.organization_id).order(:id).first
      end

      # [worker, site_id, nil] for the first current worker with no employee
      # app login, assigned to an active site, with an address on file and a
      # statement to send; otherwise [nil, nil, reason].
      def candidate
        with_login = EmployeeAccountLink.where(company_id: company.id, status: %w[invited active]).select(:employee_id)
        with_request = WorkerStatementRequest.open.where(company_id: company.id).select(:employee_id)
        candidates = Employee.where(company_id: company.id).where.not(id: with_login).where.not(id: with_request).order(:id)
          .limit(MAX_CANDIDATES).to_a.select { |employee| WorkerStatements.current_worker?(employee, @now) }
        return [ nil, nil, "no_kiosk_only_worker_available" ] if candidates.empty?

        sited = candidates.filter_map { |employee| [ employee, site_id(employee) ] }.reject { |_employee, site_id| site_id.nil? }
        return [ nil, nil, "no_kiosk_site_assignment" ] if sited.empty?

        with_email = sited.select { |employee, _site_id| WorkerStatements.on_file_email(employee, verified: false) }
        return [ nil, nil, "no_kiosk_worker_with_email_on_file" ] if with_email.empty?

        found = with_email.detect { |employee, _site_id| WorkerStatements.sendable(company.id, employee.id, limit: 1).any? }
        return [ nil, nil, "no_kiosk_worker_with_sendable_statement" ] unless found

        [ found.first, found.last, nil ]
      end

      def site_id(employee)
        assignment = TimekeepingWorkerAssignment.active.where(company_id: company.id, employee_id: employee.id).first
        assignment&.sites&.merge(TimekeepingSite.active)&.order(:id)&.first&.id
      end

      # A kiosk created, paired and opened for the worker by their PIN (and
      # worker code, where the time clock asks for one).
      def session!(worker, site_id, operator)
        kiosk = Timekeeping::Kiosk.new
        authorize = ->(_locked) { operator }
        created = kiosk.create_device!(company: company, site_id: site_id, name: @label, authorize: authorize)
        device_id = created.dig(:device, :id)
        paired = kiosk.pair_device!(company_id: company.id, device_id: device_id, pairing_code: created.fetch(:pairing_code))
        device_token = paired.fetch("device_token")
        started = if Timekeeping::KioskSettings.for(company).pin_only?
          pin = kiosk.assign_worker_pin!(company: company, employee_id: worker.id, authorize: authorize, mode: "generate").fetch(:pin)
          kiosk.start_worker_session!(company_id: company.id, device_id: device_id, device_token: device_token, pin: pin)
        else
          code = "CONT-#{worker.id}"
          pin = format("%06d", SecureRandom.random_number(900_000) + 100_000)
          kiosk.configure_worker_credential!(company: company, employee_id: worker.id, worker_code: code, pin: pin, authorize: authorize)
          kiosk.start_worker_session!(company_id: company.id, device_id: device_id, device_token: device_token, pin: pin, worker_code: code)
        end
        { device_id: device_id, device_token: device_token, session_token: started.fetch("session_token") }
      end

      # The request at the kiosk, a second one refused, staff seeing and
      # listing it, then dismissing it. Booleans and a count only.
      def statement_path!(worker, operator, session)
        requests = Timekeeping::KioskStatementRequests.new
        ask = -> { requests.request_statement!(company_id: company.id, **session) }
        first = ask.call
        request = WorkerStatementRequest.open.find_by(company_id: company.id, employee_id: worker.id)
        again = ask.call

        delivery = WorkerStatements::Delivery.new
        help = delivery.help_payload(company: company, actor: operator, scope: WorkerStatements::STAFF_SCOPE)
        row = help.fetch(:requests).detect { |item| request && item[:id] == request.id.to_s }
        listed = delivery.worker_statements(company: company, actor: operator, scope: WorkerStatements::STAFF_SCOPE, employee_id: worker.id)
        dismissed = delivery.dismiss_request!(company: company, request_id: request.id, reason: @label,
          scope: WorkerStatements::STAFF_SCOPE, authorize: ->(_locked) { operator })

        {
          "request_recorded" => first["status"] == "requested" && request&.open? == true,
          "kiosk_response_blind" => first.keys.sort == KIOSK_RESPONSE_KEYS.sort && again.keys.sort == KIOSK_RESPONSE_KEYS.sort,
          "second_request_refused" => again["status"] == "already_requested",
          "request_visible_to_staff" => row.present?,
          "staff_views_blind" => staff_views_blind?(row, help, listed),
          "statement_available_to_send" => listed.fetch(:statements).any? { |entry| entry[:can_send] },
          "sendable_statements" => listed.fetch(:statements).size,
          "email_on_file" => listed.dig(:worker, :email_on_file) == true,
          "request_dismissible" => dismissed.dig(:request, :status) == "dismissed" && request.reload.status == "dismissed"
        }
      end

      # Runs the block and returns [its result, the legacy tables its SQL read
      # from the live clock, the frozen history tables it read, and the legacy
      # tables it wrote], each sorted.
      def watching_legacy_tables
        legacy = { clock_reads: Set.new, history_reads: Set.new, writes: Set.new }
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| scan(payload[:sql].to_s, legacy) }
        begin
          outcome = yield
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end
        [ outcome, legacy[:clock_reads].to_a.sort, legacy[:history_reads].to_a.sort, legacy[:writes].to_a.sort ]
      end

      private

      def scan(sql, legacy)
        sql.scan(LEGACY_READ_PATTERN) do |(table)|
          name = table.downcase
          legacy[LEGACY_CLOCK_TABLES.match?(name) ? :clock_reads : :history_reads] << name
        end
        sql.scan(LEGACY_WRITE_PATTERN) { |(table)| legacy[:writes] << table.downcase }
      end

      def staff_views_blind?(row, help, listed)
        return false unless row

        (row.keys - STAFF_REQUEST_KEYS).empty? &&
          help.fetch(:workers).all? { |worker| (worker.keys - STAFF_WORKER_KEYS).empty? } &&
          (listed.fetch(:worker).keys - STAFF_WORKER_KEYS).empty? &&
          listed.fetch(:statements).all? { |entry| (entry.keys - STAFF_STATEMENT_KEYS).empty? }
      end
    end
  end
end
