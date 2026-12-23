# frozen_string_literal: true

module Timekeeping
  # The company's answer to "did you do any work on your lunch?" when the
  # worker isn't asked (W-B, plan v2/v3). With meal_relief_question off (the
  # default), a lunch that meets its unpaid minimum and isn't a long break
  # counts as fully relieved by company policy; the worker can still report
  # working through it (WorkedDuringMeal) and the supervisor can mark it paid.
  #
  # Every capture path calls LongBreakRule.apply first with the worker's real
  # answer (nil when not asked), so a long-break review never records
  # worker_said_relieved: true that nobody said, and then resolves here:
  #   - an explicit answer (true or false) is always kept;
  #   - only an unpaid_meal, not long, at least its minimum (never under 30
  #     minutes), with no answer, takes the policy default;
  #   - a shorter meal stays unknown, so evaluate_compensation pays it.
  # evaluate_compensation and the database compensation check are unchanged.
  module MealReliefPolicy
    SOURCE = "company_policy"

    Resolution = Data.define(:fully_relieved, :source) do
      def policy_default?
        source == SOURCE
      end

      # The break's meal_relief_source column, set with the break's end
      # (the lifecycle trigger keeps start facts and metadata immutable).
      def attributes
        policy_default? ? { meal_relief_source: SOURCE } : {}
      end
    end

    module_function

    # rule is LongBreakRule.apply's result for the same break and end time.
    def resolve(policy:, break_type:, started_at:, ended_at:, requested_relief:, rule:, minimum_unpaid_meal_seconds:,
                allow_default: true)
      relieved = rule[:fully_relieved]
      if allow_default && applies?(policy: policy, break_type: break_type, started_at: started_at, ended_at: ended_at,
          requested_relief: requested_relief, long: rule[:long], minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds)
        return Resolution.new(fully_relieved: true, source: SOURCE)
      end

      Resolution.new(fully_relieved: relieved, source: nil)
    end

    def applies?(policy:, break_type:, started_at:, ended_at:, requested_relief:, long:, minimum_unpaid_meal_seconds:)
      return false if asks?(policy)
      return false unless break_type == "unpaid_meal" && requested_relief.nil? && !long

      minimum = [ minimum_unpaid_meal_seconds.to_i, TimekeepingBreak::QUALIFYING_UNPAID_MEAL_SECONDS ].max
      (ended_at.to_r - started_at.to_r) >= minimum
    end

    # Whether the company asks the after-lunch question (opt-in).
    def asks?(policy)
      policy.meal_relief_question == true
    end

    # LongBreakRule, then the policy default, then evaluate_compensation, in
    # that order. Returns [rule, resolution, comp].
    def evaluate(policy:, break_type:, started_at:, ended_at:, requested_relief:, worker_answer:, minimum_unpaid_meal_seconds:,
                 break_id: nil, allow_default: true)
      rule = LongBreakRule.apply(
        break_type: break_type, started_at: started_at, ended_at: ended_at, requested_relief: requested_relief,
        worker_answer: worker_answer, policy: policy, break_id: break_id
      )
      resolution = resolve(
        policy: policy, break_type: break_type, started_at: started_at, ended_at: ended_at, requested_relief: requested_relief,
        rule: rule, minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds, allow_default: allow_default
      )
      comp = TimekeepingBreak.evaluate_compensation(
        break_type: break_type, started_at: started_at, ended_at: ended_at, fully_relieved: resolution.fully_relieved,
        minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds
      )
      [ rule, resolution, comp ]
    end
  end
end
