# frozen_string_literal: true

module PayrollReview
  # The one answer to "where does a staff-approved payroll stand with the
  # client?". The firm run board (and the Inbox built on it), the client
  # dashboard, the staff Client overview and the approval reminder all read
  # it, so they never disagree. Returns [stage, next_owner]:
  #
  #   ready_to_commit / cornerstone    no client approval needed, or the client approved
  #   awaiting_approval / approver     shared with the client and waiting on their answer
  #   awaiting_approval / cornerstone  approval needed but not shared with the client yet
  #   changes_requested / cornerstone  the client asked for a change that is still open
  #
  # Only for approved runs: before staff approval there is nothing for the
  # client to decide. package is the run's current review revision
  # (current_package), or nil.
  module ClientDecisionStage
    WAITING_ON_CLIENT = %w[awaiting_approval approver].freeze

    def self.call(pay_period, package, company: pay_period.company)
      approval_required = pay_period.client_approval_retained? || company.client_payroll_approval_required?
      return %w[ready_to_commit cornerstone] unless approval_required

      published = package if package&.published_at
      return %w[awaiting_approval cornerstone] unless published
      return %w[changes_requested cornerstone] if published.change_request_open?
      return %w[ready_to_commit cornerstone] if published.approved?

      WAITING_ON_CLIENT
    end

    # The newest review revision that is not retired, as the board loads it.
    def self.current_package(pay_period)
      pay_period.payroll_review_packages.summary.current.order(revision: :desc).first
    end

    # Approved by staff, shared with the client, and waiting on their answer.
    def self.waiting_on_client?(pay_period, package = current_package(pay_period), company: pay_period.company)
      pay_period.approved? && call(pay_period, package, company: company) == WAITING_ON_CLIENT
    end
  end
end
