# frozen_string_literal: true

# W-9 requests (onboarding spec v5 §1, §10.2; v3 §5.1, §5.4).
#
# A request opens when a W-9 link is sent with the company's hr.form_requests
# gate open, and a resend updates the same open row. It closes when the form
# arrives (signed, or paper received), and is cancelled when someone stops it
# or the worker can no longer complete it. Every write happens inside the
# company → employee lock its caller holds; W9Routes.close_others! locks open
# requests after the W-9 links and app links, ORDER BY id.
module OnboardingFormRequests
  class Conflict < StandardError; end

  DUE_BUSINESS_DAYS = 3
  # What W9Notifications::InviteEmail.deliver_invite answers once the email has
  # left. skipped, failed, bounced and complained didn't reach anyone.
  DISPATCHED_STATUSES = %w[sent captured delivered delayed].freeze
  # How a W9Routes close reason ends an open request. Reasons not listed
  # (reissued, email_changed, recipient_reported) leave it open: the sender
  # fixes the address or resends, which updates the same request.
  ROUTE_OUTCOMES = {
    "signed_elsewhere" => { status: "closed", close_reason: "signed" },
    "paper_received" => { status: "closed", close_reason: "paper_received" },
    "cancelled" => { status: "cancelled", cancel_reason: "sender_cancelled" },
    "deactivated" => { status: "cancelled", cancel_reason: "deactivated" },
    "terminated" => { status: "cancelled", cancel_reason: "terminated" },
    "reclassified" => { status: "cancelled", cancel_reason: "reclassified" }
  }.freeze

  module_function

  # Called by W9InviteService.create! under its company → employee lock, after
  # the new link exists. Without the gate nothing is recorded, so a company
  # that hasn't opened form requests sees no change. The deadline starts with
  # the email (start_deadline!).
  def record_w9_sent!(employee:, invite:, actor:, at: Time.current)
    return unless actor.is_a?(User) && OnboardingFormAccess.gate_open?(employee.company)

    request = lock_open_w9(employee).first
    if request
      request.update!(employee_w9_invite: invite, channel: "w9_link")
      return request
    end

    OnboardingFormRequest.create!(
      company_id: employee.company_id, employee: employee, form_kind: "w9", channel: "w9_link",
      employee_w9_invite: invite, requested_by: actor, requested_at: at,
      request_key: SecureRandom.uuid
    )
  end

  # After the W-9 email: the first one that goes out starts the deadline, and a
  # resend keeps it. The link is already sent, so a failure here is logged,
  # not raised; the next resend starts the deadline instead.
  def start_deadline!(request, delivery_status:, at: Time.current)
    return unless request && request.due_on.nil? && DISPATCHED_STATUSES.include?(delivery_status.to_s)

    OnboardingFormRequest.transaction(requires_new: true) do
      Company.lock.find(request.company_id)
      Employee.where(company_id: request.company_id).lock.find(request.employee_id)
      locked = OnboardingFormRequest.where(company_id: request.company_id).lock.find(request.id)
      locked.update!(due_on: due_on_after(at)) if locked.open? && locked.due_on.nil?
    end
  rescue StandardError => error
    Rails.logger.error("[OnboardingFormRequests] deadline request=#{request.id} error=#{error.class}")
  end

  # Open W-9 requests for a worker whose row the caller has locked.
  def lock_open_w9(employee)
    OnboardingFormRequest.open_requests.w9
      .where(company_id: employee.company_id, employee_id: employee.id).order(:id).lock.to_a
  end

  # From W9Routes.close!: the locked requests end the way the route did.
  def apply_route_close!(requests, reason:, actor:, at:)
    outcome = ROUTE_OUTCOMES[reason]
    return [] unless outcome

    user = actor if actor.is_a?(User)
    requests.each do |request|
      request.update!(outcome.merge(closed_at: at, closed_by: user))
    end
  end

  # Cancel by a person (spec v5 §4: staff or a client manager). The W-9 link
  # closes with it. A form already signed stays in review.
  def cancel!(request:, actor:, &revalidate)
    Current.prevent_view_as_side_effects!
    company = request.company
    OnboardingFormAccess.authorize!(actor, company, :cancel_request)

    OnboardingFormRequest.transaction do
      company = OnboardingFormAccess.lock_company!(company, actor)
      actor = OnboardingFormAccess.reauthorize!(actor, company, :cancel_request, revalidate)
      employee = Employee.where(company_id: company.id).lock.find(request.employee_id)
      locked = OnboardingFormRequest.where(company_id: company.id).find(request.id)
      raise Conflict, "This request is no longer open." unless locked.open?

      W9Routes.close_others!(employee: employee, reason: "cancelled", actor: actor)
      locked.reload
      AuditLog.record!(
        user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "onboarding_form_request#cancelled", record_type: "OnboardingFormRequest", record_id: locked.id,
        event_category: "compliance", metadata: { employee_id: employee.id, form_kind: locked.form_kind }
      )
      locked
    end
  end

  def due_on_after(at)
    date = PayrollBusinessClock.date_for(at)
    DUE_BUSINESS_DAYS.times { date = BankingCalendar.next_business_day(date, calendar: BankingCalendar::DEFAULT_CALENDAR) }
    date
  rescue ArgumentError
    PayrollBusinessClock.date_for(at) + DUE_BUSINESS_DAYS
  end

  def serialize(request)
    {
      id: request.id,
      employee_id: request.employee_id,
      form_kind: request.form_kind,
      channel: request.channel,
      status: request.status,
      close_reason: request.close_reason,
      cancel_reason: request.cancel_reason,
      requested_at: request.requested_at.utc.iso8601,
      requested_by_id: request.requested_by_id,
      due_on: request.due_on&.iso8601,
      closed_at: request.closed_at&.utc&.iso8601,
      employee_w9_invite_id: request.employee_w9_invite_id
    }
  end
end
