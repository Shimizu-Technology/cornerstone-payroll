# frozen_string_literal: true

require "cgi"
require "digest"
require "net/http"

class PayrollReminderService
  IDEMPOTENCY_KEY_PREFIX = "payroll-reminder-v1-"
  # How far ahead to look for pay cycles whose firm deadlines are close: the
  # largest deadline offset plus the largest reminder window, with headroom for
  # weekend/Guam-holiday shifts.
  CYCLE_LOOKAHEAD_DAYS = PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY + 21
  CYCLE_REMINDER_LABELS = { "files_due" => "Files due", "approval_due" => "Approve by" }.freeze
  # One per pay run and Approve by date (PayrollReminderLog::RUN_APPROVAL_TYPE).
  APPROVAL_TYPE = PayrollReminderLog::RUN_APPROVAL_TYPE
  PAY_PERIOD_NOT_READY_TYPE = "pay_period_not_ready"
  # A lost answer (the email may have gone out) as opposed to a refusal.
  DELIVERY_UNKNOWN_ERRORS = [ Net::ReadTimeout, Net::OpenTimeout, Net::WriteTimeout, Timeout::Error, Errno::ECONNRESET, EOFError ].freeze

  # In a local production copy, each reminder is one message in the mail
  # decision log (LocalDeployment::MailEvents), opened before
  # allowed_recipients filters anyone. Elsewhere it calls the method and
  # nothing else, so the method's own rescue still covers everything.
  module LocalMailMessages
    SENDERS = %i[send_period_reminder send_create_reminder send_cycle_reminder send_pay_period_not_ready_reminder].freeze

    SENDERS.each do |name|
      define_method(name) do |config, *args|
        return super(config, *args) unless LocalDeployment::MailEvents.enabled?

        LocalDeployment::MailEvents.message(channel: "payroll_reminder", company: -> { config.company }) { super(config, *args) }
      end
    end
    private(*SENDERS)
  end

  class << self
    prepend LocalMailMessages

    # Main entry point: called daily by SendPayrollRemindersJob.
    def run_all!
      return unless email_configured?

      PayrollReminderConfig.where(enabled: true).includes(:company).find_each do |config|
        process_company(config)
      rescue StandardError => e
        Rails.logger.error("[PayrollReminder] Error for company #{config.company_id}: #{e.class}#{" #{e.message}" unless StagingOutboundPolicy.staging?}")
      end
    end

    # Whether this client login is emailed before its company's files are due,
    # by the rules run_all! sends by: reminders on, the firm tools on (without
    # them no "Files due" email exists), outgoing email set up, and this
    # mailbox on the list as someone who can send files. Sends nothing.
    def files_due_email_for(company, user)
      config = PayrollReminderConfig.find_by(company_id: company.id)
      on = config&.enabled? && !company.practice_copy? && email_configured? &&
        ModuleSwitch.on?(company, ModuleSwitch::FIRM_OPS_KEY) && files_due_recipient?(config, user)
      { on: on || false, days_before_due: (config.days_before_due if on) }
    end

    # Deterministic Resend idempotency key derived from the reminder's stable
    # identity (company, config, pay period when present, reminder type,
    # pay_date / expected_pay_date, and normalized recipient) — never
    # wall-clock time. Re-runs after a database restore share one key so Resend
    # deduplicates them for 24 hours.
    def idempotency_key(company_id:, reminder_type:, recipient:, config_id: nil, pay_period_id: nil, reminder_date: nil)
      formatted_date = reminder_date.respond_to?(:iso8601) ? reminder_date.iso8601 : reminder_date.to_s
      digest_input = [
        company_id,
        config_id,
        pay_period_id,
        reminder_type,
        formatted_date,
        recipient.to_s.strip.downcase
      ].map(&:to_s).join(":")
      "#{IDEMPOTENCY_KEY_PREFIX}#{Digest::SHA256.hexdigest(digest_input)[0, 48]}"
    end

    private

    # Drops refused addresses before picking one per mailbox, as the job does,
    # but without DemoOutbound.filter, which writes down every address it
    # refuses: looking at a page isn't a refused email. A view-only login can
    # share a mailbox with a manager's; the answer is still no for it.
    def files_due_recipient?(config, user)
      return false if user.client_viewer?

      company = config.company
      mailbox = PortalNotificationRecipient.canonical_email(user.email)
      allowed = config.recipients.select do |email|
        next DemoOutbound.listed?(company, email) if company.demo?

        !DemoOutbound.organization_refuses?(organization: company.organization, email: email)
      end
      PayrollReminderRecipients.for(company, allowed, one_per_mailbox: true).any? do |entry|
        entry.sendable? && entry.kind == "manager" && PortalNotificationRecipient.canonical_email(entry.email) == mailbox
      end
    end

    # -----------------------------------------------------------------------
    # Core scheduling logic
    # -----------------------------------------------------------------------

    def process_company(config)
      company = config.company
      # Practice copies never send reminders; a demo sends to allow-listed
      # recipients only (deliver_to_recipients).
      return if company.practice_copy?
      return if config.recipients.blank?

      today = PayrollBusinessClock.today
      deadline = today + config.days_before_due.days

      if ModuleSwitch.on?(company, ModuleSwitch::FIRM_OPS_KEY)
        # payroll.firm_ops: "Files due" and "Approve by" replace "Create
        # payroll" and "Upcoming", once per pay cycle.
        check_firm_cycle_reminders(config, company, today)
      else
        # 1) "Create payroll" — no pay period exists yet for the next expected cycle
        check_create_payroll(config, company, today)

        # 2) "Upcoming" — pay period exists but hasn't been committed, pay_date approaching
        upcoming_periods = company.pay_periods
                                  .where(status: %w[draft calculated])
                                  .where(correction_status: [ nil, "correction" ])
                                  .where(pay_date: today..deadline)

        upcoming_periods.find_each do |pp|
          send_period_reminder(config, pp, "upcoming")
        end
      end

      # 3) "Next pay period not ready" — the next regular period is not ready
      # for the client's time source and its cutoff is close or has passed.
      check_pay_period_readiness(config, company)

      # 4) "Overdue" — pay_date has passed, still not committed
      return unless config.send_overdue_alerts

      overdue_periods = company.pay_periods
                               .where(status: %w[draft calculated])
                               .where(correction_status: [ nil, "correction" ])
                               .where(pay_date: (today - 90.days)...today)

      overdue_periods.find_each do |pp|
        send_period_reminder(config, pp, "overdue")
      end
    end

    def check_create_payroll(config, company, today)
      last_period = company.pay_periods
                           .where(correction_status: [ nil, "correction" ])
                           .order(end_date: :desc)
                           .first

      return unless last_period

      expected = next_expected_period(company, last_period, today)
      return unless expected

      expected_pay_date = expected[:pay_date]

      # Is it time to remind? (within the days_before_due window of the expected pay_date)
      reminder_trigger_date = expected_pay_date - config.days_before_due.days
      return unless today >= reminder_trigger_date

      # Does a pay period already exist that covers this expected range?
      existing = company.pay_periods
                        .where(correction_status: [ nil, "correction" ])
                        .where("start_date <= ? AND end_date >= ?", expected[:end_date], expected[:start_date])
      return if existing.exists?

      send_create_reminder(config, company, expected)
    end

    # One email per period, keyed by the period's dates, so a moved payday
    # never sends it again and two periods sharing a payday each get one.
    # Uses PayPeriodReadiness::Check's fixed lead time, not days_before_due.
    def check_pay_period_readiness(config, company)
      PayPeriodReadiness::Check.new(company).alerts.each do |alert|
        send_pay_period_not_ready_reminder(config, company, alert)
      end
    end

    # A cycle is its (start_date, end_date). It comes from an uncommitted pay
    # period, or, before that period exists, from the next expected cycle.
    # Reminder logs are keyed by those dates, so creating the pay period,
    # editing its payday, or another cycle sharing the payday never sends a
    # second reminder for the same cycle.
    # Files due: once per cycle while its files are still needed. Approve
    # by: once per pay run and Approve by date while that run waits on the
    # client, so two runs with the same dates each get their own, and a new
    # date after the payroll is shared again gets one too. Each is sent
    # within days_before_due of its deadline; a missed deadline is left to
    # the overdue alert after payday.
    def check_firm_cycle_reminders(config, company, today)
      firm_cycles(company, today).each do |cycle|
        deadlines = cycle_deadlines(company, cycle)
        if reminder_window?(config, deadlines.files_due_on, today) && files_still_needed?(cycle)
          send_cycle_reminder(config, company, cycle, "files_due", deadlines)
        end

        cycle[:pay_periods].select(&:approved?).each do |period|
          run = cycle.merge(pay_period: period, pay_date: period.pay_date)
          run_deadlines = cycle_deadlines(company, run)
          next unless reminder_window?(config, run_deadlines.approval_due_on, today)
          next unless PayrollReview::ClientDecisionStage.waiting_on_client?(period, company: company)

          send_cycle_reminder(config, company, run, APPROVAL_TYPE, run_deadlines)
        end
      end
    end

    def cycle_deadlines(company, cycle)
      PayrollOperationalDeadlines.call(
        end_date: cycle[:end_date], pay_date: cycle[:pay_date],
        schedule: CompanyPaySchedule.for_date(company.id, cycle[:end_date]),
        files_due_on: cycle[:override]&.files_due_on, approval_due_on: cycle[:override]&.approval_due_on
      )
    end

    def reminder_window?(config, due_on, today)
      (due_on - config.days_before_due.days..due_on).cover?(today)
    end

    # A file Cornerstone asked for (a new request or "ask again") that hasn't
    # come in is always still needed, even once the payroll is approved.
    # Otherwise the client's files for the cycle (the run board's "files
    # received" statuses) count as in, and so does an approved payroll.
    def files_still_needed?(cycle)
      submission_period = cycle[:override]
      return true if open_file_request(submission_period)
      return false if cycle[:pay_periods].any?(&:approved?)
      return true unless submission_period

      !FirmPayrollRunBoardQuery::FILES_RECEIVED_STATUSES.include?(submission_period.status)
    end

    def open_file_request(submission_period)
      submission_period&.file_requests&.select { |request| request.status == "requested" }&.min_by(&:id)
    end

    # One entry per cycle dates; pay_periods holds every uncommitted run with
    # those dates, so the approval reminder can find each one.
    def firm_cycles(company, today)
      live_periods = company.pay_periods.where(correction_status: [ nil, "correction" ])
      window = today..(today + CYCLE_LOOKAHEAD_DAYS.days)
      runs = live_periods.where(status: %w[draft calculated approved], pay_date: window).order(:pay_date, :id).to_a
      cycles = runs.group_by { |period| [ period.start_date, period.end_date ] }.map do |(start_date, end_date), periods|
        { start_date: start_date, end_date: end_date, pay_date: periods.first.pay_date, pay_period: periods.first, pay_periods: periods }
      end

      expected_firm_cycles(company, today, live_periods, window).each do |expected|
        next unless window.cover?(expected[:pay_date])
        next if live_periods.where("start_date <= ? AND end_date >= ?", expected[:end_date], expected[:start_date]).exists?

        cycles << expected.merge(pay_period: nil, pay_periods: [])
      end

      cycles = cycles.uniq { |cycle| [ cycle[:start_date], cycle[:end_date] ] }
      overrides = PayrollSubmissionPeriod.includes(:file_requests).where(company_id: company.id, start_date: cycles.map { |c| c[:start_date] },
        end_date: cycles.map { |c| c[:end_date] }).index_by { |period| [ period.start_date, period.end_date ] }
      cycles.each { |cycle| cycle[:override] = overrides[[ cycle[:start_date], cycle[:end_date] ]] }
    end

    # Prefer the configured CompanyPaySchedule (via PayrollSubmissions::Catalog)
    # so pre-period reminders match the UI's cycle dates and paydays across
    # fixed semimonthly, weekday-anchored, and updated schedules; fall back to
    # the legacy last-period frequency heuristic only for manual schedules.
    def expected_firm_cycles(company, today, live_periods, window)
      catalog = PayrollSubmissions::Catalog.new(company: company, today: today)
      scheduled = []
      if catalog.derives_from_schedule?
        entries = catalog.entries.select { |entry| entry.source == "schedule" }
        # Walk from MAX_DAYS_BEFORE_PAYDAY + 4 days before today so cycles with
        # a 31-day payday exception stay eligible even after Catalog#entries'
        # recent-history limit drops them.
        cursor = today - (PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY + 4).days
        20.times do
          break if cursor > window.end

          next_entry = catalog.next_scheduled_entry(on_or_after: cursor)
          break unless next_entry

          entries << next_entry
          cursor = next_entry.end_date + 1.day
        end

        scheduled = entries.filter_map do |entry|
          pay_date = entry.record&.pay_date || entry.pay_date
          next unless pay_date

          { start_date: entry.start_date, end_date: entry.end_date, pay_date: pay_date }
        end.uniq { |cycle| [ cycle[:start_date], cycle[:end_date] ] }

        active_schedule = CompanyPaySchedule.for_date(company.id, today)
        return scheduled if scheduled.any? && active_schedule&.pay_date_rule != "manual"
      end

      last_period = live_periods.order(end_date: :desc).first
      expected = last_period && calculate_next_period(company.pay_frequency, last_period)
      (scheduled + (expected ? [ expected ] : [])).uniq { |cycle| [ cycle[:start_date], cycle[:end_date] ] }
    end

    def next_expected_period(company, last_period, today)
      next_start = last_period.end_date + 1.day
      schedule = CompanyPaySchedule.for_date(company.id, next_start)
      active = CompanyPaySchedule.for_date(company.id, today)
      nth_schedule = schedule&.nth_weekday_schedule? ? schedule : (active if active&.nth_weekday_schedule?)

      if nth_schedule
        catalog = PayrollSubmissions::Catalog.new(company: company, today: today)
        on_or_after = [ next_start, nth_schedule.effective_on ].max
        entry = catalog.next_scheduled_entry(on_or_after: on_or_after)
        return nil unless entry&.pay_date

        return { start_date: entry.start_date, end_date: entry.end_date, pay_date: entry.pay_date }
      end

      calculate_next_period(company.pay_frequency, last_period)
    end

    def calculate_next_period(frequency, last_period)
      pay_offset = (last_period.pay_date - last_period.end_date).to_i
      next_start = last_period.end_date + 1.day

      case frequency
      when "weekly"
        next_end = next_start + 6.days
      when "biweekly"
        next_end = next_start + 13.days
      when "semimonthly"
        if next_start.day <= 15
          next_end = Date.new(next_start.year, next_start.month, 15)
        else
          next_end = next_start.end_of_month
        end
      when "monthly"
        next_end = next_start.end_of_month
      else
        return nil
      end

      next_pay_date = next_end + [ pay_offset, 0 ].max.days

      { start_date: next_start, end_date: next_end, pay_date: next_pay_date }
    end

    # -----------------------------------------------------------------------
    # Sending helpers
    # -----------------------------------------------------------------------

    def send_period_reminder(config, pay_period, reminder_type)
      company = config.company
      rows = [ [ "Period:", plain_range(pay_period.start_date, pay_period.end_date) ], [ "Pay date:", plain_date(pay_period.pay_date) ] ]
      plain = if reminder_type == "overdue"
        { subject: "Payroll reminder: past its pay date (#{pay_period.pay_date.strftime('%b %-d')})", heading: "Payroll past its pay date",
          lead: "A payroll on this reminder list is past its pay date and isn't finished yet.", rows: rows }
      else
        { subject: "Payroll reminder: pay date #{pay_period.pay_date.strftime('%b %-d')}", heading: "Payroll due soon",
          lead: "A payroll on this reminder list isn't finished yet, and its pay date is close.", rows: rows }
      end
      existing = -> { PayrollReminderLog.find_by(company_id: company.id, pay_period_id: pay_period.id, reminder_type: reminder_type) }

      deliver_reminder(config, company, reminder_type, existing, { pay_period_id: pay_period.id }, pay_period: pay_period) do |recipient|
        if !recipient.login?
          [ plain[:subject], plain_html(plain) ]
        elsif reminder_type == "overdue"
          [ "⚠️ Overdue: Payroll for #{company.name} (#{pay_period.period_description})", overdue_html(company: company, pay_period: pay_period) ]
        else
          [ "📋 Reminder: Payroll due for #{company.name} (#{pay_period.period_description})",
            upcoming_html(company: company, pay_period: pay_period, days_before: config.days_before_due) ]
        end
      end
    end

    def send_create_reminder(config, company, expected)
      freq_label = company.pay_frequency.gsub("semimonthly", "semi-monthly").capitalize
      plain = { subject: "Payroll reminder: next pay period (pay date #{expected[:pay_date].strftime('%b %-d')})", heading: "Next pay period coming up",
                lead: "The next pay period on this reminder list isn't set up yet.",
                rows: [ [ "Period:", plain_range(expected[:start_date], expected[:end_date]) ], [ "Pay date:", plain_date(expected[:pay_date]) ] ] }
      existing = lambda do
        PayrollReminderLog.find_by(company_id: company.id, pay_period_id: nil, reminder_type: "create_payroll", expected_pay_date: expected[:pay_date])
      end

      deliver_reminder(config, company, "create_payroll", existing, { expected_pay_date: expected[:pay_date] }) do |recipient|
        next [ plain[:subject], plain_html(plain) ] unless recipient.login?

        [ "📅 Time to create #{freq_label} payroll for #{company.name}", create_payroll_html(company: company, expected: expected) ]
      end
    end

    # Files due: once per cycle. Approve by: once per pay run and Approve by
    # date, whatever happens to the run's dates in between; an "Approve by"
    # sent before each run had its own (approval_due) counts for its dates.
    # A client manager and the firm's staff each get their own words and
    # page; view-only logins get neither, since they can't send files or
    # approve.
    def send_cycle_reminder(config, company, cycle, reminder_type, deadlines)
      period = cycle[:pay_period]
      files_due = reminder_type == "files_due"
      due_on = files_due ? deadlines.files_due_on : deadlines.approval_due_on
      dates = { company_id: company.id, cycle_start_date: cycle[:start_date], cycle_end_date: cycle[:end_date] }
      existing = lambda do
        if files_due
          (PayrollReminderLog.find_by(company_id: company.id, pay_period_id: period.id, reminder_type: "files_due") if period) ||
            PayrollReminderLog.find_by(dates.merge(reminder_type: "files_due"))
        else
          PayrollReminderLog.where(dates.merge(reminder_type: "approval_due")).find_by(pay_period_id: [ nil, period.id ]) ||
            PayrollReminderLog.where(company_id: company.id, reminder_type: APPROVAL_TYPE)
              .find_by("recipients_snapshot ->> 'pay_period_id' = ? AND recipients_snapshot ->> 'due_on' = ?", period.id.to_s, due_on.iso8601)
        end
      end
      # expected_pay_date stays nil so idx_reminder_logs_create_unique never
      # collides when two cycles share a payday; scheduled_pay_date keeps the
      # payday this reminder was sent for. An Approve by row keeps its run and
      # date in its delivery record (pay_period_id stays nil, so a run shared
      # again with a new date can have a second row).
      attributes = dates.except(:company_id).merge(pay_period_id: (period&.id if files_due), expected_pay_date: nil,
        scheduled_pay_date: deadlines.pay_date, delivery: { "due_on" => due_on.iso8601, "pay_period_id" => (period.id unless files_due) }.compact)
      key_date = files_due ? "#{cycle[:start_date].iso8601}_#{cycle[:end_date].iso8601}" : "#{period.id}_#{due_on.iso8601}"

      deliver_reminder(config, company, reminder_type, existing, attributes, viewers: false, reminder_date: key_date,
        still_needed: -> { current_cycle(company, cycle, reminder_type) }) do |recipient, current|
        copy = if recipient.kind == "no_login"
          plain_cycle_copy(cycle: current, reminder_type: reminder_type, deadlines: deadlines)
        else
          cycle_reminder_copy(company: company, cycle: current, reminder_type: reminder_type, deadlines: deadlines, client: recipient.kind == "manager")
        end
        [ copy[:subject], copy[:plain] ? plain_html(copy) : cycle_reminder_html(copy: copy, cycle: current, deadlines: deadlines, company: company) ]
      end
    end

    # One per period, keyed by the period's dates. The in-app warning is the
    # primary signal; this email is best effort, and each send uses the
    # period's alert as it stands then.
    def send_pay_period_not_ready_reminder(config, company, alert)
      cycle = { start_date: Date.iso8601(alert[:start_date]), end_date: Date.iso8601(alert[:end_date]) }
      existing = lambda do
        PayrollReminderLog.find_by(company_id: company.id, reminder_type: PAY_PERIOD_NOT_READY_TYPE,
          cycle_start_date: cycle[:start_date], cycle_end_date: cycle[:end_date])
      end
      attributes = { pay_period_id: alert[:pay_period_id], expected_pay_date: nil, cycle_start_date: cycle[:start_date],
        cycle_end_date: cycle[:end_date], scheduled_pay_date: Date.iso8601(alert[:pay_date]) }

      deliver_reminder(config, company, PAY_PERIOD_NOT_READY_TYPE, existing, attributes, still_needed: -> { current_alert(company, cycle) },
        reminder_date: "#{cycle[:start_date].iso8601}_#{cycle[:end_date].iso8601}") do |recipient, current|
        cutoff = Time.iso8601(current[:cutoff_at]).in_time_zone(PayrollBusinessClock::TIME_ZONE)
        if recipient.login?
          [ pay_period_not_ready_subject(company, current, cutoff), pay_period_not_ready_html(company: company, alert: current, cutoff: cutoff) ]
        else
          plain = { subject: "Payroll reminder: next pay period not ready (cutoff #{cutoff.strftime('%b %-d')})", heading: "Next pay period not ready",
                    lead: "The next pay period on this reminder list isn't ready for its time cutoff.",
                    rows: [ [ "Period:", plain_range(cycle[:start_date], cycle[:end_date]) ], [ "Cutoff:", cutoff.strftime("%B %-d, %Y at %-l:%M %p Guam time") ],
                            [ "Pay date:", plain_date(Date.iso8601(current[:pay_date])) ] ] }
          [ plain[:subject], plain_html(plain) ]
        end
      end
    end

    # Every reminder is sent this way. Its log row is claimed once, under the
    # company's row lock, with the people it is for: each address on the list
    # that may get it now, one per mailbox. Then each person gets one try:
    # marked tried, their place on the list, their access and whether the
    # reminder is still needed read again, sent, and the result recorded.
    #   - A rerun after a restart reaches only the people not tried yet.
    #   - Someone whose email may have gone out is never sent it again.
    #   - One failed send never costs anyone else theirs.
    #   - A list where nobody may be emailed claims and sends nothing.
    #   - A row from before per-person sends (a plain list of addresses)
    #     counts as finished.
    # The block gets the person (PayrollReminderRecipients::Recipient) and
    # what still_needed returned, and returns [subject, html].
    def deliver_reminder(config, company, reminder_type, existing, attributes, viewers: true, still_needed: -> { true }, **key)
      may_get = ->(recipient) { recipient.sendable? && (viewers || recipient.kind != "viewer") }
      log = company.with_lock do
        found = existing.call
        next(found.delivery ? found : nil) if found

        planned = sendable_recipients(config).select(&may_get).map { |recipient| recipient.email.downcase }
        next if planned.empty?

        delivery = attributes.fetch(:delivery, {}).merge("recipients" => planned, "attempted" => []).merge(PayrollReminderLog::OUTCOMES.index_with { [] })
        PayrollReminderLog.create!(attributes.except(:delivery).merge(company_id: company.id, reminder_type: reminder_type,
          recipients_snapshot: delivery, sent_at: Time.current))
      end
      return unless log

      tally = Hash.new(0)
      (Array(log.delivery["recipients"]) - Array(log.delivery["attempted"])).each do |email|
        next unless claim_recipient!(log, email)

        response = nil
        outcome = begin
          config.reload
          recipient = PayrollReminderRecipients.for(company, [ email ]).first
          needed = still_needed.call
          if !config.enabled? || normalized_recipients(config).exclude?(email) then "skipped_removed"
          elsif !may_get.call(recipient) then "skipped_no_access"
          elsif !needed then "skipped_not_needed"
          else
            subject, html = yield(recipient, needed)
            _email, response = deliver_to_recipients(config, subject, html, log: log, recipients: [ email ], **key).first
            delivery_outcome(response)
          end
        rescue *DELIVERY_UNKNOWN_ERRORS => e
          Rails.logger.error("[PayrollReminder] #{reminder_type} answer lost for company=#{company.id}; not resending: #{e.class}")
          "unknown"
        rescue StandardError => e
          Rails.logger.error("[PayrollReminder] #{reminder_type} not delivered for company=#{company.id}; not resending: #{e.class}#{" #{e.message}" unless StagingOutboundPolicy.staging?}")
          "not_delivered"
        end
        record_outcome(log, outcome, email)
        tally[outcome] += 1
        %w[staging_captured staging_failed].each { |flag| tally[flag] += 1 if response.is_a?(Hash) && response[flag] }
      end

      if StagingOutboundPolicy.staging?
        Rails.logger.info("[PayrollReminder] STAGING captured=#{tally['staging_captured']} sent=#{tally['delivered']} failed=#{tally['staging_failed']} " \
          "company=#{company.id} pay_period=#{log.pay_period_id} reminder_type=#{reminder_type}; content redacted")
      else
        Rails.logger.info("[PayrollReminder] Sent #{reminder_type} for company=#{company.id} log=#{log.id} delivered=#{tally['delivered']}/#{tally.values.sum}")
      end
    rescue ActiveRecord::RecordNotUnique
      Rails.logger.info("[PayrollReminder] Duplicate #{reminder_type} skipped for company=#{company.id}") unless StagingOutboundPolicy.staging?
    rescue StandardError => e
      Rails.logger.error("[PayrollReminder] Failed #{reminder_type} for company=#{company.id}: #{e.class}#{" #{e.message}" unless StagingOutboundPolicy.staging?}")
    end

    # Marks the person tried, under the log row's lock. False when they (or
    # their mailbox) were already tried.
    def claim_recipient!(log, email)
      mailbox = PortalNotificationRecipient.canonical_email(email)
      log.with_lock do
        attempted = Array(log.recipients_snapshot["attempted"])
        next false if attempted.any? { |tried| PortalNotificationRecipient.canonical_email(tried) == mailbox }

        log.update!(recipients_snapshot: log.recipients_snapshot.merge("attempted" => attempted + [ email ]))
        true
      end
    end

    # Allowed recipients, stripped and compared case-insensitively, so one
    # address is never sent twice.
    def normalized_recipients(config)
      allowed_recipients(config).map { |email| email.to_s.strip.downcase }.uniq
    end

    # The allowed recipients who may see this company's reminders
    # (PayrollReminderRecipients), one address per mailbox: never a login
    # that is off, whose access ended, or that can't open the company.
    def sendable_recipients(config)
      PayrollReminderRecipients.for(config.company, allowed_recipients(config), one_per_mailbox: true).select(&:sendable?)
    end

    # Staging capture or suppression sends nothing, so it isn't delivered.
    # A local production copy's capture is recorded as captured instead.
    def delivery_outcome(response)
      sent = !(response.is_a?(Hash) && (response["staging_failed"] || response["staging_captured"] || response["suppressed"]))
      captured = response.is_a?(Hash) && response["local_captured"]
      captured ? PayrollReminderLog::LOCAL_CAPTURED : (sent ? "delivered" : "not_delivered")
    end

    # The cycle as of now, or nil once its reminder isn't needed: the files
    # came in, the client approved, or the payroll was finished in between.
    def current_cycle(company, cycle, reminder_type)
      if reminder_type == APPROVAL_TYPE
        period = company.pay_periods.find_by(id: cycle[:pay_period].id)
        cycle.merge(pay_period: period) if period && PayrollReview::ClientDecisionStage.waiting_on_client?(period, company: company)
      else
        dates = cycle.slice(:start_date, :end_date)
        all_runs = company.pay_periods.where(correction_status: [ nil, "correction" ]).where(dates).order(:pay_date, :id).to_a
        runs = all_runs.select { |run| run.status.in?(%w[draft calculated approved]) }
        return if runs.empty? && (all_runs.any? || cycle[:pay_periods].any?)

        now = cycle.merge(pay_periods: runs, override: PayrollSubmissionPeriod.includes(:file_requests).find_by(dates.merge(company_id: company.id)))
        now if files_still_needed?(now)
      end
    end

    # The period's alert as of now, or nil once the period no longer warns.
    def current_alert(company, cycle)
      PayPeriodReadiness::Check.new(company.reload).alerts.find do |alert|
        alert[:start_date] == cycle[:start_date].iso8601 && alert[:end_date] == cycle[:end_date].iso8601
      end
    end

    # Written per recipient, under the row's lock, so an interruption leaves
    # every finished send recorded.
    def record_outcome(log, outcome, email)
      log.with_lock do
        log.update!(recipients_snapshot: log.recipients_snapshot.merge(outcome => Array(log.recipients_snapshot[outcome]) | [ email ]))
      end
      LocalDeployment::MailEvents.record("skipped", recipient: email, reason: outcome) if LocalDeployment::MailEvents.enabled? && outcome.start_with?("skipped_")
    end

    def pay_period_not_ready_subject(company, alert, cutoff)
      if alert[:state] == "cutoff_missed"
        "Next pay period missed its time cutoff for #{company.name}"
      else
        "Next pay period not ready for #{company.name}: cutoff #{cutoff.strftime('%b %-d')}#{' (estimated)' if alert[:dates_provisional]}"
      end
    end

    # A local production copy records the configured recipients first, so the
    # ones DemoOutbound drops show up in its mail decision log.
    def allowed_recipients(config)
      LocalDeployment::MailEvents.upstream!(config.recipients) if LocalDeployment::MailEvents.enabled?
      DemoOutbound.filter(company: config.company, emails: config.recipients, channel: "payroll_reminder")
    end

    # The transport rechecks each recipient inside the demo scope.
    # Cycle reminders key on the cycle's dates and no pay period, so the key
    # stays the same if the pay period is created or its payday is edited.
    def deliver_to_recipients(config, subject, html, log:, pay_period: nil, recipients: allowed_recipients(config), reminder_date: nil)
      company = config.company
      cycle_key = !reminder_date.nil?
      reminder_date ||= pay_period&.pay_date || log&.expected_pay_date
      recipients.map do |email|
        options = if log
          {
            idempotency_key: idempotency_key(
              company_id: log.company_id,
              config_id: config.id,
              pay_period_id: cycle_key ? nil : log.pay_period_id,
              reminder_type: log.reminder_type,
              reminder_date: reminder_date,
              recipient: email
            )
          }
        else
          {}
        end
        response = DemoOutbound.scoped(company) do
          StagingMailTransport.deliver(
            {
              from: from_email,
              to: email,
              subject: subject,
              html: html
            },
            options: options
          )
        end
        [ email, response ]
      rescue StandardError => e
        raise unless StagingOutboundPolicy.staging?

        Rails.logger.error("[PayrollReminder] Failed company=#{log.company_id} pay_period=#{log.pay_period_id} reminder_type=#{log.reminder_type}: #{e.class}; content redacted")
        [ email, { "staging_failed" => true } ]
      end
    end

    # -----------------------------------------------------------------------
    # Config helpers
    # -----------------------------------------------------------------------

    def email_configured?
      unless StagingMailTransport.available?
        Rails.logger.warn("[PayrollReminder] RESEND_API_KEY not configured; skipping reminders")
        return false
      end

      if from_email.blank?
        Rails.logger.warn("[PayrollReminder] RESEND_FROM_EMAIL not configured; skipping reminders")
        return false
      end

      true
    end

    def from_email
      ENV["RESEND_FROM_EMAIL"].presence || ENV["MAILER_FROM_EMAIL"].presence
    end

    def frontend_url
      ENV.fetch("FRONTEND_URL") { ENV.fetch("ALLOWED_ORIGINS", "http://localhost:5173").split(",").first.strip }
    end

    def h(value)
      CGI.escapeHTML(value.to_s)
    end

    # -----------------------------------------------------------------------
    # Email templates
    # -----------------------------------------------------------------------

    def create_payroll_html(company:, expected:)
      freq_label = company.pay_frequency.gsub("semimonthly", "semi-monthly")
      pay_periods_link = "#{frontend_url}/pay-periods"

      email_wrapper(firm: company.organization&.name) do
        <<~CONTENT
          <!-- Badge -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <span style="display: inline-block; padding: 4px 12px; background-color: #dbeafe; color: #1e40af; font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; border-radius: 9999px;">
                New #{h(freq_label)} Pay Period
              </span>
            </td>
          </tr>

          <!-- Heading -->
          <tr>
            <td style="padding: 20px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                Time to Create Payroll
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                It's time to create the next #{h(freq_label)} pay period for
                <strong style="color: #111827;">#{h(company.name)}</strong>.
                Based on your payroll schedule, the next expected dates are:
              </p>
            </td>
          </tr>

          <!-- Expected dates box -->
          <tr>
            <td style="padding: 20px 32px 0 32px;">
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f9fafb; border: 1px solid #e5e7eb; border-radius: 8px;">
                <tr>
                  <td style="padding: 16px;">
                    <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                      <tr>
                        <td style="padding: 4px 0; font-size: 13px; color: #6b7280; width: 50%;">Period:</td>
                        <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                          #{h(expected[:start_date].strftime('%m/%d/%Y'))} – #{h(expected[:end_date].strftime('%m/%d/%Y'))}
                        </td>
                      </tr>
                      <tr>
                        <td style="padding: 4px 0; font-size: 13px; color: #6b7280;">Expected Pay Date:</td>
                        <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                          #{h(expected[:pay_date].strftime('%B %d, %Y'))}
                        </td>
                      </tr>
                      <tr>
                        <td style="padding: 4px 0; font-size: 13px; color: #6b7280;">Frequency:</td>
                        <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                          #{h(freq_label.capitalize)}
                        </td>
                      </tr>
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CTA -->
          <tr>
            <td style="padding: 24px 32px 0 32px;" align="center">
              <table role="presentation" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="border-radius: 6px; background-color: #2563eb;">
                    <a href="#{h(pay_periods_link)}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                      Go to Pay Periods
                    </a>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CONTENT
      end
    end

    def upcoming_html(company:, pay_period:, days_before:)
      days_until = (pay_period.pay_date - PayrollBusinessClock.today).to_i
      urgency_label = days_until <= 0 ? "Today" : days_until == 1 ? "Tomorrow" : "in #{days_until} days"
      pay_periods_link = "#{frontend_url}/pay-periods/#{pay_period.id}"

      email_wrapper(firm: company.organization&.name) do
        <<~CONTENT
          <!-- Badge -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <span style="display: inline-block; padding: 4px 12px; background-color: #fef3c7; color: #92400e; font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; border-radius: 9999px;">
                Payroll Due #{h(urgency_label)}
              </span>
            </td>
          </tr>

          <!-- Heading -->
          <tr>
            <td style="padding: 20px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                Payroll Reminder
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                The payroll for <strong style="color: #111827;">#{h(company.name)}</strong> is due
                <strong style="color: #111827;">#{h(urgency_label)}</strong>
                (pay date: #{h(pay_period.pay_date.strftime('%B %d, %Y'))}).
              </p>
            </td>
          </tr>

          #{period_details_box(pay_period)}

          <!-- CTA -->
          <tr>
            <td style="padding: 24px 32px 0 32px;" align="center">
              <table role="presentation" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="border-radius: 6px; background-color: #2563eb;">
                    <a href="#{h(pay_periods_link)}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                      Open Pay Period
                    </a>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CONTENT
      end
    end

    def overdue_html(company:, pay_period:)
      days_overdue = (PayrollBusinessClock.today - pay_period.pay_date).to_i
      pay_periods_link = "#{frontend_url}/pay-periods/#{pay_period.id}"

      email_wrapper(firm: company.organization&.name) do
        <<~CONTENT
          <!-- Badge -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <span style="display: inline-block; padding: 4px 12px; background-color: #fee2e2; color: #991b1b; font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; border-radius: 9999px;">
                Overdue — #{days_overdue} day#{'s' if days_overdue != 1} past due
              </span>
            </td>
          </tr>

          <!-- Heading -->
          <tr>
            <td style="padding: 20px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                Payroll Overdue
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                The payroll for <strong style="color: #111827;">#{h(company.name)}</strong> has not been
                committed and is <strong style="color: #dc2626;">#{days_overdue} day#{'s' if days_overdue != 1} past the pay date</strong>
                (#{h(pay_period.pay_date.strftime('%B %d, %Y'))}).
              </p>
            </td>
          </tr>

          #{period_details_box(pay_period)}

          <!-- CTA -->
          <tr>
            <td style="padding: 24px 32px 0 32px;" align="center">
              <table role="presentation" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="border-radius: 6px; background-color: #dc2626;">
                    <a href="#{h(pay_periods_link)}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                      Open Pay Period
                    </a>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CONTENT
      end
    end

    # What each reminder asks of its reader and where its button goes. A
    # client is asked to act in the portal; the firm's staff are told what is
    # still out and sent to their own page for the cycle.
    def cycle_reminder_copy(company:, cycle:, reminder_type:, deadlines:, client:)
      files_due = reminder_type == "files_due"
      due_on = files_due ? deadlines.files_due_on : deadlines.approval_due_on
      due_label = due_on.strftime("%B %-d, %Y")
      period = PayrollSubmissions::PeriodLabel.call(cycle[:start_date], cycle[:end_date])
      firm = company.organization&.name.presence || "your payroll firm"
      name = "<strong style=\"color: #111827;\">#{h(company.name)}</strong>"
      due = "<strong style=\"color: #111827;\">#{h(due_label)}</strong>"
      paid = "everyone is paid #{h(deadlines.pay_date.strftime('%B %-d, %Y'))}"
      submission_period = cycle[:override]
      asked_again = open_file_request(submission_period)
      # Every link names the company, so it opens there whichever company the
      # reader last had open. A period page is linked only once the period
      # exists; before that, the page where files are sent.
      base = "#{frontend_url}/companies/#{company.id}"
      saved = submission_period&.persisted?
      run_link = "#{base}/pay-runs/#{cycle[:pay_period].id}" if cycle[:pay_period]

      if files_due && client
        link, label = if asked_again
          [ "#{base}/messages?#{{ thread_id: asked_again.client_portal_thread_id, request: asked_again.id }.to_query}", "Send the requested file" ]
        elsif company.portal_payroll_files_enabled?
          [ saved ? "#{base}/payroll-files/#{submission_period.id}" : "#{base}/payroll-files", "Send payroll files" ]
        end
        body = if asked_again
          "#{h(firm)} is still waiting on a file it asked you for: #{h(asked_again.title)}, for #{name}'s payroll for #{h(period)}. " \
            "Send it by #{due}, so #{paid}."
        else
          "Send #{h(firm)} the payroll files for #{name} for #{h(period)} by #{due}, so #{paid}.#{' Send them the way you usually do.' unless link}"
        end
        {
          subject: "📁 Send payroll files by #{due_on.strftime('%b %-d')} for #{company.name}",
          heading: asked_again ? "Send the file you were asked for" : "Send your payroll files",
          body: body,
          link: link, label: label, badge: "Files due #{due_on.strftime('%b %-d')}"
        }
      elsif files_due
        {
          subject: "📁 Payroll files due #{due_on.strftime('%b %-d')} for #{company.name}",
          heading: "Payroll files not in yet",
          body: (asked_again ? "#{name} still owes a file you asked for, for #{h(period)}: #{h(asked_again.title)}. " : "#{name} hasn't sent its payroll files for #{h(period)} yet. ") +
            "Files are due #{due}. Check with the client if they don't come in.",
          link: saved ? "#{base}/payroll-submissions/#{submission_period.id}" : "#{base}/payroll-submissions",
          label: "Open pay period files", badge: "Files due #{due_on.strftime('%b %-d')}"
        }
      elsif client
        {
          subject: "✅ Please approve payroll by #{due_on.strftime('%b %-d')} for #{company.name}",
          heading: "Payroll is ready for your approval",
          body: "#{h(firm)} sent the payroll for #{name} for #{h(period)}. Review it, then approve it or ask for a change by #{due}, so #{paid}.",
          link: run_link, label: "Review and approve payroll", badge: "Approve by #{due_on.strftime('%b %-d')}"
        }
      else
        {
          subject: "✅ Payroll approval due #{due_on.strftime('%b %-d')} for #{company.name}",
          heading: "Waiting on the client's approval",
          body: "The payroll for #{name} for #{h(period)} is waiting on the client's approval, due #{due}. " \
            "Follow up with the client if they haven't answered.",
          link: run_link, label: "Open the pay run", badge: "Approve by #{due_on.strftime('%b %-d')}"
        }
      end.merge(firm: firm)
    end

    # An address with no login: the deadline and dates, nothing else.
    def plain_cycle_copy(cycle:, reminder_type:, deadlines:)
      files_due = reminder_type == "files_due"
      due_on = files_due ? deadlines.files_due_on : deadlines.approval_due_on
      {
        plain: true,
        subject: "Payroll reminder: #{files_due ? 'files' : 'approval'} due #{due_on.strftime('%b %-d')}",
        heading: files_due ? "Payroll files due" : "Payroll approval due",
        lead: files_due ? "Payroll files are due for a payroll on this reminder list." : "A payroll on this reminder list is waiting for approval.",
        rows: [ [ "Period:", plain_range(cycle[:start_date], cycle[:end_date]) ],
                [ files_due ? "Files due:" : "Approve by:", plain_date(due_on) ], [ "Pay date:", plain_date(deadlines.pay_date) ] ]
      }
    end

    def plain_date(date)
      date.strftime("%B %-d, %Y")
    end

    def plain_range(start_date, end_date)
      "#{start_date.strftime('%m/%d/%Y')} – #{end_date.strftime('%m/%d/%Y')}"
    end

    # For an address no login uses: no company, firm or person names, no
    # amounts and no request titles. copy: subject, heading, lead, rows.
    def plain_html(copy)
      email_wrapper do
        <<~CONTENT
          <!-- Heading -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                #{h(copy[:heading])}
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                #{h(copy[:lead])} No login uses this email address, so this reminder leaves out company names and details.
                To see them, ask your payroll firm for a login with this address.
              </p>
            </td>
          </tr>

          <!-- Dates box -->
          <tr>
            <td style="padding: 20px 32px 0 32px;">
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f9fafb; border: 1px solid #e5e7eb; border-radius: 8px;">
                <tr>
                  <td style="padding: 16px;">
                    <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                      #{copy[:rows].map { |label, value| %(<tr><td style="padding: 4px 0; font-size: 13px; color: #6b7280; width: 50%;">#{h(label)}</td><td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">#{h(value)}</td></tr>) }.join("\n")}
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CONTENT
      end
    end

    def cycle_reminder_html(copy:, cycle:, deadlines:, company:)
      rows = [
        [ "Period:", "#{cycle[:start_date].strftime('%m/%d/%Y')} – #{cycle[:end_date].strftime('%m/%d/%Y')}" ],
        [ "Files due:", deadlines.files_due_on.strftime("%B %d, %Y") ],
        [ "Approve by:", deadlines.approval_due_on.strftime("%B %d, %Y") ],
        [ "Pay date:", deadlines.pay_date.strftime("%B %d, %Y") ]
      ]
      cta = if copy[:link]
        <<~CTA
          <!-- CTA -->
          <tr>
            <td style="padding: 24px 32px 0 32px;" align="center">
              <table role="presentation" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="border-radius: 6px; background-color: #2563eb;">
                    <a href="#{h(copy[:link])}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                      #{h(copy[:label])}
                    </a>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CTA
      end

      email_wrapper(firm: company.organization&.name) do
        <<~CONTENT
          <!-- Badge -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <span style="display: inline-block; padding: 4px 12px; background-color: #dbeafe; color: #1e40af; font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; border-radius: 9999px;">
                #{h(copy[:badge])}
              </span>
            </td>
          </tr>

          <!-- Heading -->
          <tr>
            <td style="padding: 20px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                #{h(copy[:heading])}
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                #{copy[:body]}
              </p>
            </td>
          </tr>

          <!-- Firm schedule box -->
          <tr>
            <td style="padding: 20px 32px 0 32px;">
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f9fafb; border: 1px solid #e5e7eb; border-radius: 8px;">
                <tr>
                  <td style="padding: 16px;">
                    <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                      #{rows.map { |label, value| %(<tr><td style="padding: 4px 0; font-size: 13px; color: #6b7280; width: 50%;">#{h(label)}</td><td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">#{h(value)}</td></tr>) }.join("\n")}
                    </table>
                  </td>
                </tr>
              </table>
              <p style="margin: 8px 0 0 0; font-size: 11px; line-height: 1.6; color: #6b7280;">
                These are #{h(copy[:firm])}'s working deadlines for this payroll, not tax deposit due dates.
              </p>
            </td>
          </tr>

          #{cta}
        CONTENT
      end
    end

    def pay_period_not_ready_html(company:, alert:, cutoff:)
      start_date = Date.iso8601(alert[:start_date])
      end_date = Date.iso8601(alert[:end_date])
      period = "#{start_date.strftime('%m/%d/%Y')} – #{end_date.strftime('%m/%d/%Y')}"
      cutoff_label = cutoff.strftime("%B %-d, %Y at %-l:%M %p Guam time")
      link = if alert[:pay_period_id]
        "#{frontend_url}/companies/#{company.id}/pay-runs/#{alert[:pay_period_id]}"
      else
        "#{frontend_url}/companies/#{company.id}/pay-runs"
      end
      missed = alert[:state] == "cutoff_missed"
      intro = "#{h(company.name)}'s next pay period (#{h(period)})"
      source = h(alert[:source_name])
      reason = alert[:publication_error] ? " #{source} said: #{h(alert[:publication_error])}" : ""
      deadline = "<strong style=\"color: #111827;\">#{h(cutoff_label)}</strong>#{' (estimated from the pay schedule)' if alert[:dates_provisional]}"
      body = case alert[:state]
      when "needs_pay_run"
        "#{intro} has no pay run yet. #{pay_period_not_ready_detail(alert)} Do this before #{deadline}."
      when "needs_schedule_fix"
        "#{intro} can't be created until its pay schedule is fixed. Update the pay schedule, then create the pay run before #{deadline}."
      when "needs_publication"
        "#{intro} has a pay run, but its cutoff is not published to #{source} yet. Publish it before #{deadline}."
      when "publication_pending"
        "#{intro}'s cutoff was sent to #{source}, but #{source} hasn't confirmed it yet.#{reason} " \
          "Retry delivery from the pay run; if #{source} still doesn't confirm, contact Shimizu Technology before #{deadline}."
      when "publication_failed"
        "#{source} didn't accept #{intro}'s cutoff.#{reason} Open the pay run, fix the problem and send it again before #{deadline}."
      else
        "#{intro} was not ready before its time cutoff (#{h(cutoff_label)}). #{pay_period_not_ready_recovery(alert)}#{reason}"
      end
      body += "<br><br><strong style=\"color: #b91c1c;\">Check the pay schedule:</strong> #{h(alert[:schedule_blocker])}" if alert[:schedule_blocker]
      rows = [
        [ "Period:", period ],
        [ missed ? "Cutoff was:" : "Cutoff:", "#{cutoff_label}#{' (estimated)' if alert[:dates_provisional]}" ],
        [ "Pay date:", "#{Date.iso8601(alert[:pay_date]).strftime('%B %d, %Y')}#{' (from the pay schedule)' if alert[:dates_provisional] && !alert[:pay_period_id]}" ]
      ]

      email_wrapper(firm: company.organization&.name) do
        <<~CONTENT
          <!-- Badge -->
          <tr>
            <td style="padding: 28px 32px 0 32px; text-align: center;">
              <span style="display: inline-block; padding: 4px 12px; background-color: #{missed ? '#fee2e2' : '#fef3c7'}; color: #{missed ? '#991b1b' : '#92400e'}; font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; border-radius: 9999px;">
                #{missed ? 'Cutoff missed' : "Cutoff #{h(cutoff.strftime('%b %-d'))}"}
              </span>
            </td>
          </tr>

          <!-- Heading -->
          <tr>
            <td style="padding: 20px 32px 0 32px; text-align: center;">
              <h1 style="margin: 0; color: #111827; font-size: 22px; line-height: 1.4; font-weight: 700;">
                #{missed ? 'Next pay period missed its cutoff' : 'Next pay period not ready'}
              </h1>
            </td>
          </tr>

          <!-- Body -->
          <tr>
            <td style="padding: 16px 32px 0 32px; text-align: center;">
              <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                #{body}
              </p>
            </td>
          </tr>

          <!-- Period box -->
          <tr>
            <td style="padding: 20px 32px 0 32px;">
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f9fafb; border: 1px solid #e5e7eb; border-radius: 8px;">
                <tr>
                  <td style="padding: 16px;">
                    <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                      #{rows.map { |label, value| %(<tr><td style="padding: 4px 0; font-size: 13px; color: #6b7280; width: 50%;">#{h(label)}</td><td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">#{h(value)}</td></tr>) }.join("\n")}
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CTA -->
          <tr>
            <td style="padding: 24px 32px 0 32px;" align="center">
              <table role="presentation" cellspacing="0" cellpadding="0">
                <tr>
                  <td style="border-radius: 6px; background-color: #{missed ? '#dc2626' : '#2563eb'};">
                    <a href="#{h(link)}" target="_blank" style="display: inline-block; padding: 13px 36px; color: #ffffff; text-decoration: none; font-size: 14px; font-weight: 700; letter-spacing: 0.01em;">
                      #{alert[:pay_period_id] ? 'Open Pay Run' : 'Go to Pay Runs'}
                    </a>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        CONTENT
      end
    end

    # Source-specific next step for a period with no pay run yet.
    def pay_period_not_ready_detail(alert)
      if alert[:source_kind] == "calendar_source"
        "Create it and publish its cutoff to #{h(alert[:source_name])}."
      else
        "Create it in Payroll."
      end
    end

    def pay_period_not_ready_recovery(alert)
      case alert[:recovery]
      when "retry_delivery"
        "#{h(alert[:source_name])} hasn't confirmed this cutoff, and it may already have it. " \
          "Retry delivery from the pay run; if #{h(alert[:source_name])} still doesn't confirm, contact Shimizu Technology."
      when "lock_without_published_period"
        "Payroll can no longer publish it. In #{h(alert[:source_name])}, use " \
          "<strong style=\"color: #111827;\">Lock without a published period</strong>. Then open the pay run and choose " \
          "<strong style=\"color: #111827;\">Retrieve Finalized Batch</strong>."
      else
        "Create the pay run now and check that time for the period is reviewed before you run payroll."
      end
    end

    def period_details_box(pay_period)
      <<~HTML
        <!-- Info box -->
        <tr>
          <td style="padding: 20px 32px 0 32px;">
            <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f9fafb; border: 1px solid #e5e7eb; border-radius: 8px;">
              <tr>
                <td style="padding: 16px;">
                  <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                    <tr>
                      <td style="padding: 4px 0; font-size: 13px; color: #6b7280; width: 50%;">Period:</td>
                      <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                        #{h(pay_period.start_date.strftime('%m/%d/%Y'))} – #{h(pay_period.end_date.strftime('%m/%d/%Y'))}
                      </td>
                    </tr>
                    <tr>
                      <td style="padding: 4px 0; font-size: 13px; color: #6b7280;">Pay Date:</td>
                      <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                        #{h(pay_period.pay_date.strftime('%B %d, %Y'))}
                      </td>
                    </tr>
                    <tr>
                      <td style="padding: 4px 0; font-size: 13px; color: #6b7280;">Status:</td>
                      <td style="padding: 4px 0; font-size: 13px; color: #111827; font-weight: 600;">
                        #{h(pay_period.status.capitalize)}
                      </td>
                    </tr>
                  </table>
                </td>
              </tr>
            </table>
          </td>
        </tr>
      HTML
    end

    def email_wrapper(firm: nil)
      content = yield
      brand_name = firm.to_s.squish.presence || "Payroll reminders"
      monogram = brand_name.split.filter_map { |word| word[/[[:alnum:]]/] }.first(2).join.upcase

      <<~HTML
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>#{h(brand_name)} — Payroll Reminder</title>
          </head>
          <body style="margin: 0; padding: 0; background-color: #f3f4f6; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif; -webkit-font-smoothing: antialiased;">
            <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f3f4f6;">
              <tr>
                <td align="center" style="padding: 40px 16px;">

                  <!-- Card -->
                  <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width: 500px; background-color: #ffffff; border: 1px solid #e5e7eb; border-radius: 12px; overflow: hidden;">

                    <!-- Brand accent -->
                    <tr><td style="height: 4px; background: linear-gradient(90deg, #2563eb, #3b82f6); font-size: 0; line-height: 0;">&nbsp;</td></tr>

                    <!-- Logo -->
                    <tr>
                      <td style="padding: 32px 32px 0 32px; text-align: center;">
                        <table role="presentation" cellspacing="0" cellpadding="0" style="margin: 0 auto;">
                          <tr>
                            <td style="width: 36px; height: 36px; background-color: #2563eb; border-radius: 8px; text-align: center; vertical-align: middle;">
                              <span style="color: #ffffff; font-weight: bold; font-size: 16px; line-height: 36px;">#{h(monogram)}</span>
                            </td>
                            <td style="padding-left: 10px; vertical-align: middle;">
                              <span style="font-size: 18px; font-weight: 700; color: #111827;">#{h(brand_name)}</span>
                            </td>
                          </tr>
                        </table>
                      </td>
                    </tr>

                    <!-- Divider -->
                    <tr>
                      <td style="padding: 24px 32px 0 32px;">
                        <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                          <tr><td style="height: 1px; background-color: #e5e7eb; font-size: 0;">&nbsp;</td></tr>
                        </table>
                      </td>
                    </tr>

                    #{content}

                    <!-- Footer -->
                    <tr>
                      <td style="padding: 28px 32px 32px 32px;">
                        <table role="presentation" width="100%" cellspacing="0" cellpadding="0">
                          <tr><td style="height: 1px; background-color: #e5e7eb; font-size: 0;">&nbsp;</td></tr>
                        </table>
                        <p style="margin: 16px 0 0 0; font-size: 11px; line-height: 1.6; color: #6b7280; text-align: center;">
                          This is an automated payroll reminder.<br>
                          To change reminder settings, visit your company's Payroll Reminders configuration.
                        </p>
                      </td>
                    </tr>

                  </table>
                  <!-- /Card -->

                </td>
              </tr>
            </table>
          </body>
        </html>
      HTML
    end
  end
end
