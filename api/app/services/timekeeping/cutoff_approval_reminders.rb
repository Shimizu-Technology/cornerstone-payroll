# frozen_string_literal: true

require "cgi"

module Timekeeping
  # Emails each configured approver (an active review-group reviewer who can
  # still review the company) two days and one day before the effective
  # cutoff, local calendar days, from SEND_FROM_HOUR, while shifts in their
  # groups still need approval (p3.06, #879).
  #
  # Exactly once per (pay period, cutoff time, days before, recipient): the
  # claim is an INSERT ... ON CONFLICT DO NOTHING against a unique index, so a
  # retried or overlapping job claims nothing new. Delivery then locks each
  # claimed row (FOR UPDATE SKIP LOCKED) and sends with an idempotency key
  # derived from the row, so a send that succeeded before its status was saved
  # is deduplicated by the provider on retry. A moved cutoff is a new cutoff
  # time and gets its own reminders.
  #
  # Only demo companies with the cutoff switch on are ever read; every send
  # goes through DemoOutbound, so only allow-listed addresses receive mail.
  # The email carries the period, the deadline and a shift count: no pay
  # rates, wages, hours or worker names.
  class CutoffApprovalReminders
    DAYS_BEFORE = [ 2, 1 ].freeze
    SEND_FROM_HOUR = 8
    IDEMPOTENCY_PREFIX = "tk-cutoff-reminder-v1-"

    def self.company_ids
      TenantScope.as_system(reason: "Discover companies with timekeeping cutoff reminders on") do
        Company.where(id: CompanyModuleSwitch.open.where(key: Cutoff::SWITCH_KEY).select(:company_id))
          .to_a.select { |company| ModuleSwitch.key_allowed_for_company?(company, Cutoff::SWITCH_KEY) }.map(&:id)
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

    # Writes one pending row per due recipient. Returns how many were new.
    def claim!
      Cutoff.with_enabled_company(@company) do |locked_company|
        resolved = Cutoff.active(locked_company, now: @now)
        next { status: "no_cutoff", count: 0 } unless resolved

        days = days_before(resolved)
        next { status: "not_due", count: 0 } unless due?(resolved, days)

        counts = CutoffPendingApprovals.by_review_group(resolved.pay_period)
        next { status: "nothing_pending", count: 0 } if counts.empty?

        rows = recipient_counts(locked_company, counts).map do |user_id, count|
          {
            company_id: locked_company.id, pay_period_id: resolved.pay_period.id, recipient_user_id: user_id,
            cutoff_at: resolved.cutoff_at, days_before: days, notice_version: resolved.notice_version,
            pending_shift_count: count, status: "pending", attempts: 0, created_at: @now, updated_at: @now
          }
        end
        next { status: "no_recipients", count: 0 } if rows.empty?

        inserted = TimekeepingCutoffReminderDelivery.insert_all(rows, unique_by: :idx_tk_cutoff_reminders_once, returning: %w[id])
        { status: "claimed", count: inserted.rows.size }
      end
    end

    def days_before(resolved)
      zone = resolved.time_zone
      (resolved.cutoff_at.in_time_zone(zone).to_date - @now.in_time_zone(zone).to_date).to_i
    end

    def due?(resolved, days)
      DAYS_BEFORE.include?(days) && resolved.cutoff_at > @now && @now.in_time_zone(resolved.time_zone).hour >= SEND_FROM_HOUR
    end

    # { user_id => pending shifts across that approver's groups }
    def recipient_counts(company, counts)
      group_ids = counts.keys.grep(Integer)
      return {} if group_ids.empty?

      reviewers = TimekeepingReviewGroupReviewer.active.where(company_id: company.id, review_group_id: group_ids)
        .pluck(:user_id, :review_group_id).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      users = User.where(id: reviewers.keys).index_by(&:id)
      reviewers.each_with_object({}) do |(user_id, groups), result|
        user = users[user_id]
        next unless user && Timekeeping::ShiftReview.can_review_company?(user: user, company: company)

        total = groups.sum { |group_id| counts.fetch(group_id, 0) }
        result[user_id] = total if total.positive?
      end
    end

    # Pending or failed rows whose cutoff is still ahead.
    def deliverable_ids
      TimekeepingCutoffReminderDelivery.deliverable.where(company_id: @company.id).where("cutoff_at > ?", @now)
        .order(:id).pluck(:id)
    end

    def deliver!(delivery_id)
      TimekeepingCutoffReminderDelivery.transaction do
        delivery = TimekeepingCutoffReminderDelivery.deliverable.where(company_id: @company.id)
          .lock("FOR UPDATE SKIP LOCKED").find_by(id: delivery_id)
        next unless delivery

        status = Cutoff.enabled?(@company) ? send_email(delivery) : "skipped"
        delivery.update!(
          status: status, attempts: delivery.attempts + 1,
          sent_at: (@now if TimekeepingCutoffReminderDelivery::DELIVERED.include?(status)),
          last_error_class: (@last_error_class if status == "failed")
        )
        status
      end
    end

    private

    def send_email(delivery)
      @last_error_class = nil
      user = delivery.recipient_user
      return "skipped" unless StagingMailTransport.available? && from_email.present? && user&.email.present?

      response = DemoOutbound.scoped(@company) do
        StagingMailTransport.deliver(
          { from: from_email, to: user.email, subject: subject(delivery), html: html(delivery, user) },
          options: { idempotency_key: "#{IDEMPOTENCY_PREFIX}#{delivery.id}" }
        )
      end
      return "refused" if response["suppressed"]
      return "captured" if response["staging_captured"] || response["local_captured"]

      "sent"
    rescue StandardError => e
      @last_error_class = e.class.name.to_s.first(200)
      Rails.logger.error("[TimekeepingCutoffReminder] delivery=#{delivery.id} failed: #{e.class}")
      "failed"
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
      user.time_supervisor? ? "#{base}/supervisor" : "#{base}/companies/#{@company.id}/timekeeping-review"
    end

    def html(delivery, user)
      h = ->(value) { CGI.escapeHTML(value.to_s) }
      count = delivery.pending_shift_count
      <<~HTML
        <p>#{h.call(count)} #{h.call('shift'.pluralize(count))} in your review groups at #{h.call(@company.name)} still need approval for the #{h.call(period_label(delivery))} pay period.</p>
        <p>Please review them by <strong>#{h.call(deadline(delivery))}</strong>, when time for this period locks.</p>
        <p><a href="#{h.call(review_link(user))}">Open shift review</a></p>
        <p>Replies to this email are not monitored.</p>
      HTML
    end
  end
end
