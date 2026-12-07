# frozen_string_literal: true

module Timekeeping
  # Who may read workforce hours exports and activity history (#883), and
  # which review groups that covers. The same rule as shift review: a staff
  # reviewer or a company-scoped time supervisor passes
  # ShiftReview.can_review_company? (read fresh on every call) and covers
  # only the review groups it is assigned to. A requested review group must
  # be one of them. Shifts with no review group are never covered.
  module WorkforceAccess
    Scope = Data.define(:company, :actor, :supervisor, :assigned_groups, :group_ids) do
      def supervisor?
        supervisor
      end

      def review_groups
        assigned_groups.select { |group| group_ids.include?(group.id) }
      end
    end

    module_function

    def resolve!(company:, actor:, controller_path:, review_group_id: nil, action_name: "index")
      raise ModuleSwitch::Off, PhoneClock::SWITCH_KEY unless company && ModuleSwitch.on?(company, PhoneClock::SWITCH_KEY)

      unless ShiftReview.can_review_company?(
        user: actor, company: company, request_method: "GET", action_name: action_name, controller_path: controller_path
      )
        raise ShiftReview::ForbiddenError.new(
          "review_unauthorized",
          "You are not authorized to read timekeeping hours or activity for this company."
        )
      end

      assigned_ids = ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
      if assigned_ids.empty?
        raise ShiftReview::ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end
      groups = TimekeepingReviewGroup.where(company_id: company.id, id: assigned_ids).ordered.to_a

      requested = parse_optional_id(review_group_id, code: "invalid_review_group", message: "Invalid review group ID.")
      if requested && groups.none? { |group| group.id == requested }
        raise ShiftReview::ForbiddenError.new("review_group_unauthorized", "You are not assigned to the requested review group.")
      end

      Scope.new(
        company: company,
        actor: actor,
        supervisor: actor.time_supervisor?,
        assigned_groups: groups,
        group_ids: requested ? [ requested ] : groups.map(&:id)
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
