# frozen_string_literal: true

module OnboardingForms
  # Send W-4 invite (onboarding spec v6 §2.3), to the email on file only.
  # W4Delivery picks the route (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §3):
  #
  # - An emailed W-4 link for a worker who doesn't use the employee app, when
  #   the company's link choice is on: they verify with an emailed code, then
  #   fill in and sign without a login. A newer link replaces an older one.
  # - Otherwise the employee app: one who already uses it gets an email that
  #   opens the W-4; anyone else the app invite that opens the W-4 after
  #   sign-up (an open invite gets a fresh link, and the old one stops
  #   working). An app send closes any open W-4 link, so a worker never has
  #   two routes.
  #
  # Who may send: Cornerstone staff, or a client manager (the people who
  # already manage invites). Never a read-only viewer, and never in a
  # view-only support session. Approval of what comes back stays staff-only.
  class W4Invite
    class Refused < StandardError; end
    # This send already issued its link, or a cancel took it: issuing again
    # would email a second invite. The issuing transaction rolls back.
    class AlreadyTaken < StandardError; end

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
      reserve_single_send!(company, row) unless @batch_send
      if row.open_request && !@ignore_open_request && row.last_send&.id != @batch_send&.id
        raise Refused, Batch.already_asked(row.open_request)
      end

      form_request = W4Request.for(row.wording, company: company,
        exempt_deadline: (row.due_on if row.wording == "exempt_renewal"))
      link = EmployeeAppRollout.new(company).latest_access(@employee)
      channel, result = deliver_link(company, form_request) if W4Delivery.route_for(@employee, link: link) == :link
      # The app route, also when the worker's app login activated after the
      # link route was chosen (deliver_link rechecks under the lock).
      unless channel
        link = EmployeeAppRollout.new(company).latest_access(@employee.reload)
        close_open_links!(company)
        channel, result = deliver(link, form_request)
      end
      record!(channel: channel, wording: row.wording, link: result[:link], invite: result[:invite], email_status: result[:email_status])
    rescue AlreadyTaken
      Result.new(send_record: (@batch_send || @reserved).reload, email_status: nil)
    rescue EmployeeLinks::SignUpAccepted => error
      message = EmployeeLinks::AppUrl.client_message_for(error.message, @actor)
      record_failure!(row&.wording, message, status: "failed", reason_code: "sign_up_accepted")
      raise Refused, message
    rescue EmployeeLinks::Forbidden => error
      # A batch's job records this itself; a single send settles its row.
      record_failure!(row&.wording, error.message, status: "skipped", reason_code: "forbidden") if @reserved
      raise
    rescue W4LinkService::Error => error
      record_failure!(row&.wording, error.message, status: "skipped", reason_code: "invite_refused", client_safe: true)
      raise Refused, error.message
    rescue EmployeeLinks::Error => error
      message = EmployeeLinks::AppUrl.client_message_for(error.message, @actor)
      record_failure!(row&.wording, message, status: "skipped", reason_code: "invite_refused")
      raise Refused, message
    rescue Refused => error
      # This class's own checks, worded by the tracker for a client in a batch.
      record_failure!(row&.wording, error.message, status: "skipped", reason_code: "not_sendable", client_safe: true)
      raise
    rescue StandardError
      if @reserved
        record_failure!(row&.wording, "Couldn't send this invite. Check the employee's app status.", status: "failed",
          reason_code: "error", client_safe: true)
      end
      raise
    end

    private

    def tracker
      # A batch's results are shown to clients, so a batch send uses client wording.
      @tracker ||= Tracker.new(@employee.company, staff: @actor.staff_member? && @batch_send.nil?)
    end

    # A single send takes its place first: under the company lock that
    # Batch.start! uses, it rechecks the daily cap and the cooldown against
    # the database and creates its queued row, which counts from then on. Two
    # sends at once can't both take the last place, or both email one person.
    def reserve_single_send!(company, row)
      Batch.with_company_lock(company) do
        refuse_single_send_limits!(company)
        @reserved = OnboardingFormSend.create!(company_id: company.id, employee: @employee, form_kind: "w4",
          wording: row.wording, status: "queued", sent_by: @actor)
      end
    end

    # Single sends count toward the company's daily cap, and the same person
    # can't be emailed again within RESEND_COOLDOWN.
    def refuse_single_send_limits!(company)
      if Batch.daily_remaining(company).zero?
        raise Refused, "This company has sent #{Batch::DAILY_CAP} W-4 invites today. Try again tomorrow."
      end
      last = OnboardingFormSend.where(company_id: company.id, employee_id: @employee.id, form_kind: "w4")
        .order(created_at: :desc, id: :desc).first
      last_at = last && (last.sent_at || last.created_at)
      return unless last_at && last_at > RESEND_COOLDOWN.ago && %w[queued sent].include?(last.status)

      minutes = ((last_at + RESEND_COOLDOWN - Time.current) / 60.0).ceil
      raise Refused, "An invite just went to #{@employee.display_name}. Wait #{minutes} #{'minute'.pluralize(minutes)} before sending again."
    end

    # [channel, { link:, email_status: }]
    def deliver(link, form_request)
      if link&.active?
        # Recorded and committed before the email, like an invite: a run that
        # stops after the email can't send it again (Batch.process! settles
        # it as unconfirmed). The provider key is stable per send as well.
        ApplicationRecord.transaction { record_issue!(link, "app_request") }
        status = W4RequestEmail.deliver(employee: @employee, link: link, form_request: form_request,
          idempotency_key: "onboarding-form-send-#{(@batch_send || @reserved).id}")
        return [ "app_request", { link: link, email_status: status.to_s } ]
      end
      if link&.invited?
        result = EmployeeLinks::Resend.call(link: link, actor: @actor, delivery: "email", request: @request, form_request: form_request,
          on_issued: ->(issued) { record_issue!(issued, "resend") })
        return [ "resend", { link: result.link, email_status: result.email_status.to_s } ]
      end

      result = EmployeeLinks::Invite.call(employee: @employee, actor: @actor, delivery: "email", request: @request,
        form_request: form_request, on_issued: ->(issued) { record_issue!(issued, "invite") })
      [ "invite", { link: result.link, email_status: result.email_status.to_s } ]
    end

    # The emailed W-4 link. Issued and recorded on the send in one commit,
    # under the company → employee lock, before the email: a run that stops
    # after it can't email a second link (Batch.process! settles it as
    # unconfirmed), and a cancel can close it. The provider key is stable per
    # send as well. nil when the worker's app login activated since the route
    # was chosen: the app takes the W-4, and no link is issued.
    def deliver_link(company, form_request)
      invite = token = nil
      issued = ApplicationRecord.transaction do
        EmployeeLinks.lock_company!(company.id)
        employee = Employee.where(company_id: company.id).lock("FOR NO KEY UPDATE").find(@employee.id)
        send_row = OnboardingFormSend.where(company_id: company.id).lock.find((@batch_send || @reserved).id)
        unless send_row.status == "queued" && send_row.employee_account_link_id.nil? && send_row.employee_w4_invite_id.nil?
          raise AlreadyTaken
        end
        # Activating or claiming an app login holds this employee lock too
        # (EmployeeLinks::Bind, Claim), so this sees one that committed first.
        next false if W4Delivery.app_user?(employee)

        invite, token = W4LinkService.issue!(employee: employee, actor: @actor)
        send_row.update!(channel: "w4_link", employee_w4_invite_id: invite.id)
        true
      end
      return unless issued

      status = W4LinkEmail.deliver_invite(invite: invite, token: token, form_request: form_request,
        idempotency_key: "onboarding-form-send-#{(@batch_send || @reserved).id}")
      [ "w4_link", { invite: invite, email_status: status.to_s } ]
    end

    # An app send closes the worker's open W-4 links first (W4Routes).
    def close_open_links!(company)
      return unless EmployeeW4Invite.where(company_id: company.id, employee_id: @employee.id, status: "pending").exists?

      ApplicationRecord.transaction do
        EmployeeLinks.lock_company!(company.id)
        employee = Employee.where(company_id: company.id).lock("FOR NO KEY UPDATE").find(@employee.id)
        # deliver_link's lock order (company, employee, send): a run that
        # already recorded a link on this send keeps it open.
        send_row = OnboardingFormSend.where(company_id: company.id).lock.find((@batch_send || @reserved).id)
        raise AlreadyTaken if send_row.employee_w4_invite_id || send_row.employee_account_link_id || send_row.status != "queued"

        W4Routes.close_others!(employee: employee, reason: "app_route", actor: @actor)
      end
    end

    # Before any email, committed: the send names its link (and, for an invite
    # or resend, the generation it issued, inside the invite's own
    # transaction), so a cancel or the sweep can close it, and a recovered run
    # knows an email may have gone, even if this process stops before the
    # email or before record!. Only a queued send with nothing recorded may go
    # ahead; anything else (a cancel committed first, or a recovered run of the
    # same send) raises AlreadyTaken, which rolls the invite back and sends
    # nothing.
    def record_issue!(link, channel)
      send_row = OnboardingFormSend.where(company_id: @employee.company_id).lock.find((@batch_send || @reserved).id)
      # Also not once another run recorded a W-4 link on it (deliver_link).
      unless send_row.status == "queued" && send_row.employee_account_link_id.nil? && send_row.employee_w4_invite_id.nil?
        raise AlreadyTaken
      end

      send_row.update!(channel: channel, employee_account_link_id: link.id,
        invite_generation: (link.invite_generation if %w[invite resend].include?(channel)))
    end

    def record!(channel:, wording:, link:, email_status:, invite: nil)
      status = %w[sent captured].include?(email_status) ? "sent" : email_status == "skipped" ? "skipped" : "failed"
      attributes = {
        channel: channel, wording: wording, status: status, email_status: email_status,
        employee_account_link_id: link&.id, employee_w4_invite_id: invite&.id,
        invite_generation: (link&.invite_generation if %w[invite resend].include?(channel)), sent_at: (Time.current if status == "sent"),
        message: ({ "skipped" => "email is off", "failed" => "email failed" }[status])
      }
      send_record = ApplicationRecord.transaction do
        record = if @batch_send
          # The sender may have cancelled the batch while this invite was going
          # out (cancel! doesn't wait for the job). Lock in cancel!'s order,
          # batch then send, and read what it committed.
          OnboardingFormBatch.where(company_id: @employee.company_id).lock.find(@batch_send.onboarding_form_batch_id)
          @batch_send.lock!
          if @batch_send.status == "queued"
            @batch_send.update!(attributes)
          else
            @batch_send.update!(late_result(email_status))
          end
          @batch_send
        else
          @reserved.lock!
          @reserved.update!(attributes)
          @reserved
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
      Result.new(send_record: send_record.reload, email_status: email_status)
    end

    # The cancel (or the sweep after it) already settled this send while its
    # email went out. Its status, reason and message stay; the email's result
    # is added. A confirmed email gets its send time, and a row the sweep
    # settled as failed only because the time was missing (a newer invite or
    # a sign-up kept the link) reads sent. An app user's cancelled row can't
    # hold a send time and keeps "may have gone out".
    def late_result(email_status)
      late = { email_status: email_status }
      return late unless %w[sent captured].include?(email_status) && @batch_send.sent_at.nil?

      case @batch_send.status
      when "revoke_pending", "revoked", "revoke_failed" then late.merge(sent_at: Time.current)
      when "failed"
        late.merge(status: "sent", sent_at: Time.current, **(@batch_send.reason_code == "unconfirmed" ? { reason_code: nil, message: nil } : {}))
      else late
      end
    end

    # The send keeps text anyone may read; a staff starter's refusal (which
    # can name a login and its role) goes to staff_message only.
    def record_failure!(wording, detail, status:, reason_code:, client_safe: false)
      send_row = @batch_send || @reserved
      return unless send_row

      message = client_safe ? detail : Batch.client_safe_message(detail, @actor)
      Batch.settle_queued_send!(send_row, status: status, message: message, reason_code: reason_code,
        staff_message: (detail.to_s.truncate(500) if detail.to_s != message), wording: wording || send_row.wording)
    end
  end
end
