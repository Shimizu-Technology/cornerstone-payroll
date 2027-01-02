# frozen_string_literal: true

class AuditLogPresenter
  REPORT_FORMAT_SUFFIXES = %w[pdf csv xlsx ascii].freeze
  REPORT_NAMES = {
    "payroll_register" => "payroll register",
    "payroll_summary_by_employee" => "payroll summary by employee",
    "deductions_contributions" => "deductions and contributions report",
    "paycheck_history" => "paycheck history",
    "retirement_plans" => "retirement plans report",
    "installment_loans" => "installment loans report",
    "tax_summary" => "tax summary",
    "ytd_summary" => "year-to-date summary",
    "annual_payroll_summary" => "annual payroll summary",
    "employee_pay_history" => "employee pay history",
    "form_941_gu" => "Form 941 preparation report",
    "quarterly_compliance_packet" => "quarterly compliance packet",
    "quarterly_compliance_packet_swica" => "SWICA wage record",
    "w2_gu" => "W-2GU report",
    "form_1099_nec" => "1099-NEC report",
    "full_print_package" => "full payroll print package",
    "transmittal_log" => "transmittal log"
  }.freeze
  VERBS = {
    "employee_pay_stubs#notice_bounced" => "recorded a bounced pay stub correction email for",
    "employee_pay_stubs#notice_complained" => "recorded a spam complaint about the pay stub correction email for",
    "employee_w9#invite_bounced" => "recorded a bounced W-9 invite email for",
    "employee_w4#signed" => "signed a Form W-4",
    "employee_w4#submitted" => "sent a Form W-4 for review",
    "employee_w4#applied" => "applied a Form W-4",
    "employee_w4#invalid" => "returned a Form W-4",
    "employee_w9#signed" => "signed a Form W-9",
    "employee_w9#applied" => "applied a Form W-9",
    "employee_w9#applied_for_exception" => "applied a Form W-9 (TIN applied for)",
    "employee_w9#invalid" => "returned a Form W-9",
    "employee_w9#invite_complained" => "recorded a spam complaint about the W-9 invite email for",
    "view_as#started" => "viewed as",
    "practice_session#started" => "started practicing as",
    "practice_session#ended" => "stopped practicing",
    "companies#create" => "created",
    "client_operating_profile.update" => "updated the operating profile for",
    "test_workspace#create" => "created the test workspace",
    "companies#created" => "created",
    "employees#created" => "created the employee record for",
    "pay_periods#created" => "created the pay period",
    "authentication#signed_in" => "signed in",
    "authentication#mfa_required_denied" => "was denied payroll access because multi-factor authentication was required",
    "employee_app#runtime_protection_denied" => "was refused employee app access because runtime security protections were not enforced",
    "client_documents#create" => "uploaded",
    "admin_client_documents#create" => "uploaded",
    "client_documents#destroy" => "deleted",
    "admin_client_documents#destroy" => "deleted",
    "portal_documents#reviewed" => "reviewed",
    "portal_documents#opened" => "opened",
    "portal_documents#preview" => "previewed",
    "portal_documents#download" => "downloaded",
    "client_documents#archive" => "archived",
    "admin_client_documents#archive" => "archived",
    "admin_client_documents#unarchive" => "unarchived",
    "client_portal_threads#create" => "started conversation",
    "client_portal_threads#opened" => "opened conversation",
    "client_portal_threads#mark_read" => "marked read",
    "client_portal_threads#resolved" => "resolved conversation",
    "client_portal_threads#reopened" => "reopened conversation",
    "client_portal_threads#update" => "updated conversation",
    "client_portal_messages#create" => "sent a message in",
    "client_team_access#change_request" => "requested a team access change in",
    "portal_file_requests#create" => "requested a file in",
    "portal_file_requests#respond" => "sent a requested file in",
    "portal_file_requests#mark_wrong_file" => "said the sent file was wrong in",
    "portal_file_requests#accept" => "accepted a requested file in",
    "portal_file_requests#ask_again" => "asked again for a file in",
    "portal_file_requests#withdraw" => "withdrew a file request in",
    "payroll_submissions#create" => "sent payroll files for",
    "payroll_submission_periods#acknowledge" => "confirmed receipt of payroll files for",
    "payroll_submissions#open_import" => "opened payroll files in import review for",
    "payroll_submission_periods#import" => "imported payroll files for",
    "payroll_submission_periods#resolve_source" => "recorded a source disposition for",
    "payroll_submission_periods#start_review" => "started reviewing",
    "payroll_submission_periods#change_done" => "marked a client change done for",
    "payroll_submission_periods#change_not_done" => "marked a client change not done for",
    "payroll_submission_periods#start_payroll" => "started a payroll from the client's files for",
    "payroll_submission_periods#approve" => "approved the draft for",
    "payroll_submission_periods#request_changes" => "requested a change to the draft for",
    "payroll_submission_periods#mark_paid" => "marked paid",
    "payroll_submission_drafts#create" => "saved a staff-only draft for",
    "payroll_submission_drafts#post" => "posted a draft for review for",
    "notification_settings#update" => "updated email alert settings for",
    "portal_notification_recipients#update" => "updated the account team for",
    "employees#create" => "added",
    "employees#update" => "updated",
    "employee_organization#update" => "updated roles or departments for",
    "employees#confirm_same_person_email" => "confirmed a same-person login email for",
    "employees#clear_shared_email" => "cleared a shared or placeholder email for",
    "employee_contact_hygiene#mark_placeholder_email" => "marked a placeholder email",
    "employee_contact_hygiene#unmark_placeholder_email" => "removed a placeholder email",
    "employee_contact_hygiene#clear_shared_emails" => "cleared a shared or placeholder email for",
    "employee#compensation_changed" => "changed compensation for",
    "employees#destroy" => "terminated",
    "employees#reactivate" => "reactivated",
    "employees#reveal_tax_id" => "viewed the full Social Security number for",
    "employee_notes#create" => "added a staff note for",
    "employee_notes#hide" => "hid a staff note for",
    "employee_notes#reveal" => "viewed a hidden staff note for",
    "client_employees#create" => "added",
    "client_employees#update" => "updated",
    "employee_change_requests#superseded" => "replaced a pending address request for",
    "users#created" => "created the user account for",
    "users#updated" => "updated the user account for",
    "users#activated" => "activated the user account for",
    "users#deactivated" => "deactivated the user account for",
    "users#deleted" => "deleted the user account for",
    "users#invitation_resent" => "resent an invitation to",
    "users#create" => "created the user account for",
    "users#update" => "updated the user account for",
    "users#deactivate" => "deactivated the user account for",
    "users#destroy" => "deleted the user account for",
    "company_assignments#bulk_update" => "updated client access for",
    "pay_periods#create" => "created the pay period",
    "pay_periods#run_payroll" => "calculated payroll for",
    "pay_periods#add_usual_pay" => "added the usual pay for salaried people to",
    "pay_periods#approve" => "approved payroll for",
    "pay_periods#unapprove" => "reopened payroll approval for",
    "pay_periods#commit" => "processed payroll for",
    "pay_periods#destroy" => "deleted the pay period",
    "pay_periods#update" => "updated the pay period",
    "pay_periods#generate_fit_check" => "generated the FIT check for",
    "pay_periods#connected_fit_check" => "connected the existing FIT check to payroll liabilities for",
    "pay_periods#void" => "voided payroll for",
    "pay_periods#correct_pay_date" => "corrected the pay date for",
    "checks#update_check_number" => "updated the check number for",
    "checks#check_number_updated" => "updated the check number for",
    "non_employee_checks#update" => "updated",
    "non_employee_checks#updated" => "updated",
    "check_print_runs#generated" => "generated a check print package for",
    "check_print_runs#confirmed" => "confirmed printed checks for",
    "correct_committed_pay_date" => "corrected the committed pay date for",
    "create_correction_run" => "created a correction run for",
    "void_pay_period" => "voided payroll for",
    "reopen_unpaid" => "reopened unpaid payroll for",
    "payroll_item#fit_override" => "changed final Guam income tax withholding for",
    "timekeeping_shift_review#decide" => "reviewed the time for",
    "timekeeping_shift_review#auto_approve" => "automatically approved the time for",
    "timekeeping_shift_review#correct" => "corrected the time for",
    "timekeeping_shift#auto_close" => "closed a shift that was never clocked out for",
    "timekeeping_shift#staff_assisted_clock_in" => "clocked in",
    "timekeeping_shift#staff_assisted_clock_out" => "clocked out",
    "timekeeping_shift#staff_assisted_break_start" => "started a break for",
    "timekeeping_shift#staff_assisted_break_end" => "ended a break for",
    "timekeeping_shift#staff_assisted_entry" => "entered time for",
    "timekeeping_shift#request_change" => "asked for a time change for",
    "timekeeping_period_lock#lock" => "locked the time for",
    "timekeeping_period_lock#unlock" => "unlocked the time for",
    "timekeeping_leave_request#submit" => "asked for time off for",
    "timekeeping_leave_request#approve" => "approved time off for",
    "timekeeping_leave_request#decline" => "declined time off for",
    "timekeeping_leave_request#cancel" => "cancelled time off for"
  }.freeze
  # Forms events (W-4, W-9 and the forms tracker), so Activity never shows a
  # raw key like "w4 invite sent". Any forms action missing here falls back to
  # its recorded words, with "W-4" and "W-9" spelled properly.
  FORM_VERBS = {
    "onboarding_form#w4_invite_sent" => "sent a W-4 invite to",
    "onboarding_form#w4_invite_skipped" => "made a W-4 invite without emailing it for",
    "onboarding_form#w4_invite_failed" => "couldn't email a W-4 invite to",
    "onboarding_form#w9_invite_sent" => "sent a W-9 invite to",
    "onboarding_form#w9_invite_skipped" => "made a W-9 invite without emailing it for",
    "onboarding_form#w9_invite_failed" => "couldn't email a W-9 invite to",
    "onboarding_form#batch_started" => "started sending forms for",
    "onboarding_form#batch_finished" => "finished sending forms for",
    "onboarding_form#batch_cancelled" => "cancelled a forms send for",
    "onboarding_form#revoke_failed" => "couldn't close a cancelled form link for",
    "onboarding_form#paper_not_found" => "recorded that no paper form was found for",
    "onboarding_form#redo_all_on" => "asked everyone for new forms at",
    "onboarding_form#redo_all_off" => "stopped asking everyone for new forms at",
    "employee_w4#link_created" => "created a W-4 link for",
    "employee_w4#links_closed" => "closed open W-4 links for",
    "employee_w4#paper_recorded" => "recorded a paper W-4 for",
    "employee_w4#paper_corrected" => "corrected a paper W-4 for",
    "employee_w4#ssn_mismatch" => "flagged an SSN mismatch on a W-4 for",
    "employee_w4#exempt_lapsed" => "ended an expired W-4 exemption for",
    "employee_w4#agency_letter_recorded" => "recorded an agency withholding letter for",
    "employee_w4#masked_copy" => "opened a masked W-4 copy for",
    "employee_w4#agency_copy" => "opened an agency W-4 copy for",
    "employee_w4#employee_copy" => "downloaded their W-4 copy",
    "employee_w4#in_person_copy_issued" => "gave a W-4 copy in person to",
    "employee_w4#assisted_launched" => "started an in-person W-4 for",
    "employee_w4#assisted_redeemed" => "opened an in-person W-4 for",
    "employee_w4#assisted_cancelled" => "cancelled an in-person W-4 for",
    "employee_w4#assisted_aborted" => "stopped an in-person W-4 for",
    "employee_w4#assisted_ssn_mismatch" => "flagged an SSN mismatch on an in-person W-4 for",
    "employee_w4#assisted_signout_unverified" => "ended an in-person W-4 without verifying sign-out for",
    "employee_w9#invite_created" => "created a W-9 invite for",
    "employee_w9#invites_revoked_after_email_change" => "closed W-9 invites after an email change for",
    "employee_w9#routes_closed" => "closed open W-9 routes for",
    "employee_w9#quarantined" => "quarantined a W-9 for",
    "employee_w9#quarantine_released" => "released a quarantined W-9 for",
    "employee_w9#incident_access" => "opened a W-9 incident for",
    "employee_w9#masked_copy" => "opened a masked W-9 copy for",
    "employee_w9#agency_copy" => "opened an agency W-9 copy for",
    "employee_w9#apply_tin_read" => "read the TIN to apply a W-9 for"
  }.freeze
  # Headlines that are whole without a subject: "Jordan Kline downloaded their W-4 copy".
  SUBJECTLESS_ACTIONS = %w[employee_w4#employee_copy].freeze

  SETTINGS_ACTIONS = {
    "update_company_workweek" => "changed the workweek",
    "confirm_company_workweek" => "confirmed the workweek",
    "approve_payday_exception" => "approved an exception to the payday rule",
    "reports#update_quarterly_compliance_packet_task" => "updated the quarterly compliance packet task",
    "reports#update_federal_deposit_schedule_determination" => "saved how often this client deposits federal taxes",
    "reports#confirm_federal_deposit_schedule_determination" => "confirmed how often this client deposits federal taxes",
    "reports#second_review_federal_deposit_schedule_determination" =>
      "checked, as second reviewer, how often this client deposits federal taxes",
    "reports#start_quarterly_compliance_packet_workflow" => "started the quarterly compliance packet checklist",
    "reports#w2_gu_preflight" => "checked the W-2s before filing",
    "reports#w2_gu_mark_ready" => "marked the W-2s ready to file"
  }.freeze
  MODULE_ACTIONS = {
    "module_switch#turned_on" => "turned on",
    "module_switch#turned_off" => "turned off",
    "organization_module_switch#turned_on" => "turned on",
    "organization_module_switch#turned_off" => "turned off"
  }.freeze
  RECORD_ACTIONS = {
    "create" => "added", "update" => "updated", "destroy" => "deleted",
    "delete" => "deleted", "archive" => "archived", "restore" => "restored",
    "approve" => "approved", "reject" => "rejected", "cancel" => "cancelled",
    "send" => "sent", "open" => "opened", "confirm" => "confirmed",
    "add" => "added", "apply" => "applied", "assign" => "assigned", "attach" => "attached", "clear" => "cleared",
    "convert" => "converted", "copy" => "copied", "correct" => "corrected", "decline" => "declined",
    "discard" => "discarded", "download" => "downloaded", "export" => "downloaded", "grant" => "granted",
    "import" => "imported", "lock" => "locked", "mark" => "marked", "publish" => "published",
    "receive" => "received", "refresh" => "refreshed", "remove" => "removed", "replace" => "replaced",
    "resolve" => "resolved", "retry" => "retried", "reverse" => "reversed", "review" => "reviewed",
    "revoke" => "removed", "save" => "saved", "submit" => "sent", "unarchive" => "restored",
    "undo" => "undid", "unlock" => "unlocked", "verify" => "checked", "void" => "voided",
    "waive" => "waived", "withdraw" => "withdrew"
  }.freeze
  # Actions named for what happened, with the verb last: "settings_updated".
  # Each reads as that person's doing. Ones that don't, such as a failure, are
  # left out and keep their own words.
  PAST_ACTIONS = {
    "added" => "added", "approved" => "approved", "archived" => "archived", "assigned" => "assigned",
    "cancelled" => "cancelled", "changed" => "changed", "cleared" => "cleared", "configured" => "set up",
    "confirmed" => "confirmed", "converted" => "converted", "corrected" => "corrected", "created" => "created",
    "deactivated" => "turned off", "deleted" => "deleted", "disabled" => "turned off", "downloaded" => "downloaded",
    "exported" => "downloaded", "granted" => "granted", "issued" => "issued", "paid" => "paid",
    "published" => "published", "reactivated" => "turned back on", "recorded" => "recorded", "removed" => "removed",
    "renewed" => "renewed", "renamed" => "renamed", "requested" => "asked for", "reversed" => "reversed",
    "reviewed" => "reviewed", "revoked" => "removed", "saved" => "saved", "submitted" => "sent",
    "unlocked" => "unlocked", "updated" => "updated", "withdrawn" => "withdrew"
  }.freeze

  def self.preload_pay_period_subjects(logs)
    return load_pay_period_subjects(logs) if TenantScope.current

    TenantScope.as_system(reason: "Load audit subjects from already-authorized audit events") do
      load_pay_period_subjects(logs)
    end
  end

  def self.load_pay_period_subjects(logs)
    references = logs.filter_map { |log| pay_period_reference(log) }.uniq
    return {} if references.empty?

    company_ids = references.map(&:first).uniq
    pay_period_ids = references.map(&:last).uniq
    reference_set = references.index_with(true)

    PayPeriod.where(company_id: company_ids, id: pay_period_ids)
      .pluck(:company_id, :id, :start_date, :end_date)
      .each_with_object({}) do |(company_id, id, start_date, end_date), subjects|
        reference = [ company_id, id ]
        next unless reference_set.key?(reference)

        subjects[reference] = "#{start_date&.strftime('%b %-d, %Y')} – #{end_date&.strftime('%b %-d, %Y')}"
      end
  end

  # The one person an entry is about, when it kept only their ID. An entry
  # that touched several people has no single subject.
  def self.subject_employee_id(log)
    metadata = log.metadata.is_a?(Hash) ? log.metadata : {}
    return if metadata["employee_name"].present?

    resolution = metadata["resolution"]
    named = metadata["employee_id"] || (resolution["employee_id"] if resolution.is_a?(Hash))
    return named if named.present?

    ids = Array(metadata["record_changes"]).grep(Hash).map { |record| record["employee_id"] }
    ids.first if ids.first.present? && ids.uniq.one?
  end

  # Rows that stored only an employee ID. Names are read in one query, each
  # within the row's own client.
  def self.preload_employee_names(logs)
    return load_employee_names(logs) if TenantScope.current

    TenantScope.as_system(reason: "Load audit subjects from already-authorized audit events") do
      load_employee_names(logs)
    end
  end

  def self.load_employee_names(logs)
    references = logs.filter_map do |log|
      next if log.company_id.blank? || log.subject_name.present?

      employee_id = subject_employee_id(log)
      [ log.company_id, employee_id.to_i ] if employee_id.present?
    end.uniq
    return {} if references.empty?

    reference_set = references.index_with(true)
    Employee.where(company_id: references.map(&:first).uniq, id: references.map(&:last).uniq)
      .select(:id, :company_id, :first_name, :middle_name, :last_name)
      .each_with_object({}) do |employee, names|
        reference = [ employee.company_id, employee.id ]
        names[reference] = employee.full_name if reference_set.key?(reference)
      end
  end

  private_class_method :load_pay_period_subjects, :load_employee_names

  def self.pay_period_reference(log)
    pay_period_id = if %w[PayPeriod pay_period payperiod pay_periods].include?(log.record_type)
      log.record_id
    else
      log.metadata&.fetch("pay_period_id", nil)
    end
    return if pay_period_id.blank? || log.company_id.blank?

    [ log.company_id, pay_period_id.to_i ]
  end

  # run_context_id names the pay run being viewed, so its own actions can say
  # "this run"; elsewhere they name the run's dates.
  def initialize(log, pay_period_subjects: {}, run_context_id: nil, employee_names: nil, staff_view: false)
    @log = log
    @pay_period_subjects = pay_period_subjects
    @run_context_id = run_context_id
    @employee_names = employee_names
    @staff_view = staff_view
  end

  def headline
    @headline ||= begin
      attribution = sign_in_as_attribution if @staff_view
      [ action_headline, attribution ].compact.join(" · ")
    end
  end

  def summary
    context = log.company&.name.presence || log.organization&.name.presence
    @summary ||= context.blank? ? headline : "#{headline} · #{context}"
  end

  def subject
    @subject ||= report_action? ? report_subject : record_subject
  end

  # Who acted, as the headline names them: the person, or the support sign-in
  # that was using their login.
  def person
    (sign_in_as_attribution if @staff_view)&.delete_prefix("by ") || actor_name
  end

  # "Payroll register", for a list of files.
  def file_report_name
    report_name.upcase_first
  end

  private

  attr_reader :log

  def sign_in_as_attribution
    snapshot = log.clerk_sign_in_as_snapshot
    return unless snapshot

    if snapshot["iss"] == ClerkSignInAs::DASHBOARD_ISSUER
      return "by someone signed in as #{actor_name} from the Clerk dashboard"
    end

    # A company can move to another firm while its audit history follows it.
    if log.real_user_id && log.organization_id && snapshot["organization_id"] == log.organization_id
      name = snapshot["name"]
      return "#{name} signed in as #{actor_name}" if name.is_a?(String) && name.present?
    end
    "support sign-in as #{actor_name}"
  end

  def action_headline
    if log.action.in?(%w[authentication#signed_in authentication#mfa_required_denied])
      "#{actor_name} #{verb}"
    elsif (worker_headline = PayRunActivityPhrase.worker_headline(log))
      worker_headline
    elsif (phrase = pay_run_phrase)
      "#{actor_name} #{phrase}"
    elsif report_action?
      report_headline
    elsif log.action.in?(RecordActivityQuery::EMPLOYEE_FORM_ACTIONS) && verb
      form_headline
    elsif log.action.in?(SUBJECTLESS_ACTIONS)
      "#{actor_name} #{verb}"
    elsif (phrase = settings_phrase)
      "#{actor_name} #{phrase}"
    elsif (known_verb = verb)
      known_headline(known_verb)
    else
      fallback_headline
    end
  end

  # "Marisol (practice, by Ana Cruz)". Only the firm's own view names the
  # super admin.
  def actor_name
    return plain_actor_name unless log.practice_session_id

    staff_name = log.real_user&.name if @staff_view
    "#{plain_actor_name} #{staff_name.present? ? "(practice, by #{staff_name})" : '(practice)'}"
  end

  def plain_actor_name
    log.actor_name.presence || log.user&.name.presence || "System"
  end

  def verb
    notice_outcome_verb || ein_reveal_verb || VERBS[log.action] || FORM_VERBS[log.action]
  end

  def ein_reveal_verb
    "viewed the full EIN for" if log.action == "employees#reveal_tax_id" && log.metadata&.fetch("revealed_field", nil) == "contractor_ein"
  end

  def settings_phrase
    return SETTINGS_ACTIONS[log.action] if SETTINGS_ACTIONS.key?(log.action)

    direction = MODULE_ACTIONS[log.action] or return
    metadata = log.metadata || {}
    label = if log.action.start_with?("organization_module_switch#")
      OrganizationModuleSwitchService::LABELS[metadata["switch_key"]]
    else
      ModuleSwitch::LABELS[metadata["key"]]
    end
    label ||= log.subject_name.presence || "a feature"
    "#{direction} #{label}"
  end

  # An unlisted action still reads as a sentence: "update_deposit_plan" on a
  # report reads "updated deposit plan", not "recorded “update deposit plan” for report".
  def fallback_headline
    action = log.action.to_s.split(/[.#]/).last.to_s
    if (past = RECORD_ACTIONS[action] || PAST_ACTIONS[action])
      return "#{actor_name} #{past} #{subject_in_sentence(past)}"
    end

    named = ("for #{subject_in_sentence}" if subject.present? && !bare_type_subject?)
    first, rest = action.split("_", 2)
    if rest.present? && (past = RECORD_ACTIONS[first])
      return [ actor_name, past, plain_words(rest), named ].compact.join(" ")
    end

    rest, _, last = action.rpartition("_")
    if rest.present? && (past = PAST_ACTIONS[last])
      return [ actor_name, past, "the #{plain_words(rest)}", named ].compact.join(" ")
    end

    label = plain_words(action).presence || "activity"
    [ actor_name, "recorded “#{label}”", named ].compact.join(" ")
  end

  # "employee app switch", "W-4 invite".
  def plain_words(text)
    text.tr("_", " ").squish.gsub(/\bw([49])\b/i) { "W-#{Regexp.last_match(1)}" }
  end

  # A verb that ends in "for" reads whole without a name when none was kept.
  def known_headline(known_verb)
    return "#{actor_name} #{known_verb.delete_suffix(' for')}" if known_verb.end_with?(" for") && named_subject.blank? && subject_person.blank?

    [ actor_name, known_verb, subject_in_sentence ].compact_blank.join(" ")
  end

  # A name as it was kept, or the kind of record: "the pay rate for Bo Tamura".
  def subject_in_sentence(past = nil)
    return subject if report_action? || named_subject.present?
    return subject.presence || "a record" unless record_kind
    return subject_person if subject_person && record_kind == "employee"

    article = if !past.in?(%w[added created]) then "the"
    elsif record_kind.match?(/\A[aeio]/i) then "an"
    else "a"
    end
    return [ "the", record_kind, own_record_name ].join(" ") if own_record_name && !subject_person

    [ article, record_kind, ("for #{subject_person}" if subject_person) ].compact.join(" ")
  end

  # The name the changed record kept for itself, when the entry has no subject:
  # "added the work type Front desk", not "added a work type".
  def own_record_name
    changes = (log.metadata || {})["record_changes"]
    own = Array(changes).grep(Hash).select { |record| AuditChangeList.record_kind(record["record_type"]) == AuditChangeList.record_kind(log.record_type) }
    own.first["name"].presence if own.one? && own.first["employee_id"].blank?
  end

  # "report" or "settings" alone, with no record behind it, names nothing.
  def bare_type_subject?
    log.record_id.blank? && subject == fallback_subject
  end

  # W-9 notice rows are written for every attempt, so the label follows the
  # recorded outcome: a failed or skipped attempt never reads "sent".
  NOTICE_OUTCOME_VERBS = {
    "employee_w9#quarantined_notice" => "the W-9 quarantine notice for",
    "employee_w9#tin_replaced_notice" => "the W-9 TIN change notice for"
  }.freeze
  NOTICE_OUTCOME_PREFIXES = { "sent" => "sent", "captured" => "sent", "failed" => "couldn't send", "skipped" => "skipped" }.freeze

  def notice_outcome_verb
    notice = NOTICE_OUTCOME_VERBS[log.action] or return
    outcome = (log.metadata || {}).with_indifferent_access[:outcome].to_s
    "#{NOTICE_OUTCOME_PREFIXES.fetch(outcome, 'recorded')} #{notice}"
  end

  # "Dana applied a Form W-4 for Jordan Kline"; a worker who signed their own
  # form reads "Jordan Kline signed a Form W-4".
  def form_headline
    employee_id = (log.metadata || {})["employee_id"]
    name = log.subject_name.presence || (company_employee_name(employee_id) if employee_id.present?)
    return assisted_w4_headline(name) if assisted_w4_signing? && name.present?

    name = nil if name.present? && name == plain_actor_name
    [ actor_name, verb, ("for #{name}" if name.present?) ].compact.join(" ")
  end

  def assisted_w4_signing?
    log.action == "employee_w4#signed" && (log.metadata || {})["signing_mode"] == "assisted_in_person"
  end

  # The staff member is the actor on an in-person signing; the worker signed.
  def assisted_w4_headline(name)
    "#{name} signed a Form W-4 in person (assisted by #{actor_name})"
  end

  # "pay rate", "W-4": the kind of record in the words used elsewhere on the
  # page. Names that start with a form or an initialism keep their capitals.
  def record_kind
    return @record_kind if defined?(@record_kind)

    kind = AuditChangeList.record_kind(log.record_type)
    @record_kind = kind && (kind.match?(/\A[A-Z][a-z]/) ? kind.downcase_first : kind)
  end

  def fallback_subject
    return record_kind if record_kind

    type = log.record_type.to_s.sub(/^client_/, "").underscore.tr("_", " ").singularize
    type = type.gsub(/\bw([49])\b/) { "W-#{Regexp.last_match(1)}" }
    return type if log.record_id.blank?

    "#{type} record"
  end

  def record_subject
    named_subject || ([ subject_person, (record_kind&.upcase_first unless record_kind == "employee") ].compact.join(" · ") if subject_person) || fallback_subject
  end

  def named_subject
    return @named_subject if defined?(@named_subject)

    metadata = log.metadata || {}
    @named_subject = log.subject_name.presence || metadata["title"].presence || metadata["employee_name"].presence ||
      metadata["subject"].presence || resolved_pay_period_subject
  end

  # Whose record it is, when the entry kept only their ID. Only a list that
  # looked the names up in one query has them.
  def subject_person
    return if @employee_names.nil? || log.company_id.blank?

    employee_id = self.class.subject_employee_id(log)
    @employee_names[[ log.company_id, employee_id.to_i ]] if employee_id.present?
  end

  def resolved_pay_period_subject
    return @resolved_pay_period_subject if defined?(@resolved_pay_period_subject)
    return unless pay_period_record?
    return if log.record_id.blank? || log.company_id.blank?

    reference = [ log.company_id, log.record_id.to_i ]
    return @resolved_pay_period_subject = @pay_period_subjects[reference] if @pay_period_subjects.key?(reference)

    pay_period = find_pay_period(log.record_id)
    @resolved_pay_period_subject = AuditRecordSnapshot.subject_name(pay_period)
  end

  def pay_period_record?
    %w[PayPeriod pay_period payperiod pay_periods].include?(log.record_type)
  end

  def pay_run_phrase
    return unless PayRunActivityPhrase.handles?(log.action)

    PayRunActivityPhrase.call(log, run_label: run_label, lookup_employee_name: method(:company_employee_name))
  end

  def run_label
    pay_period_id = self.class.pay_period_reference(log)&.last
    # Inside a run's feed, older rows without a run ID were found through it.
    return "this run" if @run_context_id.present? && (pay_period_id.blank? || pay_period_id == @run_context_id)
    return "the run" if pay_period_id.blank?

    subject = @pay_period_subjects[[ log.company_id, pay_period_id ]] ||
      AuditRecordSnapshot.subject_name(find_pay_period(pay_period_id))
    subject.present? ? "the #{subject} run" : "the run"
  end

  # Older rows stored only an employee ID; the name is read within the
  # row's own client.
  def company_employee_name(employee_id)
    return if log.company_id.blank?
    return @employee_names[[ log.company_id, employee_id.to_i ]] if @employee_names

    with_audit_subject_scope do
      Employee.select(:id, :first_name, :middle_name, :last_name).find_by(company_id: log.company_id, id: employee_id)&.full_name.presence
    end
  end

  def find_pay_period(id)
    with_audit_subject_scope do
      PayPeriod.select(:start_date, :end_date).find_by(id: id, company_id: log.company_id)
    end
  end

  def with_audit_subject_scope(&lookup)
    return yield if TenantScope.current || log.company_id.blank?

    TenantScope.with_company(log.company_id, &lookup)
  end

  def report_action?
    return false unless %w[document_access export].include?(log.event_category)

    normalized_record_type = log.record_type.to_s.sub(/^client_/, "")
    normalized_record_type == "reports" || log.action.to_s.match?(%r{\A(?:client_)?reports#})
  end

  def report_headline
    [ actor_name, report_verb, report_subject_with_period ].compact_blank.join(" ")
  end

  def report_subject
    [ display_report_name, report_period_subject ].compact_blank.join(" · ")
  end

  def report_subject_with_period
    base = "the #{report_name}"
    return base if report_period_subject.blank?

    "#{base} for #{report_period_subject}"
  end

  def report_verb
    purpose_verb = PayRunActivityPhrase::PURPOSE_VERBS[(log.metadata || {})["purpose"]]
    return purpose_verb if purpose_verb

    access_type = log.metadata&.fetch("access_type", nil).to_s
    return "downloaded" if access_type == "download"
    return "viewed a preview of" if access_type == "preview"
    return "opened" if access_type == "view"

    action_name = log.action.to_s.split("#").last.to_s
    return "viewed a preview of" if action_name.include?("preview")
    return "downloaded" if REPORT_FORMAT_SUFFIXES.any? { |suffix| action_name.end_with?("_#{suffix}") }
    return "opened" if action_name.include?("print")

    "accessed"
  end

  def report_name
    metadata_key = log.metadata&.fetch("report_key", nil).to_s
    return REPORT_NAMES.fetch(metadata_key, metadata_key.tr("_", " ")) if metadata_key.present?

    metadata_name = log.metadata&.fetch("report_name", nil).to_s
    return metadata_name.downcase if metadata_name.present?

    action_name = log.action.to_s.split("#").last.to_s
    normalized = REPORT_FORMAT_SUFFIXES.reduce(action_name) { |name, suffix| name.sub(/_#{suffix}\z/, "") }
    normalized = normalized.sub(/_preview\z/, "").sub(/_print\z/, "")
    REPORT_NAMES.fetch(normalized, normalized.tr("_", " ").presence || "report")
  end

  def display_report_name
    return report_name if report_name.match?(/[A-Z]/)

    report_name.titleize
  end

  def report_period_subject
    log.subject_name.presence || log.metadata&.fetch("report_period_subject", nil).presence || resolved_report_pay_period_subject
  end

  def resolved_report_pay_period_subject
    return @resolved_report_pay_period_subject if defined?(@resolved_report_pay_period_subject)

    pay_period_id = log.metadata&.fetch("pay_period_id", nil)
    return if pay_period_id.blank? || log.company_id.blank?

    reference = [ log.company_id, pay_period_id.to_i ]
    return @resolved_report_pay_period_subject = @pay_period_subjects[reference] if @pay_period_subjects.key?(reference)

    pay_period = find_pay_period(pay_period_id)
    @resolved_report_pay_period_subject = AuditRecordSnapshot.subject_name(pay_period)
  end
end
