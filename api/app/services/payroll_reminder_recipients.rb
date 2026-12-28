# frozen_string_literal: true

# Whose each address on a company's payroll reminder list is, and what that
# person may be sent. Addresses are matched to logins the way portal alerts
# match them (PortalNotificationRecipient's mailbox matching, so a Gmail
# alias is the same mailbox), and access is read with the portal alerts'
# own checks (PortalNotifications::Recipients):
#
#   staff     firm staff who can open this client's work
#   manager   a client login that can open this company and act
#   viewer    a view-only client login for this company
#   no_login  no login uses this address: a plain email, without names,
#             amounts or request titles
#   blocked   a login that is off, whose access ended, or that can't open
#             this company: nothing at all
module PayrollReminderRecipients
  Recipient = Struct.new(:email, :kind, :user, :reason, :same_mailbox_as, keyword_init: true) do
    def sendable? = kind != "blocked" && same_mailbox_as.nil?
    def login? = kind.in?(%w[staff manager viewer])
  end

  NOTES = {
    "login_off" => "This login is turned off, so it gets no reminders.",
    "access_ended" => "This login's access has ended, so it gets no reminders.",
    "no_company_access" => "This login can't open this company, so it gets no reminders.",
    "no_login" => "No login uses this address, so its reminders leave out company names and details.",
    "viewer" => "View-only login, so it gets no Files due or Approve by emails: it can't send files or approve payroll."
  }.freeze

  module_function

  # One entry per address as written (an exact repeat counts once), in list order. With one_per_mailbox,
  # a second address for a mailbox already listed is marked same_mailbox_as
  # and gets nothing (the first one gets the email).
  def for(company, emails, one_per_mailbox: false)
    list = Array(emails).map { |email| email.to_s.strip }.compact_blank.uniq
    users = PortalNotificationRecipient.matching_users_for_emails(list)
      .group_by { |user| PortalNotificationRecipient.canonical_email(user.email) }
    first_for_mailbox = {}
    list.map do |email|
      mailbox = PortalNotificationRecipient.canonical_email(email)
      recipient = classify(company, email, users.fetch(mailbox, []))
      if one_per_mailbox
        first = first_for_mailbox[mailbox] ||= email
        recipient.same_mailbox_as = first unless first == email
      end
      recipient
    end
  end

  # What the reminder settings page shows next to an address, or nil.
  def note(recipient, firm_ops:)
    return "Same mailbox as #{recipient.same_mailbox_as}, so only one email goes there." if recipient.same_mailbox_as
    return NOTES.fetch(recipient.reason) if recipient.kind == "blocked"
    return NOTES.fetch("no_login") if recipient.kind == "no_login"

    NOTES.fetch("viewer") if recipient.kind == "viewer" && firm_ops
  end

  # Said at the top of the reminder settings page when nobody on the list
  # gets reminders (or, with firm tools, Files due and Approve by), or nil.
  def reach_warning(recipients, firm_ops:)
    sendable = recipients.select(&:sendable?)
    return if recipients.empty?
    return "Nobody on this list can get reminders, so none are sent. Add the address of someone who can open this company." if sendable.empty?

    "Only view-only logins can get reminders here, so no Files due or Approve by reminders are sent." if firm_ops && sendable.all? { |recipient| recipient.kind == "viewer" }
  end

  def classify(company, email, users)
    return Recipient.new(email: email, kind: "no_login") if users.empty?

    users.sort_by(&:id).each do |user|
      return Recipient.new(email: email, kind: "staff", user: user) if PortalNotifications::Recipients.staff_can_view_company?(user, company)
      next unless PortalNotifications::Recipients.client_can_view_company?(user, company)

      return Recipient.new(email: email, kind: user.client_viewer? ? "viewer" : "manager", user: user)
    end
    Recipient.new(email: email, kind: "blocked", user: users.min_by(&:id), reason: blocked_reason(company, users))
  end

  def blocked_reason(company, users)
    active = users.select(&:active?)
    return "login_off" if active.empty?

    expired = CompanyAssignment.where(user_id: active.map(&:id), company_id: company.id)
      .where(expires_at: ..Time.current).exists?
    return "access_ended" if expired || active.none? { |user| user.payroll_access_allowed?(deactivate_closed_practice: false) }

    "no_company_access"
  end
end
