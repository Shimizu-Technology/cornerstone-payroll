# frozen_string_literal: true

# How a Form W-4 reached payroll, in the words staff and managers read on the
# profile, the onboarding checklist and the printed W-4 summary. One place, so
# an online-signed W-4 is never labelled paper anywhere.
module W4SigningChannel
  EMAILED_LINK = "Signed online through an emailed link"
  EMPLOYEE_APP = "Signed online in the employee app"
  ASSISTED = "Signed in person on a Cornerstone device"
  PAPER = "Paper form"

  module_function

  # The channel of one signature. nil means the form came on paper.
  def for_signature(signature)
    return PAPER unless signature
    return ASSISTED if signature.assisted_in_person?
    return EMAILED_LINK if signature.employee_w4_invite_id.present? || signature.emailed_link?

    EMPLOYEE_APP
  end

  # The channel of an election, or nil for one that wasn't a received form
  # (imports, staff keying, agency letters, default withholding).
  def for_election(election)
    case election.source
    when "employee_esigned" then for_signature(election.employee_w4_signature)
    when "paper" then PAPER
    end
  end

  def online?(label)
    [ EMAILED_LINK, EMPLOYEE_APP, ASSISTED ].include?(label)
  end
end
