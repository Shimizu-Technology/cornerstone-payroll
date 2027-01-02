# frozen_string_literal: true

require "cgi"

module Timekeeping
  # Emails each configured approver (an active review-group reviewer who can
  # still review the company) two days and one day before the effective
  # cutoff, local calendar days, from SEND_FROM_HOUR, and once more in the last
  # four hours whatever the time of day (W-D), while shifts in their groups
  # still need approval (p3.06, #879).
  #
  # Exactly once per (pay period, cutoff time, days before, recipient), where
  # the four-hour reminder has days before 0: the
  # claim is an INSERT ... ON CONFLICT DO NOTHING against a unique index, so a
  # retried or overlapping job claims nothing new. Delivery then leases each
  # claimed row in a short transaction (FOR UPDATE SKIP LOCKED), calls the
  # provider with no transaction open, and records the outcome in a second
  # short one. The idempotency key is derived from the row and the exact email,
  # so a send that succeeded before its status was saved is deduplicated by the
  # provider on retry, and an email that changed between attempts never reuses
  # a key it was not sent under. A moved cutoff is a new cutoff time and gets its own reminders; a
  # row for the old time is skipped, never sent. A day reminder still unsent
  # when the last four hours begin is skipped too: the four-hour reminder
  # replaces it, so one run never sends both. An approver is never asked to
  # approve their own shifts.
  #
  # Only companies where Cutoff.enabled? holds are ever read: phone clock on and
  # a time cutoff mode other than off. Every send goes through
  # DemoOutbound, so a demo's mail reaches only allow-listed addresses.
  # The email carries the period, the deadline and a shift count: no pay
  # rates, wages, hours or worker names.
  class CutoffApprovalReminders
    DAYS_BEFORE = [ 2, 1 ].freeze
    SEND_FROM_HOUR = 8
    LAST_CALL = 4.hours
    # The status one run reports when periods differ, most progress first.
    STATUS_ORDER = %w[claimed no_recipients nothing_pending not_due].freeze
    IDEMPOTENCY_PREFIX = "tk-cutoff-reminder-v1-"

    # Cutoff.enabled? for every company with a cutoff mode on, in a fixed
    # number of queries rather than two per company.
    def self.company_ids
      TenantScope.as_system(reason: "Discover companies with timekeeping cutoff reminders on") do
        companies = Company.includes(:organization)
          .where(id: TimekeepingPolicySetting.where.not(time_cutoff_mode: CutoffMode::OFF).select(:company_id)).to_a
          .select { |company| Cutoff.usable_company?(company) }
        open_ids = ModuleSwitch.enabled_company_ids(companies, Cutoff::PARENT_KEY).to_set
        companies.map(&:id).select { |id| open_ids.include?(id) }
      end
    end

    def self.call_due(now: Time.current)
      company_ids.map do |company_id|
        TenantScope.with_company(company_id) do
          company = Company.find_by(id: company_id)
          company ? new(company: company, now: now).call : { company_id: company_id, status: "missing" }
        end
      rescue StandardError => e
        Rails.error.report(e, handled: true, severity: :error, context: { operation: "timekeeping_cutoff_reminders", company_id: company_id })
        { company_id: company_id, status: "failed" }
      end
    end

    def initialize(company:, now: Time.current)
      @company = company
      @now = now
    end

    def call
      claimed = claim!
      delivered = deliverable_ids.map { |id| deliver!(id) }.compact
      { company_id: @company.id, status: claimed[:status], claimed: claimed[:count], delivered: delivered.tally }
    rescue ModuleSwitch::Off
      { company_id: @company.id, status: "off" }
    end

    # Writes one pending row per due recipient, for every open pay period whose
    # own cutoff is due: an earlier open period (the one the notice shows)
    # never hides a later period that has shifts waiting. Returns how many rows
    # were new.
    def claim!
      Cutoff.with_enabled_company(@company) do |locked_company|
        results = open_cutoffs(locked_company).map { |resolved| claim_period!(locked_company, resolved) }
        next { status: "no_cutoff", count: 0 } if results.empty?

        {
          status: STATUS_ORDER.find { |status| results.any? { |result| result[:status] == status } } || "not_due",
          count: results.sum { |result| result[:count] }
        }
      end
    end

    def claim_period!(company, resolved)
      kind, days = due_reminder(resolved)
      return { status: "not_due", count: 0 } unless kind

      shifts = CutoffPendingApprovals.pending_shifts(resolved.pay_period, now: @now)
      return { status: "nothing_pending", count: 0 } if shifts.empty?

      rows = recipient_counts(company, shifts).map do |user_id, count|
        {
          company_id: company.id, pay_period_id: resolved.pay_period.id, recipient_user_id: user_id,
          cutoff_at: resolved.cutoff_at, reminder_kind: kind, days_before: days, notice_version: resolved.notice_version,
          pending_shift_count: count, status: "pending", attempts: 0, created_at: @now, updated_at: @now
        }
      end
      return { status: "no_recipients", count: 0 } if rows.empty?

      inserted = TimekeepingCutoffReminderDelivery.insert_all(rows, unique_by: :idx_tk_cutoff_reminders_once, returning: %w[id])
      { status: "claimed", count: inserted.rows.size }
    end

    # Every open regular pay period with a cutoff still ahead, each resolved on
    # its own (its override, else its schedule), earliest first.
    def open_cutoffs(company)
      periods = Cutoff.candidate_periods(company, now: @now)
      rows = TimekeepingCutoff.where(company_id: company.id, pay_period_id: periods.map(&:id)).index_by(&:pay_period_id)
      periods.filter_map { |period| Cutoff.resolve(period, row: rows[period.id]) }.select { |resolved| resolved.cutoff_at > @now }
    end

    def days_before(resolved)
      zone = resolved.time_zone
      (resolved.cutoff_at.in_time_zone(zone).to_date - @now.in_time_zone(zone).to_date).to_i
    end

    # The one reminder due now as [kind, days before], or nil. In the last four
    # hours only the last call is due, so nobody gets two emails at once.
    def due_reminder(resolved)
      return unless resolved.cutoff_at > @now
      return [ TimekeepingCutoffReminderDelivery::FOUR_HOUR, 0 ] if resolved.cutoff_at - @now <= LAST_CALL

      days = days_before(resolved)
      return unless DAYS_BEFORE.include?(days) && @now.in_time_zone(resolved.time_zone).hour >= SEND_FROM_HOUR

      [ TimekeepingCutoffReminderDelivery::DAY, days ]
    end

    # { user_id => pending shifts across that approver's groups, never their own }
    def recipient_counts(company, shifts)
      group_ids = shifts.filter_map(&:group_id).uniq
      return {} if group_ids.empty?

      reviewers = TimekeepingReviewGroupReviewer.active.where(company_id: company.id, review_group_id: group_ids)
        .pluck(:user_id, :review_group_id).group_by(&:first).transform_values { |pairs| pairs.map(&:last).uniq }
      users = User.where(id: reviewers.keys).index_by(&:id)
      own_employee_ids = CutoffPendingApprovals.self_employee_ids(company_id: company.id, user_ids: reviewers.keys)
      reviewers.each_with_object({}) do |(user_id, groups), result|
        user = users[user_id]
        next unless user && Timekeeping::ShiftReview.can_review_company?(user: user, company: company)

        total = shifts.count { |shift| groups.include?(shift.group_id) && !own_employee_ids[user_id]&.include?(shift.employee_id) }
        result[user_id] = total if total.positive?
      end
    end

    # What this approver still has to approve right now: pending shifts in the
    # review groups they are still an active reviewer of, never their own, and
    # which of those groups the shifts are in.
    Waiting = Data.define(:count, :group_ids)

    def current_pending(user_id, pay_period)
      groups = TimekeepingReviewGroupReviewer.active.where(company_id: @company.id, user_id: user_id).pluck(:review_group_id).to_set
      return Waiting.new(count: 0, group_ids: []) if groups.empty?

      own = CutoffPendingApprovals.self_employee_ids(company_id: @company.id, user_ids: [ user_id ])[user_id]
      shifts = CutoffPendingApprovals.pending_shifts(pay_period, now: @now)
        .select { |shift| groups.include?(shift.group_id) && !own&.include?(shift.employee_id) }
      Waiting.new(count: shifts.size, group_ids: shifts.map(&:group_id).uniq)
    end

    # Pending, failed or abandoned rows whose cutoff is still ahead.
    def deliverable_ids
      TimekeepingCutoffReminderDelivery.claimable(@now).where(company_id: @company.id).where("cutoff_at > ?", @now)
        .order(:id).pluck(:id)
    end

    # Three steps so the provider call never holds a database lock: a short
    # transaction claims the row (FOR UPDATE SKIP LOCKED) and leases it, the
    # send happens with no transaction open, and a second short transaction
    # records the outcome.
    def deliver!(delivery_id)
      waiting = recheck_pending(delivery_id)
      delivery = lease!(delivery_id, waiting: waiting)
      return unless delivery
      return delivery.status if delivery.status == "skipped"

      # The evidence check above can take a while. Membership is read once more
      # immediately before the provider call, so a reviewer removed meanwhile
      # is never emailed.
      return record!(delivery, "skipped", nil) unless still_reviewer?(delivery, waiting)

      status, error_class = send_email(delivery)
      record!(delivery, status, error_class)
    end

    private

    # The recipient's pending shifts as of right now, read before the lease so
    # no row lock is held while shift review's evidence checks run. nil when
    # the row is gone, past its cutoff, or for a cutoff that has moved (the
    # lease decides those).
    def recheck_pending(delivery_id)
      delivery = TimekeepingCutoffReminderDelivery.claimable(@now).where(company_id: @company.id).find_by(id: delivery_id)
      return unless delivery && delivery.cutoff_at > @now && Cutoff.enabled?(@company)
      return unless current_cutoff?(delivery) && recipient_can_review?(delivery.recipient_user)

      current_pending(delivery.recipient_user_id, delivery.pay_period)
    end

    # Returns the leased delivery, the delivery marked "skipped" when it should
    # never be sent, or nil to leave it for a later run. A reminder is skipped
    # for good only when it can never be right: its cutoff was moved or has
    # passed, the four-hour reminder has replaced it, its recipient can no longer review, they are no longer a reviewer
    # of a group with shifts waiting, or everything in their groups is already
    # approved. Anything that may clear up before the cutoff (the switch
    # momentarily off, no mail transport, no sender address) leaves the row
    # pending or failed. The count is refreshed only before the first attempt:
    # once a send has been tried, its idempotency key is bound to that email, and
    # the provider refuses the same key with different content, so a retry
    # sends exactly what the first attempt did (or nothing).
    #
    # The lease runs under Cutoff.with_enabled_company, the locks claiming
    # takes, so a switch-off or company change waits for it; while the
    # company is off the row stays pending.
    def lease!(delivery_id, waiting: nil)
      TimekeepingCutoffReminderDelivery.transaction do
        Cutoff.with_enabled_company(@company) do |locked_company|
          delivery = TimekeepingCutoffReminderDelivery.claimable(@now).where(company_id: @company.id)
            .lock("FOR UPDATE SKIP LOCKED").find_by(id: delivery_id)
          next unless delivery && delivery.cutoff_at > @now
          next unless Cutoff.enabled?(locked_company)

          if superseded?(delivery)
            delivery.update!(status: "skipped")
            next delivery
          end
          unless current_cutoff?(delivery) && recipient_can_review?(delivery.recipient_user) && waiting&.count.to_i.positive?
            delivery.update!(status: "skipped")
            next delivery
          end
          next unless StagingMailTransport.available? && from_email.present?

          attributes = { status: "pending", attempts: delivery.attempts + 1, updated_at: @now }
          attributes[:pending_shift_count] = waiting.count if delivery.attempts.zero?
          delivery.update!(attributes)
          delivery
        end
      end
    rescue ModuleSwitch::Off
      nil
    end

    # A day reminder in the last four hours, when only the last call is due.
    def superseded?(delivery)
      delivery.reminder_kind == TimekeepingCutoffReminderDelivery::DAY && delivery.cutoff_at - @now <= LAST_CALL
    end

    # The delivery's own pay period still has this cutoff time. Whatever notice
    # the company is showing right now does not matter.
    def current_cutoff?(delivery)
      resolved = open_cutoffs(@company).find { |candidate| candidate.pay_period.id == delivery.pay_period_id }
      resolved.present? && resolved.cutoff_at.to_i == delivery.cutoff_at.to_i
    end

    # Still an active reviewer of a group that has shifts waiting, and still
    # allowed to review the company, as of now.
    def still_reviewer?(delivery, waiting)
      user = User.find_by(id: delivery.recipient_user_id)
      recipient_can_review?(user) &&
        TimekeepingReviewGroupReviewer.active.where(company_id: @company.id, user_id: user.id, review_group_id: waiting.group_ids).exists?
    end

    def recipient_can_review?(user)
      user.present? && user.email.present? && Timekeeping::ShiftReview.can_review_company?(user: user, company: @company)
    end

    def record!(delivery, status, error_class)
      TimekeepingCutoffReminderDelivery.transaction do
        TimekeepingCutoffReminderDelivery.lock("FOR UPDATE").find(delivery.id).update!(
          status: status,
          sent_at: (@now if TimekeepingCutoffReminderDelivery::DELIVERED.include?(status)),
          last_error_class: (error_class if status == "failed")
        )
      end
      status
    end

    # [status, error class]
    def send_email(delivery)
      user = delivery.recipient_user
      payload = { from: from_email, to: user.email, subject: subject(delivery), html: html(delivery, user) }
      response = DemoOutbound.scoped(@company) do
        StagingMailTransport.deliver(payload, options: { idempotency_key: idempotency_key(delivery, payload) })
      end
      return [ "refused" ] if response["suppressed"]
      return [ "captured" ] if response["staging_captured"] || response["local_captured"]

      [ "sent" ]
    rescue StandardError => e
      Rails.logger.error("[TimekeepingCutoffReminder] delivery=#{delivery.id} failed: #{e.class}")
      [ "failed", e.class.name.to_s.first(200) ]
    end

    # One key per delivery and exact email. A retry of an unchanged email reuses
    # its key, so the provider deduplicates a send that succeeded before its
    # status was saved. If anything in the email moved between attempts (a
    # renamed company, a changed address or link), the key moves with it: the
    # provider rejects a reused key with different content, and the table has
    # no column to freeze the first rendering in.
    def idempotency_key(delivery, payload)
      "#{IDEMPOTENCY_PREFIX}#{delivery.id}-#{Digest::SHA256.hexdigest(JSON.generate(payload))[0, 16]}"
    end

    def from_email
      ENV["RESEND_FROM_EMAIL"].presence || ENV["MAILER_FROM_EMAIL"].presence
    end

    def zone_for(delivery)
      Cutoff.time_zone_for(delivery.pay_period).tzinfo.name
    end

    def deadline(delivery)
      delivery.cutoff_at.in_time_zone(zone_for(delivery)).strftime("%A, %b %-d at %-l:%M %p")
    end

    def period_label(delivery)
      period = delivery.pay_period
      "#{period.start_date.strftime('%b %-d')}–#{period.end_date.strftime('%b %-d')}"
    end

    def subject(delivery)
      count = delivery.pending_shift_count
      "Approve #{@company.name} time by #{deadline(delivery)}: #{count} #{'shift'.pluralize(count)} waiting"
    end

    def review_link(user)
      base = ENV.fetch("FRONTEND_URL") { ENV.fetch("ALLOWED_ORIGINS", "http://localhost:5173").split(",").first.strip }.chomp("/")
      user.time_supervisor? ? "#{base}/supervisor/shifts?status=needs_review" : "#{base}/companies/#{@company.id}/timekeeping-review"
    end

    def html(delivery, user)
      h = ->(value) { CGI.escapeHTML(value.to_s) }
      count = delivery.pending_shift_count
      <<~HTML
        <p>#{h.call(count)} #{h.call('shift'.pluralize(count))} in your review groups at #{h.call(@company.name)} still need approval for the #{h.call(period_label(delivery))} pay period.</p>
        <p>Please review them before the time cutoff on <strong>#{h.call(deadline(delivery))}</strong>.</p>
        <p><a href="#{h.call(review_link(user))}">Open shift review</a></p>
        <p>Replies to this email are not monitored.</p>
      HTML
    end
  end
end
