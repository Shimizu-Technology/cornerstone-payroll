# frozen_string_literal: true

module Timekeeping
  module Cutover
    # Facts about a worker's statements that the dark statement verifiers
    # read the same way (p4.02 continuity, p5.03 retirement): every page of a
    # worker's list, each statement's pay date, and whether its rows belong to
    # the company and worker it was listed for. Reads only.
    module StatementReads
      MAX_PAGES = WorkerStatements::SENDABLE_MAX_PAGES

      module_function

      # Every statement on up to MAX_PAGES pages, and whether more pages were
      # left unread.
      def list(statements)
        listed = []
        page_number = 1
        while page_number && page_number <= MAX_PAGES
          page = statements.page(page: page_number)
          listed.concat(page.statements)
          page_number = page.next_page
        end
        [ listed, page_number.present? ]
      end

      def pay_date(statement)
        if statement.kind == :payroll
          item = statement.document.payroll_item
          item.check_date || item.pay_period.pay_date
        else
          statement.check.pay_date
        end
      end

      # Every row behind a statement belongs to this company, and its pay
      # belongs to this worker (as EmployeeStatements itself scopes it).
      def in_scope?(statement, company_id, employee_id)
        if statement.kind == :payroll
          item = statement.document.payroll_item
          statement.document.company_id == company_id && item.company_id == company_id && item.employee_id == employee_id
        else
          check = statement.check
          (!check.respond_to?(:company_id) || check.company_id == company_id) &&
            (!check.respond_to?(:employee_id) || check.employee_id == employee_id)
        end
      end
    end
  end
end
