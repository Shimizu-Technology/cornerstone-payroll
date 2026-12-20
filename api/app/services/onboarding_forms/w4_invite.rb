# frozen_string_literal: true

module OnboardingForms
  # Send W-4 invite (onboarding spec v6 §2.3): the employee app invite, to the
  # email on file only, that opens the W-4 after sign-up. A worker who already
  # has an open invite gets a fresh link (the old one stops working); one who
  # already uses the app gets an email that opens the W-4. The W-4 isn't
  # attached and has no link of its own. Signing works exactly as today.
  #
  # Who may send: Cornerstone staff, or a client manager (the people who
  # already manage invites). Never a read-only viewer, and never in a
  # view-only support session. Approval of what comes back stays staff-only.
  class W4Invite
    class Refused < StandardError; end

    Result = Data.define(:send_record, :email_status)
    # A single invite to the same person again waits this long.
    RESEND_COOLDOWN = 10.minutes

    def self.call(...)
      new(...).call
    end

    # batch_send: the queued OnboardingFormSend of a batch, which this fills in.
    # ignore_open_request: a single send replaces an open request; a batch skips it.
    def initialize(employee:, actor:, request: nil, batch_send: nil, ignore_open_request: true, tracker: nil)
      @employee = employee
      @actor = actor
      @request = request
      @batch_send = batch_send
      @ignore_open_request = ignore_open_request
      @tracker = tracker
    end

    def call
      Guard.prevent_impersonated_writes!
      company = @employee.company
      EmployeeLinks.require_invitation_management!(@actor, company)
      row = tracker.row_for(@employee.id, form: "w4")
      raise Refused, "Only active W-2 employees get a W-4 invite." unless row

      raise Refused, row.send_block if row.send_block
      refuse_single_send_limits!(company, row) unless @batch_send
      if row.open_request && !@ignore_open_request && row.last_send&.id != @batch_send&.id
        raise Refused, Batch.already_asked(row.open_request)
      end

      form_request = W4Request.for(row.wording, company: company,
        exempt_deadline: (row.due_on if row.wording == "exempt_renewal"))
      link = EmployeeAppRollout.new(company).latest_access(@employee)
      channel, result = deliver(link, form_request)
      record!(channel: channel, wording: row.wording, link: result[:link], email_status: result[:email_status])
    rescue EmployeeLinks::SignUpAccepted => error
      record_failure!(row&.wording, error.message, status: "failed")
      raise Refused, EmployeeLinks::AppUrl.client_message_for(error.message, @actor)
    rescue EmployeeLinks::Forbidden
      raise
    rescue EmployeeLinks::Error, Refused => error
      message = EmployeeLinks::AppUrl.client_message_for(error.message, @actor)
      record_failure!(row&.wording, message, status: "skipped") if @batch_send
      raise Refused, message
    end

    private

    def tracker
      @tracker ||= Tracker.new(@employee.company, staff: @actor.staff_member?)
    end

    # Single sends count toward the company's daily cap, and the same person
    # can't be emailed again within RESEND_COOLDOWN.
    def refuse_single_send_limits!(company, row)
      if Batch.daily_remaining(company).zero?
        raise Refused, "This company has sent #{Batch::DAILY_CAP} W-4 invites today. Try again tomorrow."
      end
      last = row.last_send
      last_at = last && (last.sent_at || last.created_at)
      return unless last_at && last_at > RESEND_COOLDOWN.ago && %w[queued sent].include?(last.status)

      minutes = ((last_at + RESEND_COOLDOWN - Time.current) / 60.0).ceil
      raise Refused, "An invite just went to #{@employee.display_name}. Wait #{minutes} #{'minute'.pluralize(minutes)} before sending again."
    end

    # [channel, { link:, email_status: }]
    def deliver(link, form_request)
      if link&.active?
        status = W4RequestEmail.deliver(employee: @employee, link: link, form_request: form_request)
        return [ "app_request", { link: link, email_status: status.to_s } ]
      end
      if link&.invited?
        result = EmployeeLinks::Resend.call(link: link, actor: @actor, delivery: "email", request: @request, form_request: form_request)
        return [ "resend", { link: result.link, email_status: result.email_status.to_s } ]
      end

      result = EmployeeLinks::Invite.call(employee: @employee, actor: @actor, delivery: "email", request: @request,
        form_request: form_request)
      [ "invite", { link: result.link, email_status: result.email_status.to_s } ]
    end

    def record!(channel:, wording:, link:, email_status:)
      status = %w[sent captured].include?(email_status) ? "sent" : email_status == "skipped" ? "skipped" : "failed"
      attributes = {
        channel: channel, wording: wording, status: status, email_status: email_status,
        employee_account_link_id: link&.id, sent_at: (Time.current if status == "sent"),
        message: ({ "skipped" => "email is off", "failed" => "email failed" }[status])
      }
      cancelled = false
      revoke_actor = @actor
      send_record = ApplicationRecord.transaction do
        record = if @batch_send
          # The sender may have cancelled the batch while this invite was going
          # out (cancel! doesn't wait for the job). Lock in cancel!'s order,
          # batch then send, and read what it committed.
          batch = OnboardingFormBatch.where(company_id: @employee.company_id).lock.find(@batch_send.onboarding_form_batch_id)
          @batch_send.lock!
          cancelled = batch.cancelled? || @batch_send.status != "queued"
          # The person who cancelled revokes, not the starter (who may have
          # lost access since), and the audit names them.
          revoke_actor = batch.cancelled_by || @actor if cancelled
          @batch_send.update!(attributes.merge(cancelled ? { message: "Batch cancelled while this invite was going out" } : {}))
          @batch_send
        else
          OnboardingFormSend.create!(attributes.merge(company_id: @employee.company_id, employee: @employee, sent_by: @actor))
        end
        AuditLog.record!(
          user: @actor, organization_id: @employee.company.organization_id, company_id: @employee.company_id,
          action: "onboarding_form#w4_invite_#{status}", record_type: "Employee", record_id: @employee.id,
          subject_name: @employee.display_name, event_category: "compliance",
          metadata: { channel: channel, wording: wording, email_status: email_status, send_id: record.id,
            batch_id: record.onboarding_form_batch_id }.compact,
          ip_address: @request&.remote_ip, user_agent: @request&.user_agent, request_id: @request&.request_id
        )
        record
      end
      # A link that went out after the cancel is revoked now, like the ones
      # cancel! revoked. An app-user email can't be unsent; its row says so.
      if cancelled && status == "sent" && %w[invite resend].include?(channel)
        Batch.revoke_link!(send_record, revoke_actor, @request)
      end
      Result.new(send_record: send_record.reload, email_status: email_status)
    end

    def record_failure!(wording, message, status:)
      return unless @batch_send

      # Only a send that is still queued: a cancel (or a finished send)
      # committed meanwhile keeps its status. Locked in cancel!'s order.
      ApplicationRecord.transaction do
        OnboardingFormBatch.where(company_id: @employee.company_id).lock.find(@batch_send.onboarding_form_batch_id)
        @batch_send.lock!
        next unless @batch_send.status == "queued"

        @batch_send.update!(status: status, message: message.to_s.truncate(500), wording: wording || @batch_send.wording)
      end
    end
  end
end
