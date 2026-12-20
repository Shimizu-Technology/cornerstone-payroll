# frozen_string_literal: true

module W9IntakeContractors
  # Close intake (spec v5 §4; v3 §5.2): the W-9 request ends and the row
  # stays, inactive, for retention. Open links close and the request is
  # cancelled as intake_closed. A form already signed stays in review.
  class Close
    def self.call!(company:, actor:, employee:, &revalidate)
      Current.prevent_view_as_side_effects!
      OnboardingFormAccess.authorize!(actor, company, :close_intake)

      Employee.transaction do
        company = OnboardingFormAccess.lock_company!(company, actor)
        actor = OnboardingFormAccess.reauthorize!(actor, company, :close_intake, revalidate)
        locked = W9IntakeContractors.lock_intake!(company, employee.id)
        raise Conflict.new(W9IntakeContractors::CLOSED, code: "w9_intake_closed") if locked.w9_intake_closed_at

        now = Time.current
        requests = OnboardingFormRequests.lock_open_w9(locked)
        W9Routes.close_others!(employee: locked, reason: "cancelled", actor: actor, at: now)
        # close_others! cancelled them as sender_cancelled; this is the reason.
        OnboardingFormRequest.where(id: requests.map(&:id)).update_all(cancel_reason: "intake_closed", updated_at: now)
        locked.update!(w9_intake_closed_at: now)
        W9IntakeContractors.audit!(actor: actor, company: company, employee: locked, action: "closed",
          metadata: { request_ids: requests.map(&:id) })
        locked
      end
    end
  end
end
