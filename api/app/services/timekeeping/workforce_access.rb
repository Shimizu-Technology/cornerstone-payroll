# frozen_string_literal: true

module Timekeeping
  # Who may read workforce hours exports and activity history (#883), and
  # which review groups that covers. Reading passes
  # ShiftReview.can_review_company? (read fresh on every call).
  #
  # Staff (firm admin, manager, or a delegated accountant with company
  # access) and authorized client managers read every review group plus shifts that have
  # no review group, so payroll hours are never silently undercounted. They
  # need no reviewer assignment to do so. A company-scoped time supervisor
  # stays strictly inside the review groups it is assigned to and never sees
  # shifts without a group. A requested review group narrows either one, and
  # a supervisor can only request one of its own.
  module WorkforceAccess
    Scope = Data.define(:company, :actor, :audience, :available_groups, :group_ids, :include_unassigned) do
      def supervisor?
        audience == :supervisor
      end

      # Every group the actor may pick from (the filter's options).
      def available_group_ids
        available_groups.map(&:id)
      end

      # The groups this request covers: the requested one, or all available.
      def review_groups
        available_groups.select { |group| group_ids.include?(group.id) }
      end

      # True when no single review group was requested.
      def unfiltered?
        group_ids.sort == available_group_ids.sort
      end
    end

    module_function

    def resolve!(company:, actor:, controller_path:, audience: nil, review_group_id: nil, action_name: "index")
      raise ModuleSwitch::Off, PhoneClock::SWITCH_KEY unless company && ModuleSwitch.on?(company, PhoneClock::SWITCH_KEY)

      audience = :supervisor if actor&.time_supervisor? && audience != :client
      audience ||= :staff
      unless ShiftReview.can_review_company?(
        audience: audience,
        user: actor, company: company, request_method: "GET", action_name: action_name, controller_path: controller_path
      )
        raise ShiftReview::ForbiddenError.new(
          "review_unauthorized",
          "You are not authorized to read timekeeping hours or activity for this company."
        )
      end

      supervisor = audience == :supervisor
      if supervisor
        assigned_ids = ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
        if assigned_ids.empty?
          raise ShiftReview::ForbiddenError.new(
            "reviewer_scope_required",
            "You are not assigned to any timekeeping review group for this company."
          )
        end
        groups = TimekeepingReviewGroup.catalog.where(company_id: company.id, id: assigned_ids).ordered.to_a
      else
        groups = TimekeepingReviewGroup.catalog.where(company_id: company.id).ordered.to_a
      end

      requested = parse_optional_id(review_group_id, code: "invalid_review_group", message: "Invalid review group ID.")
      if requested && groups.none? { |group| group.id == requested }
        message = supervisor ? "You are not assigned to the requested review group." : "That review group does not belong to this company."
        raise ShiftReview::ForbiddenError.new("review_group_unauthorized", message)
      end

      Scope.new(
        company: company,
        actor: actor,
        audience: audience,
        available_groups: groups,
        group_ids: requested ? [ requested ] : groups.map(&:id),
        include_unassigned: !supervisor && requested.nil?
      )
    end

    def parse_optional_id(raw, code:, message:)
      return nil if raw.nil? || raw.to_s.strip.empty?
      raise ShiftReview::ValidationError.new(code, message) unless raw.to_s.strip.match?(/\A[1-9]\d{0,18}\z/)

      raw.to_s.strip.to_i
    end

    def parse_date(raw, field:)
      value = raw.to_s.strip
      unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise ShiftReview::ValidationError.new("invalid_#{field}", "Supply #{field} as YYYY-MM-DD.")
      end

      Date.iso8601(value)
    rescue Date::Error
      raise ShiftReview::ValidationError.new("invalid_#{field}", "Supply #{field} as YYYY-MM-DD.")
    end

    def parse_range!(from_raw, to_raw, max_days:)
      from_date = parse_date(from_raw, field: "from_date")
      to_date = parse_date(to_raw, field: "to_date")
      raise ShiftReview::ValidationError.new("invalid_date_range", "The end date must be on or after the start date.") if to_date < from_date
      if (to_date - from_date).to_i + 1 > max_days
        raise ShiftReview::ValidationError.new("date_range_too_long", "Choose #{max_days} days or fewer.")
      end

      [ from_date, to_date ]
    end

    # Spreadsheet formula neutralization for CSV text cells, including a
    # formula hidden behind leading whitespace, zero-width, control or
    # full-width sign characters. Numbers are written by callers as numbers.
    CSV_FORMULA = /\A[\p{Space}\p{Cntrl}\p{Cf} ​-‍⁠﻿]*[=+\-@\t\r＝＋－＠−]/

    def csv_text(value)
      text = value.to_s
      text.match?(CSV_FORMULA) ? "'#{text}" : text
    end
  end
end
