# frozen_string_literal: true

# Approver reminders two days, one day and four hours before a native timekeeping cutoff
# (p3.06, #879). Safe to run as often as the schedule likes: each reminder is
# claimed once per recipient, so retries and overlapping runs send nothing new.
class SendTimekeepingCutoffRemindersJob < ApplicationJob
  queue_as :default

  def perform
    Timekeeping::CutoffApprovalReminders.call_due
  end
end
