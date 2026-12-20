# frozen_string_literal: true

module Timekeeping
  # Two-sided dated period ownership fence (p3.16, #889). A company with a
  # fence row has a native_effective_on date: pay periods ending before it stay
  # with the legacy external time source, periods starting on or after it
  # belong to native Payroll timekeeping, and a period spanning the date is
  # refused everywhere (fail closed).
  #
  # A company with no fence row is untouched: every guard below returns
  # without looking at anything else.
  #
  # State machine (see docs/TIMEKEEPING_PERIOD_OWNERSHIP_FENCE.md):
  #   legacy_only -> activating_native -> native_active
  #   activating_native / native_active -> rolling_back_to_legacy -> legacy_only
  # Native writes open only for native dates and only in native_active (a
  # rollback lets native shifts close). External writes for native and
  # boundary periods stay closed in every state but legacy_only, and legacy
  # dates belong to the external writer in every state, so a handshake that
  # stops halfway (even with no native punches observed) never leaves both
  # writers open on the same date.
  #
  # Writers take the fence row FOR SHARE inside their own transaction and the
  # transitions take it FOR UPDATE, so a transition waits for in-flight writes
  # and a write that starts afterwards sees the new state.
  module PeriodOwnershipFence
    CONTRACT_VERSION = 1
    NATIVE_OWNED_CODE = "period_owned_by_native_timekeeping"
    BLOCKED_CODE = "period_ownership_fence_blocked"
    OWNERSHIPS = %i[unconfigured legacy native boundary_overlap].freeze

    # Stable, safe-to-show failure of an admin handshake step.
    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_content, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    # An external calendar, import, finalizer or batch tried to claim a period
    # that native Payroll timekeeping owns (or that spans the boundary).
    class PeriodOwnedByNative < StandardError
      attr_reader :code, :status, :details

      def initialize(message, details: {})
        @code = NATIVE_OWNED_CODE
        @status = :conflict
        @details = details
        super(message)
      end
    end

    # Why a native clock write is closed right now.
    Block = Data.define(:code, :message, :state, :activation_generation, :native_effective_on) do
      def details
        { state: state, activation_generation: activation_generation, native_effective_on: native_effective_on.iso8601 }
      end
    end

    module_function

    # Environment switch for real companies, named and read exactly as
    # aire-services reads its side. Unset or anything but "true" keeps every
    # real company dark (404); only an approved cutover or an isolated
    # rehearsal sets it.
    REAL_COMPANY_ENV_KEY = "PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED"

    # Dark gate for the admin handshake: an open company (dark_open_company?)
    # with the phone clock and cutoff controls on. Guards do not use it: an
    # existing fence keeps fencing even if a switch is later turned off.
    def enabled?(company)
      dark_open_company?(company) && Timekeeping::Cutoff.controls_enabled?(company)
    end

    # The one way past ModuleSwitch's single-clock rule: a company whose
    # active external source keeps Phone clock off may still begin an
    # activation (and read the fence), which binds the source and closes
    # every native date before Phone clock can turn on. Same dark gate.
    def armable?(company)
      dark_open_company?(company) && TimeTrackingSource.active.where(company_id: company.id).exists?
    end

    # An activation that was begun but never completed can be aborted (rolled
    # back) without Phone clock or cutoff controls: the fence is activating,
    # or rolling back from an activation that never reached native_active
    # (activated_at is only set on completion). Same dark gate.
    def abortable?(company)
      return false unless dark_open_company?(company)

      fence = fence_for(company)
      return false unless fence

      fence.state == "activating_native" || (fence.state == "rolling_back_to_legacy" && fence.activated_at.nil?)
    end

    # Whether request_id is the complete_rollback that aborted the company's
    # last activation (one that never reached native_active), so a retry after
    # a lost response can replay its release with Phone clock and cutoff
    # controls off. Only that exact recorded request, for the fence's current
    # generation, while it is still legacy_only; anything else stays off.
    def abort_replayable?(company, request_id:)
      return false unless dark_open_company?(company)

      fence = fence_for(company)
      return false unless fence && fence.state == "legacy_only" && fence.activated_at.nil?

      normalized = request_id.to_s.strip.downcase
      return false unless normalized.match?(Transitions::UUID_FORMAT)

      event = TimekeepingPeriodOwnershipFenceEvent.find_by(company_id: company.id, request_id: normalized,
        event_type: "rollback_completed", activation_generation: fence.activation_generation)
      event.present? && event.external_proof["aborted_activation"] == true
    end

    # A live demo company, or, only while REAL_COMPANY_ENV_KEY is "true", an
    # active real company running live payroll. Never a practice copy, and
    # never outside an active organization.
    def dark_open_company?(company)
      return false unless company.is_a?(Company) && !company.practice_copy? && company.organization&.active?

      if company.demo?
        company.payroll_environment == "live"
      else
        real_companies_enabled? && company.active? && company.operating?
      end
    end

    def real_companies_enabled?
      ENV[REAL_COMPANY_ENV_KEY].to_s.strip.casecmp?("true")
    end

    # External writers check ownership with the fence row FOR SHARE, which
    # locks nothing while a company has no fence yet. Taking Organization then
    # Company FOR SHARE first (the transitions' order) serializes them with
    # the Company FOR NO KEY UPDATE a first begin_activation holds, so a write
    # either commits before the first fence exists or waits and then sees it.
    # Must run inside the writer's transaction, before its other locks.
    def lock_company_for_external_write!(company_id)
      organization_id = Company.where(id: company_id).pick(:organization_id)
      OrganizationLock.acquire!(organization_id, mode: "FOR SHARE")
      Company.lock("FOR SHARE").find(company_id)
    end

    def company_id_of(company)
      company.respond_to?(:id) ? company.id : company
    end

    # The fence row, or nil. lock: "FOR SHARE" (writers) or "FOR UPDATE"
    # (transitions); only meaningful inside a transaction.
    def fence_for(company, lock: nil)
      scope = TimekeepingPeriodOwnershipFence.where(company_id: company_id_of(company))
      scope = scope.lock(lock) if lock
      scope.first
    end

    # :unconfigured, :legacy, :native or :boundary_overlap for a pay period
    # (period:) or one work date (work_date:). Dates decide ownership, never
    # the pay date or the state: the state decides which writers may act.
    def ownership_for(company:, period: nil, work_date: nil, fence: :load)
      raise ArgumentError, "Give a period or a work date" if period.nil? == work_date.nil?

      fence = fence_for(company) if fence == :load
      return :unconfigured unless fence

      effective_on = fence.native_effective_on
      if period
        return :legacy if period.end_date < effective_on
        return :native if period.start_date >= effective_on

        :boundary_overlap
      else
        work_date < effective_on ? :legacy : :native
      end
    end

    # The block a native clock write meets for these Guam work dates, or nil.
    # kind: :open (clock in, break start, recovery) or :close (clock out, break
    # end). A rollback drains open shifts: closes stay open for them.
    def native_block(company:, work_dates:, kind: :open)
      fence = fence_for(company, lock: "FOR SHARE")
      return unless fence

      Array(work_dates).each do |work_date|
        reason = native_block_reason(fence, work_date, kind)
        return build_block(fence, reason) if reason
      end
      nil
    end

    # The block a native write against a whole pay period meets (a cutoff
    # change, or projecting native hours into the period), or nil. The same
    # rules as native_block, decided by the period's ownership: once a fence
    # row exists a legacy (or boundary) period belongs to the external writer
    # in every state, native periods open only in native_active, and a
    # rollback lets native periods drain (kind: :close) and nothing else.
    def native_period_block(pay_period:, kind: :close)
      fence = fence_for(pay_period.company_id, lock: "FOR SHARE")
      return unless fence

      ownership = ownership_for(company: pay_period.company_id, period: pay_period, fence: fence)
      allowed = case fence.state
      when "native_active" then ownership == :native
      when "rolling_back_to_legacy" then ownership == :native && kind == :close
      else false
      end
      return if allowed

      build_block(fence, "Pay period #{pay_period.start_date.iso8601} to #{pay_period.end_date.iso8601} is not owned by native timekeeping right now.")
    end

    # The refusal an external writer meets for this pay period, or nil.
    # Legacy periods stay writable in every state: closing the last legacy
    # period, late legacy receipts, corrections and payment attestations.
    def external_block(pay_period:, lock: "FOR SHARE")
      fence = fence_for(pay_period.company_id, lock: lock)
      external_block_for_fence(fence: fence, pay_period: pay_period)
    end

    # Pure evaluation of external-write fencing against an explicit fence
    # instance (loaded or candidate target fence for readiness evaluation).
    def external_block_for_fence(fence:, pay_period:)
      return unless fence&.enforcing?
      return if ownership_for(company: pay_period.company_id, period: pay_period, fence: fence) == :legacy

      block_message(fence, pay_period)
    end

    def require_external_writable!(pay_period:)
      refusal = external_block(pay_period: pay_period)
      raise PeriodOwnedByNative.new(refusal.fetch(:message), details: refusal.fetch(:details)) if refusal
    end

    def block_message(fence, pay_period)
      ownership = ownership_for(company: fence.company_id, period: pay_period, fence: fence)
      message = if ownership == :boundary_overlap
        "This pay period spans the date native timekeeping takes over, so it cannot be changed from the external time source."
      else
        "Native Payroll timekeeping owns this pay period, so the external time source cannot claim it."
      end
      {
        message: message,
        details: {
          ownership: ownership.to_s, state: fence.state, activation_generation: fence.activation_generation,
          native_effective_on: fence.native_effective_on.iso8601, pay_period_id: pay_period.id
        }
      }
    end
    private_class_method :block_message

    # Dates before native_effective_on stay with the external writer in every
    # state once a fence row exists, so the native writer is refused them even
    # while it owns nothing yet. Native dates open only in native_active; a
    # rollback lets open shifts on them close.
    def native_block_reason(fence, work_date, kind)
      native_date = work_date >= fence.native_effective_on
      case fence.state
      when "legacy_only", "activating_native"
        native_date ? "The external time source still owns this date." : "This date belongs to the external time source."
      when "rolling_back_to_legacy"
        if !native_date
          "This date belongs to the external time source."
        elsif kind != :close
          "Native timekeeping is being handed back to the external time source."
        end
      when "native_active"
        "This date belongs to the external time source." unless native_date
      end
    end
    private_class_method :native_block_reason

    def build_block(fence, reason)
      Block.new(
        code: BLOCKED_CODE,
        message: "#{reason} Native clock writes for this date are closed until the ownership handoff is verified.",
        state: fence.state, activation_generation: fence.activation_generation,
        native_effective_on: fence.native_effective_on
      )
    end
    private_class_method :build_block
  end
end
