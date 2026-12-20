# frozen_string_literal: true

module WorkerStatements
  # The page behind an emailed pay stub link (#880). There is no sign-in: the
  # token is the credential, and it arrives in the request body (never the
  # URL) so it stays out of logs. The page learns the employer, the worker's
  # first name, the pay date and the downloads left; the PDF is the posted
  # pay stub, read live and checked again at each download.
  class LinkAccess
    UNAVAILABLE = {
      "expired" => "This link has expired. Ask your employer to send a new one.",
      "used_up" => "This link has been used the most times it can. Ask your employer to send a new one.",
      "revoked" => "This link was turned off. Ask your employer to send a new one.",
      "failed" => "This link isn't active. Ask your employer to send a new one.",
      "pending" => "This link isn't active. Ask your employer to send a new one.",
      "inactive" => "This link isn't active anymore. Contact your employer if you need your pay stub."
    }.freeze
    NOT_FOUND = "This link isn't valid. Check that you opened the whole link from your email."
    DOWNLOAD_ACTION = "worker_statement#link_downloaded"
    DENIED_ACTION = "worker_statement#link_denied"
    ACTOR_NAME = "Pay stub link"

    # A narrow system lookup returning only [id, company_id], so the real
    # work runs inside TenantScope.with_company under enforced RLS.
    def self.resolve(token)
      digest = WorkerStatementLink.digest(token)
      return unless digest

      TenantScope.as_system(reason: "Resolve worker statement link") do
        WorkerStatementLink.where(token_digest: digest).pick(:id, :company_id)
      end
    end

    def initialize(link_id:)
      @link_id = link_id
    end

    # A link whose pay stub no longer resolves for its own worker (withdrawn,
    # or never theirs) shows as inactive, so the page names no employer,
    # worker, pay date or allowance a download would refuse anyway.
    def summary
      link = WorkerStatementLink.includes(:company, :employee).find(@link_id)
      state = state_for(link)
      reason = state
      reason = "statement_unavailable" if state == "active" && !current_document(link)
      state = "inactive" if reason == "statement_unavailable"
      deny!(link, reason) unless state == "active"
      return { state: state, message: UNAVAILABLE[state], uses_left: 0 } unless state == "active"

      {
        state: state,
        message: nil,
        employer: link.company.name,
        first_name: link.employee.first_name.to_s.squish.presence,
        pay_date: link.pay_date.iso8601,
        period_start: link.period_start&.iso8601,
        period_end: link.period_end&.iso8601,
        expires_at: link.expires_at.iso8601,
        uses_left: link.uses_left
      }
    end

    # Reserves one use under a row lock before reading storage, and gives it
    # back if anything after that fails (the file can't be read, or the audit
    # row can't be written), so concurrent taps can't pass the cap and a
    # failed download never costs a use. The reservation runs under
    # WorkerStatements' company and switch locks (the order a send takes), so
    # a switch-off or a company leaving the program waits for it, and a
    # download after that is refused as inactive.
    def download!
      denial = nil
      company = Company.find(WorkerStatementLink.where(id: @link_id).pick(:company_id) || raise(ActiveRecord::RecordNotFound))
      reserved = begin
        WorkerStatements.with_locked_company(company) do
          link = WorkerStatementLink.lock("FOR UPDATE OF worker_statement_links").includes(:company, :employee).find(@link_id)
          state = state_for(link)
          next denial = [ link, state ] unless state == "active"

          document = current_document(link)
          next denial = [ link, "statement_unavailable" ] unless document

          link.update!(use_count: link.use_count + 1)
          [ link, document ]
        end
      rescue ModuleSwitch::Off
        denial = [ WorkerStatementLink.includes(:company, :employee).find(@link_id), "inactive" ]
      end
      if denial
        deny!(*denial)
        raise gone(denial.last)
      end

      link, document = reserved
      begin
        bytes = stored_bytes(document)
        unless bytes
          raise UnavailableError.new("statement_unavailable", "Your pay stub can't be opened right now. Try again in a few minutes.")
        end

        audit!(link, DOWNLOAD_ACTION, statement_id: link.statement_ref, document_id: document.id,
          uses_left: link.uses_left, revision: document.revision, sha256: document.sha256)
        { body: bytes, filename: "pay-stub-#{link.pay_date.iso8601}.pdf" }
      rescue StandardError
        refund!(link)
        raise
      end
    end

    private

    # A link stops for a worker who is no longer current or not in the link's
    # company, or once the company leaves the program, whatever its own state.
    def state_for(link)
      unless WorkerStatements.available?(link.company) && link.employee&.company_id == link.company_id &&
          WorkerStatements.current_worker?(link.employee)
        return "inactive"
      end

      link.state
    end

    def current_document(link)
      entry = WorkerStatements.find_sendable(link.company_id, link.employee_id, link.statement_ref)
      return unless entry

      WorkerStatements.statements_for(link.company_id, link.employee_id).pdf_document(entry.id)
    end

    def refund!(link)
      WorkerStatementLink.transaction do
        locked = WorkerStatementLink.lock("FOR UPDATE").find(link.id)
        locked.update!(use_count: locked.use_count - 1) if locked.use_count.positive?
      end
    end

    def stored_bytes(document)
      bytes = R2StorageService.new.download(document.storage_key)
      return bytes if bytes && Digest::SHA256.hexdigest(bytes) == document.sha256

      Rails.error.report(StandardError.new("Employee document #{document.id} is missing or changed in storage"), handled: true)
      nil
    rescue R2StorageService::DownloadError => error
      Rails.error.report(error, handled: true)
      nil
    end

    def gone(state)
      message = state == "statement_unavailable" ? "This pay stub isn't available anymore. Ask your employer for help." : UNAVAILABLE.fetch(state)
      Timekeeping::Kiosk::Error.new("link_#{state}", message, status: :gone)
    end

    def deny!(link, reason)
      audit!(link, DENIED_ACTION, reason: reason)
    rescue StandardError => error
      Rails.error.report(error, handled: true, severity: :error, context: { operation: "worker_statement_link_audit" })
    end

    # The link holder is not a signed-in user; the row keeps the request's IP
    # and user agent, never the token.
    def audit!(link, action, **metadata)
      Current.set(actor: AuditActor.system_job(ACTOR_NAME)) do
        AuditLog.record!(
          user: nil, organization_id: link.company.organization_id, company_id: link.company_id,
          action: action, record_type: "WorkerStatementLink", record_id: link.id,
          subject_name: link.employee.full_name, event_category: "employee_portal",
          metadata: { accessed_by: "link_recipient", link_id: link.id, employee_id: link.employee_id, **metadata }
        )
      end
    end
  end
end
