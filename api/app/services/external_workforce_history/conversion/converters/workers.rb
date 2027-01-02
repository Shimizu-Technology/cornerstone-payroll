# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # An AIRE worker (users) with their user_time_categories and
      # user_approval_groups. The worker's mapped Payroll employee gets a clock
      # subject and, when AIRE names an approval group or categories, one new
      # native assignment (review group, the converted site, categories).
      #
      # Roles never grant anything: AIRE manager, admin and owner roles are
      # kept as facts and as reviewer candidates. No reviewer row, staff
      # privilege or sign-in is created, bound or changed here, and an
      # existing native assignment is never overwritten.
      class Workers < Base
        PAYROLL_ROLE_FOR = {
          "employee" => nil, "manager" => "time_supervisor", "admin" => "firm_admin_review", "owner" => "firm_admin_review"
        }.freeze

        # Category assignments and approval groups that waited (on a category in
        # conflict, say) are added to the worker's existing records on a retry.
        def self.retryable_child_types = %w[worker_time_category worker_approval_group]

        def call(record, children_by_type)
          row = data(record)
          worker = ctx.worker!(record.source_id)
          role = row["role"].to_s
          group_name = Parsing.text(row["approval_group"], 120)
          group = group_name && find_or_create_group(group_name)
          category_children = children_by_type["worker_time_category"] || []
          group_children = children_by_type["worker_approval_group"] || []

          categories = {}
          category_outcomes = category_children.map do |child|
            category_outcome(child, categories)
          end
          group_outcomes = group_children.map { |child| group_outcome(child, role) }

          assignment = nil
          if group || categories.any?
            existing = TimekeepingWorkerAssignment.active.find_by(company_id: ctx.company.id, clock_subject_id: worker.subject.id)
            if existing
              raise Unmatched.new("native_assignment_exists", "#{worker.employee.full_name} already has an active schedule and work-choice assignment. Merge the AIRE categories and review group by hand, then run the conversion again.")
            end

            assignment = create_assignment!(worker, group, categories.values.map(&:first).uniq)
          end

          children = merge_outcomes(category_children, category_outcomes, assignment) + group_outcomes
          facts = {
            "aire_role" => role, "suggested_payroll_role" => PAYROLL_ROLE_FOR[role], "privilege_granted" => false,
            "login_link_status" => worker.mapping.login_link_status, "approval_group" => group_name,
            "review_group_id" => group&.id, "assignment_id" => assignment&.id, "flexible_hours" => assignment&.flexible_hours
          }
          result(worker.subject, facts, children)
        end

        # The worker already converted: only the children that did not convert are
        # attempted again, against the assignment the first attempt made (or a new
        # one when it made none). The worker's subject and assignment are never recreated.
        def retry_children(record, parent_item, todo, children_by_type)
          worker = ctx.worker!(record.source_id)
          role = data(record)["role"].to_s
          assignment = parent_item.facts["assignment_id"] &&
            TimekeepingWorkerAssignment.find_by(id: parent_item.facts["assignment_id"], company_id: ctx.company.id)
          seen = converted_category_ids(children_by_type["worker_time_category"] || [], assignment)
          todo.map do |child|
            if child.record_type == "worker_approval_group"
              group_outcome(child, role)
            else
              outcome = category_outcome(child, seen)
              next outcome if outcome.is_a?(Child)

              _record, category = outcome
              assignment ||= create_retry_assignment(worker, parent_item)
              unless assignment
                next child_unmatched(child, "native_assignment_exists", "#{worker.employee.full_name} already has an active schedule and work-choice assignment. Add the AIRE category by hand, then run the conversion again.")
              end

              join = TimekeepingWorkerAssignmentCategory.create!(company_id: ctx.company.id, worker_assignment: assignment, work_category: category)
              child_ok(child, join, { "work_category_id" => category.id, "assignment_id" => assignment.id })
            end
          end
        end

        private

        def converted_category_ids(category_children, assignment)
          ids = assignment ? assignment.assignment_categories.pluck(:work_category_id) : []
          category_children.each do |child|
            target = ctx.items[child.id]&.then { |item| item.done? ? item.target : nil }
            ids << (target.is_a?(TimekeepingWorkerAssignmentCategory) ? target.work_category_id : target&.id)
          end
          ids.compact.uniq.index_with(true)
        end

        # A worker whose categories all waited has no assignment yet; make it now unless
        # the worker has since been given one natively (never overwritten).
        def create_retry_assignment(worker, parent_item)
          return if TimekeepingWorkerAssignment.active.exists?(company_id: ctx.company.id, clock_subject_id: worker.subject.id)

          group = TimekeepingReviewGroup.find_by(id: parent_item.facts["review_group_id"], company_id: ctx.company.id)
          assignment = create_assignment!(worker, group, [])
          parent_item.update!(facts: parent_item.facts.merge("assignment_id" => assignment.id, "flexible_hours" => assignment.flexible_hours))
          assignment
        end

        def find_or_create_group(name)
          existing = TimekeepingReviewGroup.where(company_id: ctx.company.id, status: "active").where("lower(btrim(name)) = ?", name.downcase).first
          return existing if existing

          TimekeepingReviewGroup.create!(company_id: ctx.company.id, name: name, status: "active", created_by_user_id: ctx.actor.id)
        end

        # Returns [record, category] for a usable row, or a Child for an unmatched one.
        def category_outcome(child, seen)
          row = data(child)
          item = ctx.converted("time_category", row["time_category_id"])
          category = item&.target
          unless category
            return child_unmatched(child, "category_unmatched", "AIRE category #{row['time_category_id']} did not convert, so it cannot be assigned. Resolve the category first.", owner: "operator")
          end
          if seen.key?(category.id)
            return child_unmatched(child, "duplicate_category_assignment", "This worker already has AIRE category #{row['time_category_id']} assigned.", owner: "source_data")
          end

          seen[category.id] = [ category, child ]
          [ child, category ]
        end

        def merge_outcomes(children, outcomes, assignment)
          children.zip(outcomes).map do |child, outcome|
            next outcome if outcome.is_a?(Child)

            _record, category = outcome
            join = assignment && TimekeepingWorkerAssignmentCategory.find_by!(company_id: ctx.company.id, worker_assignment_id: assignment.id, work_category_id: category.id)
            child_ok(child, join || category, { "work_category_id" => category.id, "assignment_id" => assignment&.id })
          end
        end

        # user_approval_groups name groups a person reviews. They are recorded
        # as reviewer candidates; granting review access stays an operator step.
        def group_outcome(child, role)
          name = Parsing.text(data(child)["approval_group"], 120)
          return child_unmatched(child, "approval_group_missing", "This approval group row has no name.", owner: "source_data") unless name

          group = find_or_create_group(name)
          child_ok(child, group, { "approval_group" => name, "aire_role" => role, "reviewer_access_granted" => false })
        end

        def create_assignment!(worker, group, categories)
          version = TimekeepingWorkerAssignment.where(company_id: ctx.company.id, clock_subject_id: worker.subject.id).maximum(:version).to_i + 1
          assignment = TimekeepingWorkerAssignment.create!(
            company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, review_group: group, status: "active",
            version: version, assigned_by_user_id: ctx.actor.id, assigned_at: ctx.now,
            flexible_hours: flexible_hours?(worker)
          )
          site = converted_site
          if site
            TimekeepingWorkerAssignmentSite.create!(company_id: ctx.company.id, worker_assignment: assignment, site: site, is_primary: true)
          end
          categories.each do |category|
            TimekeepingWorkerAssignmentCategory.create!(company_id: ctx.company.id, worker_assignment: assignment, work_category: category)
          end
          assignment
        end

        # AIRE has no such setting. With no schedule to hold a worker to, their
        # ordinary shifts shouldn't each wait for review (FlexibleHoursDefault).
        def flexible_hours?(worker)
          Timekeeping::FlexibleHoursDefault.schedules_optional?(ctx.company) && !scheduled?(worker)
        end

        # On the schedule lately or ahead, in AIRE or already in Payroll.
        def scheduled?(worker)
          since = PayrollBusinessClock.date_for(ctx.now) - Timekeeping::FlexibleHoursDefault::RECENT_DAYS
          ctx.scheduled_since?(worker.mapping.source_worker_id, since) ||
            TimekeepingScheduledShift.scheduled.where(company_id: ctx.company.id, clock_subject_id: worker.subject.id, work_date: since..).exists?
        end

        def converted_site
          ExternalWorkforceConversionItem.where(company_id: ctx.company.id, source_system: ctx.snapshot.source_system,
            record_type: "setting", target_type: "TimekeepingSite", disposition: ExternalWorkforceConversionItem::DONE_DISPOSITIONS)
            .order(:id).first&.target
        end
      end
    end
  end
end
