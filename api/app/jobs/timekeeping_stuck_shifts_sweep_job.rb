# frozen_string_literal: true

# Closes shifts left open 12 hours without a clock-out into manager review
# (Timekeeping::StuckShifts). Companies with Phone clock off are never read
# past the system-scoped list, so nothing changes for them.
class TimekeepingStuckShiftsSweepJob < ApplicationJob
  # Scoped in Timekeeping::StuckShifts#sweep!: a system-scoped read picks the
  # companies, then each company's closes run under its own company scope.
  self.rls_mode = nil

  queue_as :default

  def perform
    Timekeeping::StuckShifts.new.sweep!
  end
end
