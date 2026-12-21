# frozen_string_literal: true

module Timekeeping
  # What firm staff and company-scoped time supervisors see about the active
  # cutoff (p3.06, #879): the cutoff, the notice to acknowledge, how many
  # shifts in their scope (never their own) still need approval and, for
  # operators, the lock controls and recent changes. Client managers see what
  # changed and when; who and why only for their own team's changes
  # (ActorVisibility), and never record ids.
  module CutoffManagerView
    HISTORY_LIMIT = 5

    module_function

    def payload(company:, viewer:, now: Time.current, audience: :staff)
      resolved = Cutoff.active(company, now: now)
      can_manage = CutoffControl.can_manage?(user: viewer, company: company, audience: audience)
      return { enabled: true, can_manage: can_manage, cutoff: nil, notice: nil } unless resolved

      notice_stage = Cutoff.stage(resolved, now)
      {
        enabled: true,
        can_manage: can_manage,
        cutoff: cutoff_json(resolved, viewer: viewer, company: company, can_manage: can_manage, now: now, audience: audience),
        notice: Cutoff.notice_json(resolved, now: now, acknowledged: Cutoff.acknowledged?(resolved, notice_stage, user: viewer))
      }
    end

    def cutoff_json(resolved, viewer:, company:, can_manage:, now:, audience: :staff)
      zone = resolved.time_zone
      own_employee_ids = CutoffPendingApprovals.self_employee_ids(company_id: company.id, user_ids: [ viewer.id ])[viewer.id]
      counts = CutoffPendingApprovals.by_review_group(resolved.pay_period, exclude_employee_ids: own_employee_ids, now: now)
      # Client managers review every shift in their company.
      whole_company = can_manage || audience == :client
      scope_ids = whole_company ? nil : Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: viewer)
      json = {
        period: Cutoff.period_json(resolved.pay_period).merge(pay_date: resolved.pay_period.pay_date.iso8601),
        cutoff_at: Cutoff.format_time(resolved.cutoff_at, zone),
        policy_cutoff_at: Cutoff.format_time(resolved.policy_cutoff_at, zone),
        source: resolved.source,
        state: Cutoff.state(resolved, now),
        stage: Cutoff.stage(resolved, now),
        notice_version: resolved.notice_version,
        time_zone: zone,
        pending_approval_count: CutoffPendingApprovals.count_for(counts, review_group_ids: scope_ids),
        pending_approval_scope: whole_company ? "company" : "review_groups"
      }
      return json unless can_manage

      bounds = CutoffControl.bounds(resolved.pay_period, now: now)
      json.merge(
        window: bounds.transform_values { |time| Cutoff.format_time(time, zone) },
        history: history_json(resolved, zone, audience: audience)
      ).merge(CutoffControl.capabilities(resolved, now: now))
    end

    def history_json(resolved, zone, audience: :staff)
      return [] unless resolved.row

      events = resolved.row.events.newest_first.limit(HISTORY_LIMIT).includes(:actor_user)
      events = events.includes(:external_carry_record) if ActorVisibility.full_detail?(audience)
      events = events.to_a
      own_team = ActorVisibility.own_team_ids(resolved.pay_period.company_id, events.map(&:actor_user))
      events.map do |event|
        json = {
          action: event.action,
          cutoff_at: Cutoff.format_time(event.cutoff_at, zone),
          previous_cutoff_at: Cutoff.format_time(event.previous_cutoff_at, zone),
          created_at: Cutoff.format_time(event.created_at, zone),
          actor_kind: ActorVisibility.kind(event.actor_user_id, own_team)
        }
        unless ActorVisibility.full_detail?(audience)
          # Outside the firm: the firm's changes show only what changed and when; their own team's show who and why.
          json.merge!(reason: event.reason, actor_name: event.actor_name) if json[:actor_kind] == ActorVisibility::OWN_TEAM
          next json
        end

        json.merge!(id: event.id, reason: event.reason, actor_name: event.actor_name)
        # A change carried from the external workforce app says where it came from.
        json[:imported_from] = { system: event.external_carry_record.source_system, source_id: event.external_carry_record.source_id } if event.carried?
        json
      end
    end
  end
end
