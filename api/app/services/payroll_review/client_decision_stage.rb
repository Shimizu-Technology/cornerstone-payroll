# frozen_string_literal: true

module PayrollReview
  # The one answer to "where does a staff-approved payroll stand with the
  # client?". The firm run board (and the Inbox built on it), the client
  # dashboard, the staff Client overview and the approval reminder all read
  # it, so they never disagree. Returns [stage, next_owner]:
  #
  #   ready_to_commit / cornerstone    no client approval needed, or the client approved
  #   awaiting_approval / approver     shared with the client and waiting on their answer
  #   awaiting_approval / cornerstone  approval needed, but staff must act first: not shared
  #                                    yet, or shared and the client's approval would be
  #                                    refused (staff_step says why)
  #   changes_requested / cornerstone  the client asked for a change that is still open
  #
  # Only for approved runs: before staff approval there is nothing for the
  # client to decide. package is the run's current review revision
  # (current_package), or nil.
  module ClientDecisionStage
    WAITING_ON_CLIENT = %w[awaiting_approval approver].freeze
    STAFF_FIRST = %w[awaiting_approval cornerstone].freeze

    def self.call(pay_period, package, company: pay_period.company)
      approval_required = pay_period.client_approval_retained? || company.client_payroll_approval_required?
      return %w[ready_to_commit cornerstone] unless approval_required

      published = package if package&.published_at
      return STAFF_FIRST unless published
      return %w[changes_requested cornerstone] if published.change_request_open?
      return %w[ready_to_commit cornerstone] if published.approved?
      return STAFF_FIRST if staff_step(pay_period, published, company: company)

      WAITING_ON_CLIENT
    end

    # Why the client's approval of the shared payroll would be refused now,
    # read the way the approval endpoint checks it (RevisionService#approve!),
    # or nil when the client can approve:
    #   :payroll_changed  the payroll no longer matches what was shared
    #   :time_changed     employee time changed after staff approved
    #   :details_unavailable  a pay line's details can't be shown to the client
    #                     (the client pay run endpoint refuses the approval)
    #   :portal_off       the client portal is off for this company
    # Who is approving (a manager, not a viewer, not the preparer) is not a
    # reason here: that depends on the person, not the payroll.
    def self.staff_step(pay_period, package, company: pay_period.company)
      return unless package&.published_at && package.pending? && !package.change_request_open?

      begin
        RevisionService.new(pay_period: pay_period).verify_current_checksum!(package)
      rescue RevisionService::Error
        return :payroll_changed
      end
      return :time_changed if PayrollSourceFreshness.new(pay_period).client_approval_problem
      return :details_unavailable if pay_line_details_unavailable?(pay_period)
      return :portal_off unless PlatformEntitlements.for_company(company).permits?(PlatformEntitlements::CLIENT_PORTAL_MODULE)

      nil
    end

    # True when the client pay run page can't show a pay line's details, so
    # its approval is refused (Client::PayPeriodsController#pay_item_summary
    # reads the same entries, one pay line at a time).
    def self.pay_line_details_unavailable?(pay_period)
      report = QuickbooksPayrollReportData.new(pay_period)
      pay_period.payroll_items.reportable.includes(:employee, :payroll_item_earnings, { payroll_item_field_entries: :payroll_field_definition },
        { payroll_item_deductions: :deduction_type }).select(&:payroll_included?).each do |item|
        report.deduction_contribution_entries_for_item(item)
        report.other_pay_lines_for(item)
      end
      false
    rescue PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError
      true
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
