# frozen_string_literal: true

module Timekeeping
  # The Roles & access guide (#874): what each person who touches a company's
  # time can and cannot see or do, the company's self-review rule, and the
  # viewer's own effective role. Plain data, so the staff and supervisor
  # pages render the same wording the server enforces.
  module RolesAccessGuide
    # Self-review is never allowed today. ShiftReview refuses a reviewer's own
    # shift by identity (EmployeeAccountLink), so no view switch changes it.
    SELF_REVIEW_RULE = {
      key: "another_reviewer_required",
      label: "Another reviewer required",
      description: "No one can approve, deny or correct their own shifts, or decide their own leave requests. " \
        "A different authorized reviewer must act, and switching to the employee view does not change this."
    }.freeze

    BATCH_REVIEW_ITEM = "Review shifts for the people whose time they approve: approve, deny, ask for a correction, " \
      "bulk approve and undo approval batches, or correct the times"
    BULK_REVIEW_ITEM = "Review shifts for the people whose time they approve: approve, deny, ask for a correction, bulk approve, or correct the times"

    ROLES = [
      {
        key: "employee",
        name: "Employee",
        scope: "Their own records at this company",
        can: [
          "Clock in and out on their phone or the site kiosk",
          "Change their own time clock PIN in the employee app",
          "See their own shifts, schedule, pay statements and tax forms in the employee app",
          "Ask for time off, cancel a request while it waits for review, and see each decision and its reason",
          "Email one of their own pay stubs to their own verified email, or ask for one at the site kiosk"
        ],
        cannot: [
          "See anyone else's time, pay or personal details",
          "Approve, deny or correct their own shifts, or decide their own leave requests"
        ]
      },
      {
        key: "time_supervisor",
        name: "Time supervisor",
        scope: "The people whose time they approve, at assigned companies",
        can: [
          BATCH_REVIEW_ITEM,
          "See hours and break details for those shifts",
          "Clock out someone whose time they approve, if they forgot, at the time they stopped and with a reason",
          "Approve or decline leave requests from those people, undo their own decision " \
            "within 15 minutes, or change a decision with a reason",
          "See the company's site location rules for phone clock-ins, and the location result on each shift they review",
          "Download team hours (PDF and CSV, with no pay data) and see shift activity for those people",
          "Unlock a team member's time clock number, or give them a new time clock PIN",
          "Send a current team member a link to their own pay stub, only to the email on that person's record, " \
            "and close their pay stub requests from the kiosk with a reason",
          "Open their own employee view with the same sign-in, if they also work here"
        ],
        cannot: [
          "See coworkers' pay rates, wages, pay statements, Social Security numbers, bank or tax details",
          "Open payroll registers or pay reports, or export pay data",
          "See the company's payroll record activity history, or any download but their own",
          "Approve, calculate, commit or void payroll",
          "Change company settings, users, plans, module switches, site location rules or tax filings",
          "Hire, invite, issue kiosk access to, separate or rehire workers, or see a worker's separation preview",
          "Rehearse or record a worker's final pay, delivery evidence or disputed wages, or see any final pay figure",
          "Open any other company",
          "Change the weekly schedule or clear scheduled shifts",
          "Approve, deny or correct their own shifts, or decide their own leave requests (another authorized reviewer handles those)",
          "See or reset anyone's time clock PIN when they don't approve that person's time, or reset their own here",
          "See the pay stub, its amounts or the link they send, choose or change where it goes, " \
            "or send pay stubs to anyone whose time they don't approve, or to themselves"
        ]
      },
      {
        key: "client_administrator",
        name: "Client administrator",
        scope: "Their own company in the client portal",
        can: [
          "Review the payroll the firm prepares, pay statements and employee records for their company",
          "Send documents, messages and employee change requests to the firm"
        ],
        cannot: [
          "Open other companies or the firm's workspace",
          "Change the firm's plans, billing, module switches or tax filings",
          "Review team shifts, unless the firm also gives them a separate time supervisor login"
        ]
      },
      {
        key: "firm_payroll_staff",
        name: "Firm payroll staff",
        scope: "Companies the firm assigns them",
        can: [
          "Run payroll and manage employee records for assigned companies",
          "Review shifts for the people whose time they approve",
          "Download hours exports and see timekeeping activity history for the whole company, including shifts nobody is set to approve",
          "Decide leave requests for any worker at companies they configure, and build the weekly schedule " \
            "where they administer the company"
        ],
        cannot: [
          "Open companies they are not assigned to",
          "Manage firm users, plans or organization switches",
          "Approve, deny or correct their own shifts, or decide their own leave requests"
        ]
      },
      {
        key: "firm_administrator",
        name: "Firm administrator",
        scope: "Every company in the firm",
        can: [
          "Everything firm payroll staff can do, in every company",
          "Invite time supervisors and choose whose time each reviewer approves",
          "Manage firm users, plans and switches"
        ],
        cannot: [
          "Approve, deny or correct their own shifts, or decide their own leave requests"
        ]
      }
    ].freeze

    # The guide describes leave requests (#878) for a demo, and for a real
    # company only where they are available (Timekeeping::LeaveRequests), so a
    # real company with just the phone clock open never sees them.
    LEAVE_ONLY_ITEM = /\A(?:Ask for time off|Approve or decline leave requests)/
    LEAVE_CLAUSE = ", or decide their own leave requests"
    LEAVE_AND_SCHEDULE_ITEM = "Decide leave requests for any worker at companies they configure, and build the weekly schedule " \
      "where they administer the company"

    module_function

    def payload(company:, viewer:)
      leave = company.demo? || Timekeeping::LeaveRequests.available?(company)
      roles = leave ? ROLES : ROLES.map { |role| without_leave_role(role) }
      # Undoing an approval batch exists only where review batches do (p3.09); elsewhere bulk approval is plain.
      roles = roles.map { |role| without_batch_wording(role) } unless Timekeeping::ClockRules.opted_in?(company)
      {
        company: { id: company.id, name: company.name },
        self_review: leave ? SELF_REVIEW_RULE : without_leave_rule(SELF_REVIEW_RULE),
        roles: roles,
        viewer: viewer_payload(company: company, viewer: viewer)
      }
    end

    def without_batch_wording(role)
      role.merge(can: role.fetch(:can).map { |item| item == BATCH_REVIEW_ITEM ? BULK_REVIEW_ITEM : item })
    end

    def without_leave_rule(rule)
      rule.merge(description: rule.fetch(:description).sub(LEAVE_CLAUSE, ""))
    end

    def without_leave_role(role)
      role.merge(
        can: role.fetch(:can).filter_map { |item| without_leave_item(item) },
        cannot: role.fetch(:cannot).filter_map { |item| without_leave_item(item) }
      )
    end

    def without_leave_item(item)
      return if item.match?(LEAVE_ONLY_ITEM)
      return "Build the weekly schedule where they administer the company" if item == LEAVE_AND_SCHEDULE_ITEM

      item.sub(LEAVE_CLAUSE, "")
    end

    def viewer_role_key(viewer)
      if viewer.time_supervisor? then "time_supervisor"
      elsif viewer.organization_admin? then "firm_administrator"
      elsif viewer.manager? || viewer.accountant? then "firm_payroll_staff"
      elsif viewer.client? then "client_administrator"
      else "employee"
      end
    end

    def viewer_payload(company:, viewer:)
      group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: viewer)
      {
        role: viewer_role_key(viewer),
        review_groups: TimekeepingReviewGroup.where(company_id: company.id, id: group_ids).ordered
          .map { |group| { id: group.id, name: group.name } },
        employee_view_available: EmployeeAccountLink.portal_enabled_for?(company) &&
          EmployeeAccountLink.portal_eligible.exists?(company_id: company.id, user_id: viewer.id)
      }
    end
  end
end
