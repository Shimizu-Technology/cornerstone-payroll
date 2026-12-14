# frozen_string_literal: true

module FulfillmentSteps
  # One run's close-out progress across its applicable core fulfillment
  # steps and its custom checklist items ("3 of 5"). Not-applicable and
  # cancelled steps, and cancelled items, are left out of the count. Works on
  # loaded records so the run board can compute it for many runs at once.
  module Progress
    module_function

    def call(steps, items)
      applicable_steps = steps.select(&:applicable?)
      applicable_items = items.reject(&:cancelled?)
      applicable = applicable_steps.size + applicable_items.size
      done = applicable_steps.count { |step| step.status == "done" } + applicable_items.count(&:completed?)
      open_steps = steps.select(&:open?)
      open_items = applicable_items.select(&:pending?)
      {
        done: done,
        applicable: applicable,
        label: "#{done} of #{applicable}",
        complete: open_steps.empty? && open_items.empty?,
        open_step_count: open_steps.size,
        open_item_count: open_items.size
      }
    end
  end
end
