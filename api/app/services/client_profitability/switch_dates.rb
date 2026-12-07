# frozen_string_literal: true

module ClientProfitability
  # Sets and retires native-time switch dates for the practice company
  # (p2.07). Setting a date for a subject that already has one retires the
  # earlier date with the same reason, so every change stays on record.
  #
  # Lock order: Organization (FOR NO KEY UPDATE, the mode a Tax refresh holds
  # while it saves) -> Company (FOR SHARE) -> Phone clock switch. A refresh
  # already fetching when a date is set waits here and then reads the date
  # before it writes, so it can't save Tax rows into the new native interval.
  class SwitchDates
    SWITCH_KEY = TimeAuthority::SWITCH_KEY
    EARLIEST = Date.new(2020, 1, 1)
    MAX_FUTURE_DAYS = 366

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    def initialize(organization:, actor:, settings: ClientProfitabilitySetting.for(organization))
      @organization = organization
      @actor = actor
      @settings = settings
    end

    def set!(subject_kind:, effective_on:, reason:, tax_user_id: nil, user_id: nil)
      subject_kind = subject_kind.to_s
      raise Error.new("invalid_subject", "Choose everyone, a Tax user or a time-only contributor.") unless
        TimekeepingTimeAuthorityBoundary::SUBJECT_KINDS.include?(subject_kind)

      date = parse_date!(effective_on)
      reason = reason_text!(reason)
      with_locks do |company|
        subject = subject_attributes!(company, subject_kind, tax_user_id, user_id)
        existing = TimekeepingTimeAuthorityBoundary.active.where(company_id: company.id, **subject).lock.first
        if existing&.effective_on == date
          raise Error.new("unchanged", "That person already switches to Payroll time on #{date.strftime('%B %-d, %Y')}.",
            status: :conflict)
        end

        retire_row!(existing, "Replaced by a new switch date: #{reason}") if existing
        boundary = TimekeepingTimeAuthorityBoundary.create!(company: company, **subject, effective_on: date, reason: reason,
          set_by_user: @actor, status: "active")
        audit!(company, "time_authority_boundary.set", boundary, effective_on: date.iso8601, replaced_id: existing&.id,
          previous_effective_on: existing&.effective_on&.iso8601)
        boundary
      end
    end

    def retire!(boundary_id:, reason:)
      reason = reason_text!(reason)
      with_locks do |company|
        boundary = TimekeepingTimeAuthorityBoundary.active.lock.find_by(id: boundary_id, company_id: company.id)
        raise Error.new("not_found", "That switch date is no longer active.", status: :not_found) unless boundary

        retire_row!(boundary, reason)
        audit!(company, "time_authority_boundary.retire", boundary, effective_on: boundary.effective_on.iso8601)
        boundary
      end
    end

    private

    def with_locks
      Current.prevent_view_as_side_effects!
      TimekeepingTimeAuthorityBoundary.transaction do
        ActiveRecord::Base.uncached do
          organization = OrganizationLock.acquire!(@organization.id, mode: WorkHourImport::ORGANIZATION_LOCK)
          company = @settings.reload.effective_practice_company
          raise Error.new("no_practice_company", "Choose the client that runs Cornerstone's own staff payroll first.") unless company

          locked = Company.lock("FOR SHARE").find(company.id)
          raise Error.new("no_practice_company", "Choose the client that runs Cornerstone's own staff payroll first.") unless
            locked.organization_id == organization.id && locked.active?

          ModuleSwitch.with_open!(locked, SWITCH_KEY) { yield locked }
        end
      end
    rescue ModuleSwitch::Off
      raise Error.new("phone_clock_off", "Turn on the Phone clock for #{@settings.effective_practice_company&.name || 'the practice company'} first.")
    end

    def subject_attributes!(company, subject_kind, tax_user_id, user_id)
      case subject_kind
      when "company"
        { subject_kind: "company", tax_user_id: nil, user_id: nil }
      when "tax_user"
        id = positive_id(tax_user_id)
        raise Error.new("invalid_subject", "Choose a Tax user.") unless id

        { subject_kind: "tax_user", tax_user_id: id, user_id: nil }
      else
        id = positive_id(user_id)
        unless id && TimekeepingTimeOnlyGrant.exists?(company_id: company.id, user_id: id)
          raise Error.new("invalid_subject", "Choose someone the firm has allowed to record time only.")
        end

        { subject_kind: "time_only_user", tax_user_id: nil, user_id: id }
      end
    end

    def retire_row!(boundary, reason)
      boundary.update!(status: "retired", retired_by_user: @actor, retired_at: Time.current,
        retire_reason: reason.truncate(TimekeepingTimeAuthorityBoundary::MAX_REASON))
    end

    def audit!(company, action, boundary, **metadata)
      AuditLog.record!(
        user: @actor, organization_id: company.organization_id, company_id: company.id, action: action,
        record_type: boundary.class.name, record_id: boundary.id, event_category: "configuration",
        metadata: { subject_kind: boundary.subject_kind, tax_user_id: boundary.tax_user_id, user_id: boundary.user_id,
                    reason: boundary.status == "retired" ? boundary.retire_reason : boundary.reason }.merge(metadata)
      )
    end

    def parse_date!(value)
      date = value.is_a?(Date) ? value : Date.iso8601(value.to_s)
      today = PayrollBusinessClock.today
      unless date.between?(EARLIEST, today + MAX_FUTURE_DAYS)
        raise Error.new("invalid_date", "Choose a date between #{EARLIEST.year} and a year from today.")
      end

      date
    rescue Date::Error
      raise Error.new("invalid_date", "Choose a date like 2026-12-16.")
    end

    def reason_text!(value)
      text = value.is_a?(String) ? value.strip : ""
      raise Error.new("reason_required", "Say why, in up to 500 characters.") unless text.length.between?(1, TimekeepingTimeAuthorityBoundary::MAX_REASON)

      text
    end

    def positive_id(value)
      text = value.to_s
      text.match?(/\A[1-9]\d{0,17}\z/) ? text.to_i : nil
    end
  end
end
