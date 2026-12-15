# frozen_string_literal: true

module Timekeeping
  # "Send me my pay stub" at a shared kiosk (#880), for the worker whose PIN
  # was just checked: no worker ID comes from the tablet. It records a request
  # for staff (or the worker's time supervisor) to fulfil or dismiss. The
  # shared screen learns only that the request reached the office, never a
  # pay date, an amount or an address. One open request per worker, and a
  # few a day.
  class KioskStatementRequests < Kiosk
    ACTION = "timekeeping_kiosk#statement_requested"
    SENT_MESSAGE = "Your request was sent to the office."
    ALREADY_MESSAGE = "You already asked. The office will send your pay stub to your email on file."

    def request_statement!(company_id:, device_id:, device_token:, session_token:)
      with_fenced_kiosk_punch_locks(
        company_id: company_id, device_id: device_id, device_token: device_token, session_token: session_token
      ) do |locked_company, _activation, device, session, _site, employee, _subject, _assignment, recheck|
        unless WorkerStatements.company_usable?(locked_company.organization, locked_company)
          raise NotFoundError.new("statement_requests_off", "Pay stub requests aren't available at this time clock.")
        end

        # A real company's cutoff switch, FOR SHARE, so a switch-off waits.
        Timekeeping::RealCompanyRollout.with_opt_in!(locked_company) do
          WorkerStatements.lock_worker!(employee.id)
          now = recheck.call(Time.current)
          if WorkerStatementRequest.open.exists?(company_id: locked_company.id, employee_id: employee.id)
            next { "status" => "already_requested", "message" => ALREADY_MESSAGE }
          end

          WorkerStatements.check_limit!(:kiosk_requests,
            WorkerStatementRequest.where(company_id: locked_company.id, employee_id: employee.id), now)
          request = WorkerStatementRequest.create!(company: locked_company, employee: employee, source: "kiosk", scope: "latest")
          audit_kiosk_event!(
            company: locked_company,
            device: device,
            action: ACTION,
            record_type: "WorkerStatementRequest",
            record_id: request.id,
            metadata: { request_id: request.id, kiosk_device_id: device.id, kiosk_session_id: session.id, employee_id: employee.id }
          )
          { "status" => "requested", "message" => SENT_MESSAGE }
        end
      end
    end
  end
end
