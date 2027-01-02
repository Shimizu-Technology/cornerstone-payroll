# frozen_string_literal: true

module Timekeeping
  class Assignments
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    DEFAULT_EVIDENCE_PER_PAGE = 50
    MAX_EVIDENCE_PER_PAGE = 50
    MAX_EVIDENCE_PAGE = 10_000
    HISTORY_LIMIT = 20

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    class AuthorizationError < Error
      def initialize(code = "timekeeping_unavailable", message = "Timekeeping access is unavailable.")
        super(code, message, status: :not_found)
      end
    end

    class ForbiddenError < Error
      def initialize(code = "forbidden", message = "You are not authorized to perform this action.")
        super(code, message, status: :forbidden)
      end
    end

    class NotFoundError < Error
      def initialize(code = "not_found", message = "Record not found.")
        super(code, message, status: :not_found)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    ValidatedSelection = Data.define(:assignment, :site, :work_category, :schedule, :review_group)

    class << self
      # Validate a worker's site and work category selection inside the caller's
      # canonical locked clock transaction (after TimekeepingClockSubject FOR UPDATE).
      # Locks assignment and referenced catalog rows FOR SHARE so concurrent
      # reassignment or archival (FOR UPDATE) serializes cleanly.
      #
      # `at` is for recorded past work (a recovery or a staff-assisted entry):
      # the choice must come from the assignment in force when the work began,
      # so a later reassignment can't change the site, review group or the
      # category that prices it.
      def validate_selection!(company:, clock_subject:, site_id:, work_category_id:, expected_assignment_version: nil, at: nil)
        scope = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: clock_subject.id)
        scope = if at
          scope.where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", at, at)
            .order(version: :desc, assigned_at: :desc, id: :desc)
        else
          scope.active
        end
        assignment = scope.lock("FOR SHARE").first
        unless assignment
          if at
            raise ValidationError.new("no_assignment_at_time", "This worker had no schedule or work choices assigned when this work began.")
          end

          raise ValidationError.new(
            "no_active_assignment",
            "No active schedule or work choices are assigned to you yet."
          )
        end

        if !expected_assignment_version.nil? && assignment.version != expected_assignment_version
          raise ConflictError.new(
            "assignment_changed",
            "Your assigned schedule or work choices changed. Refresh and select from your current choices.",
            details: { "current_assignment_version" => assignment.version }
          )
        end

        parsed_site_id = parse_positive_id(site_id, code: "invalid_site", message: "Choose a valid assigned site.")
        parsed_category_id = parse_positive_id(work_category_id, code: "invalid_work_category", message: "Choose a valid assigned work category.")

        assigned_site = assignment.assignment_sites.find_by(company_id: company.id, site_id: parsed_site_id)
        unless assigned_site
          raise ValidationError.new(
            "site_not_assigned",
            "That site is not assigned to you for new work."
          )
        end

        site = TimekeepingSite.where(company_id: company.id).lock("FOR SHARE").find_by(id: parsed_site_id)
        if site.nil? || site.archived?
          raise ValidationError.new(
            "site_archived",
            "That site has been archived and cannot be selected for new work."
          )
        end

        assigned_category = assignment.assignment_categories.find_by(company_id: company.id, work_category_id: parsed_category_id)
        unless assigned_category
          raise ValidationError.new(
            "work_category_not_assigned",
            "That work category is not assigned to you for new work."
          )
        end

        category = TimekeepingWorkCategory.where(company_id: company.id).lock("FOR SHARE").find_by(id: parsed_category_id)
        if category.nil? || category.archived?
          raise ValidationError.new(
            "work_category_archived",
            "That work category has been archived and cannot be selected for new work."
          )
        end

        schedule = if assignment.schedule_id
          TimekeepingSchedule.where(company_id: company.id).lock("FOR SHARE").find_by(id: assignment.schedule_id)
        end
        review_group = if assignment.review_group_id
          TimekeepingReviewGroup.where(company_id: company.id).lock("FOR SHARE").find_by(id: assignment.review_group_id)
        end

        ValidatedSelection.new(
          assignment: assignment,
          site: site,
          work_category: category,
          schedule: schedule&.active? ? schedule : nil,
          review_group: review_group&.active? ? review_group : nil
        )
      end

      # Records the site and work category of a recovered shift (a worker's
      # outage recovery or a reviewer's staff-assisted entry) against its
      # manual_recovery clock-in punch, as a live clock-in records them.
      # `selection` comes from validate_selection! under the same locks.
      def record_recovered_choice!(selection:, shift:, punch:, activation:)
        TimekeepingWorkChoiceRecord.create!(
          company_id: shift.company_id,
          clock_subject_id: shift.clock_subject_id,
          employee_id: punch.employee_id,
          shift: shift,
          punch: punch,
          punch_type: punch.punch_type,
          capture_channel: punch.capture_channel,
          client_action_key: punch.client_action_key,
          worker_assignment: selection.assignment,
          assignment_version: selection.assignment.version,
          module_switch: activation,
          site: selection.site,
          work_category: selection.work_category,
          schedule: selection.schedule,
          review_group: selection.review_group,
          actor_user_id: punch.actor_user_id,
          employee_account_link_id: punch.employee_account_link_id,
          site_name_snapshot: selection.site.name,
          work_category_name_snapshot: selection.work_category.name,
          schedule_name_snapshot: selection.schedule&.name,
          review_group_name_snapshot: selection.review_group&.name,
          recorded_at: punch.occurred_at,
          work_date: punch.work_date,
          timezone: punch.timezone
        )
      end

      CHOICE_HISTORY_LOOKBACK = 45.days

      # Serializes one worker assignment's active sites and work categories
      # with its effective window (matching validate_selection! at `at`).
      # Names and IDs only — never pay rates or wages.
      def serialize_choice_snapshot(assignment, include_site_metadata: false)
        active_sites = assignment.assignment_sites.select { |as| as.site&.active? }
        active_categories = assignment.assignment_categories.select { |ac| ac.work_category&.active? }

        {
          "assignment_version" => assignment.version,
          "effective_from" => assignment.assigned_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601(6),
          "effective_to" => assignment.superseded_at&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.iso8601(6),
          "allowed_sites" => active_sites.sort_by { |as| [ as.is_primary? ? 0 : 1, as.site.name.downcase, as.site.id ] }.map do |as|
            site = {
              "id" => as.site.id.to_s,
              "name" => as.site.name,
              "is_primary" => as.is_primary?
            }
            if include_site_metadata
              site["code"] = as.site.code
              site["timezone"] = as.site.timezone
            end
            site
          end,
          "allowed_work_categories" => active_categories.sort_by { |ac| [ ac.work_category.name.downcase, ac.work_category.id ] }.map do |ac|
            category = {
              "id" => ac.work_category.id.to_s,
              "name" => ac.work_category.name
            }
            category["code"] = ac.work_category.code if include_site_metadata
            category
          end
        }
      end

      def available_choices_payload(company:, clock_subject:, now: Time.current)
        assignments = if clock_subject
          cutoff = now - CHOICE_HISTORY_LOOKBACK
          TimekeepingWorkerAssignment
            .where(company_id: company.id, clock_subject_id: clock_subject.id)
            .where("superseded_at IS NULL OR superseded_at > ?", cutoff)
            .order(version: :desc, assigned_at: :desc, id: :desc)
            .limit(HISTORY_LIMIT)
            .includes(assignment_sites: :site, assignment_categories: :work_category)
            .to_a
        else
          []
        end

        snapshots = assignments.map { |row| serialize_choice_snapshot(row, include_site_metadata: true) }
        active_snapshot = snapshots.find { |row| row["effective_to"].nil? }

        {
          "assignment_version" => active_snapshot&.fetch("assignment_version"),
          "allowed_sites" => active_snapshot ? active_snapshot["allowed_sites"] : [],
          "allowed_work_categories" => active_snapshot ? active_snapshot["allowed_work_categories"] : [],
          "history" => snapshots
        }
      end

      def serialize_shift_work_choice(record)
        {
          "id" => record.id.to_s,
          "shift_id" => record.shift_id.to_s,
          "punch_id" => record.punch_id.to_s,
          "worker_assignment_id" => record.worker_assignment_id.to_s,
          "assignment_version" => record.assignment_version,
          "site_id" => record.site_id.to_s,
          "site_name" => record.site_name_snapshot,
          "site_status" => record.site&.status || "archived",
          "work_category_id" => record.work_category_id.to_s,
          "work_category_name" => record.work_category_name_snapshot,
          "work_category_status" => record.work_category&.status || "archived",
          "schedule_id" => record.schedule_id&.to_s,
          "schedule_name" => record.schedule_name_snapshot,
          "schedule_status" => record.schedule&.status,
          "review_group_id" => record.review_group_id&.to_s,
          "review_group_name" => record.review_group_name_snapshot,
          "review_group_status" => record.review_group&.status,
          "recorded_at" => record.recorded_at.in_time_zone(record.timezone).iso8601,
          "work_date" => record.work_date.iso8601,
          "timezone" => record.timezone
        }
      end

      def parse_positive_id(raw, code:, message:)
        text = raw.to_s.strip
        unless text.match?(Timekeeping::PhoneClock::POSITIVE_ID_PATTERN)
          raise ValidationError.new(code, message)
        end

        id = text.to_i
        raise ValidationError.new(code, message) if id > (2**63 - 1)

        id
      end
    end

    def workspace_payload(company:, actor: nil)
      require_module_on!(company)

      sites = TimekeepingSite.where(company_id: company.id).ordered.to_a
      review_groups = TimekeepingReviewGroup.catalog.where(company_id: company.id).ordered.to_a
      active_reviewers_by_group = if client_manager_company_scope?
        {}
      else
        TimekeepingReviewGroupReviewer.active.where(company_id: company.id)
          .includes(:user, :assigned_by_user).order(:id).group_by(&:review_group_id)
      end
      work_categories = TimekeepingWorkCategory.where(company_id: company.id).ordered.to_a
      schedules = TimekeepingSchedule.where(company_id: company.id).ordered.to_a

      eligible_reviewers = client_manager_company_scope? ? [] : eligible_reviewers_for(company, exclude_user_id: actor&.id)

      employees = Employee.where(company_id: company.id)
        .order(Arel.sql("lower(last_name) ASC, lower(first_name) ASC, id ASC"))
        .to_a

      active_assignments = TimekeepingWorkerAssignment.active
        .where(company_id: company.id)
        .includes(:schedule, :review_group, :assigned_by_user, assignment_sites: :site, assignment_categories: :work_category)
        .index_by(&:employee_id)

      evidence_counts = TimekeepingWorkChoiceRecord.where(company_id: company.id)
        .group(:employee_id)
        .count

      workweek = CompanyWorkweek.for_date(company.id, PayrollBusinessClock.today)

      {
        company_id: company.id,
        timezone: workweek&.timezone || PayrollBusinessClock::TIME_ZONE,
        workweek_starts_on_weekday: workweek&.starts_on_weekday || 0,
        # What the form starts a worker with no assignment yet on.
        flexible_hours_default: FlexibleHoursDefault.for_company?(company),
        # A support session (Sign in as) gives or ends no reviewer access (SupportSessionRefusal).
        can_manage_reviewers: !client_manager_company_scope? && actor.present? && !Current.impersonated_session? &&
          StaffRolePolicy.allowed?(actor, :manage_organization),
        sites: sites.map { |s| serialize_site(s) },
        review_groups: review_groups.map { |g| serialize_review_group(g, reviewers: active_reviewers_by_group[g.id] || []) },
        eligible_reviewers: eligible_reviewers,
        work_categories: work_categories.map { |c| serialize_work_category(c) },
        schedules: schedules.map { |s| serialize_schedule(s) },
        workers: employees.map do |emp|
          assignment = active_assignments[emp.id]
          {
            employee_id: emp.id,
            full_name: emp.full_name,
            status: emp.status,
            assignment: assignment ? serialize_assignment(assignment) : nil,
            evidence_count: evidence_counts[emp.id] || 0
          }
        end
      }
    end

    def worker_detail_payload(company:, employee_id:, evidence_page: nil, evidence_per_page: nil)
      require_module_on!(company)
      emp_id = self.class.parse_positive_id(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      employee = Employee.where(company_id: company.id).find_by(id: emp_id)
      raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

      assignments = TimekeepingWorkerAssignment.where(company_id: company.id, employee_id: employee.id)
        .includes(:schedule, :review_group, :assigned_by_user, :superseded_by_user, assignment_sites: :site, assignment_categories: :work_category)
        .recent_first
        .limit(HISTORY_LIMIT)
        .to_a

      evidence_scope = TimekeepingWorkChoiceRecord.where(company_id: company.id, employee_id: employee.id)
        .includes(:site, :work_category, :schedule, :review_group)
        .recent_first
      evidence, pagination = paginate_evidence(evidence_scope, page: evidence_page, per_page: evidence_per_page)

      {
        employee: {
          id: employee.id,
          full_name: employee.full_name,
          status: employee.status
        },
        current_assignment: assignments.find(&:active?)&.then { |a| serialize_assignment(a) },
        assignment_history: assignments.map { |a| serialize_assignment(a) },
        work_choice_evidence: evidence.map { |r| serialize_work_choice_record(r) },
        work_choice_evidence_pagination: pagination
      }
    end

    def create_site!(company:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = TimekeepingSite.new(
          company: locked_company,
          name: params[:name],
          code: params[:code],
          timezone: params[:timezone].presence || PayrollBusinessClock::TIME_ZONE,
          status: "active",
          created_by_user: locked_actor
        )
        save_catalog_record!(site, "site")
        audit_catalog!(locked_company, locked_actor, site, action: "timekeeping_site#create")
        serialize_site(site)
      end
    end

    def update_site!(company:, id:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_catalog_record!(TimekeepingSite, locked_company, id, "site")
        if site.archived?
          raise ValidationError.new("site_archived", "Restore this archived site before renaming it.")
        end

        before = { name: site.name, code: site.code, timezone: site.timezone }
        site.name = params[:name] if params.key?(:name)
        site.code = params[:code] if params.key?(:code)
        site.timezone = params[:timezone].presence || site.timezone if params.key?(:timezone)
        save_catalog_record!(site, "site")

        after = { name: site.name, code: site.code, timezone: site.timezone }
        if before != after
          audit_catalog!(
            locked_company,
            locked_actor,
            site,
            action: "timekeeping_site#update",
            metadata: { before: before, after: after }
          )
        end
        serialize_site(site)
      end
    end

    def archive_site!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_catalog_record!(TimekeepingSite, locked_company, id, "site")
        next serialize_site(site) if site.archived?

        if Timekeeping::SiteLocationRules.last_active_pin?(locked_company, site)
          raise ValidationError.new("last_site_pin", "Turn location rules off before archiving the last pinned site.")
        end
        if TimekeepingKioskDevice.where(company_id: locked_company.id, site_id: site.id)
            .where(status: %w[paired pending_pairing])
            .exists?
          raise ValidationError.new(
            "site_has_active_kiosks",
            "Move or revoke the kiosks at this site before archiving it."
          )
        end

        archive_catalog_record!(site, locked_company, locked_actor, action: "timekeeping_site#archive")
        serialize_site(site)
      end
    end

    def unarchive_site!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_catalog_record!(TimekeepingSite, locked_company, id, "site")
        next serialize_site(site) if site.active?

        site.assign_attributes(status: "active", archived_at: nil, archived_by_user: nil)
        save_catalog_record!(site, "site")
        audit_catalog!(locked_company, locked_actor, site, action: "timekeeping_site#unarchive")
        serialize_site(site)
      end
    end

    def create_review_group!(company:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        group = TimekeepingReviewGroup.new(
          company: locked_company,
          name: params[:name],
          code: params[:code],
          status: "active",
          created_by_user: locked_actor
        )
        save_catalog_record!(group, "review_group")
        audit_catalog!(locked_company, locked_actor, group, action: "timekeeping_review_group#create")
        serialize_review_group(group)
      end
    end

    def archive_review_group!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        group = find_catalog_record!(TimekeepingReviewGroup.catalog, locked_company, id, "review_group")
        archive_catalog_record!(group, locked_company, locked_actor, action: "timekeeping_review_group#archive")
        serialize_review_group(group)
      end
    end

    def assign_reviewer!(company:, review_group_id:, user_id:, authorize:, actor: nil)
      parsed_user_id = self.class.parse_positive_id(user_id, code: "invalid_reviewer", message: "Choose a valid staff reviewer.")
      lock_user_ids = [ actor&.id, parsed_user_id ].compact.uniq.sort

      with_operator_write_lock(company: company, authorize: authorize, lock_user_ids: lock_user_ids) do |locked_company, locked_actor|
        unless StaffRolePolicy.allowed?(locked_actor, :manage_organization)
          raise ForbiddenError.new(
            "reviewer_grant_unauthorized",
            "Only organization or platform admins can assign timekeeping review group reviewers."
          )
        end

        if parsed_user_id == locked_actor.id
          raise ForbiddenError.new(
            "self_reviewer_grant_forbidden",
            "You cannot assign yourself to a timekeeping review group."
          )
        end

        group = find_catalog_record!(TimekeepingReviewGroup.catalog, locked_company, review_group_id, "review_group")
        if group.archived?
          raise ValidationError.new("review_group_archived", "Archived review groups cannot accept new reviewer assignments.")
        end

        reviewer_user = User.lock("FOR SHARE").find_by(id: parsed_user_id)
        unless reviewer_user && Timekeeping::ShiftReview.can_review_company?(user: reviewer_user, company: locked_company)
          raise ValidationError.new(
            "reviewer_not_eligible",
            "That user is not an eligible staff reviewer with access to this company."
          )
        end

        existing = TimekeepingReviewGroupReviewer.active
          .where(company_id: locked_company.id, review_group_id: group.id, user_id: reviewer_user.id)
          .lock("FOR UPDATE")
          .first
        if existing
          next serialize_review_group_reviewer(existing)
        end

        row = TimekeepingReviewGroupReviewer.create!(
          company: locked_company,
          review_group: group,
          user: reviewer_user,
          status: "active",
          assigned_by_user: locked_actor,
          assigned_at: Time.current.floor(6)
        )
        AuditLog.create!(
          company_id: locked_company.id,
          user_id: locked_actor.id,
          action: "timekeeping_review_group_reviewer#assign",
          record_type: "TimekeepingReviewGroupReviewer",
          record_id: row.id,
          metadata: {
            "review_group_id" => group.id,
            "reviewer_user_id" => reviewer_user.id
          }
        )
        serialize_review_group_reviewer(row)
      end
    end

    def revoke_reviewer!(company:, review_group_id:, user_id:, authorize:, actor: nil)
      parsed_user_id = self.class.parse_positive_id(user_id, code: "invalid_reviewer", message: "Choose a valid staff reviewer.")
      lock_user_ids = [ actor&.id, parsed_user_id ].compact.uniq.sort

      with_operator_write_lock(company: company, authorize: authorize, lock_user_ids: lock_user_ids) do |locked_company, locked_actor|
        unless StaffRolePolicy.allowed?(locked_actor, :manage_organization)
          raise ForbiddenError.new(
            "reviewer_grant_unauthorized",
            "Only organization or platform admins can revoke timekeeping review group reviewers."
          )
        end

        group = find_catalog_record!(TimekeepingReviewGroup.catalog, locked_company, review_group_id, "review_group")
        row = TimekeepingReviewGroupReviewer.active
          .where(company_id: locked_company.id, review_group_id: group.id, user_id: parsed_user_id)
          .lock("FOR UPDATE")
          .first
        raise NotFoundError.new("reviewer_assignment_not_found", "Active reviewer assignment was not found.") unless row

        row.update!(
          status: "revoked",
          revoked_by_user: locked_actor,
          revoked_at: Time.current.floor(6)
        )
        AuditLog.create!(
          company_id: locked_company.id,
          user_id: locked_actor.id,
          action: "timekeeping_review_group_reviewer#revoke",
          record_type: "TimekeepingReviewGroupReviewer",
          record_id: row.id,
          metadata: {
            "review_group_id" => group.id,
            "reviewer_user_id" => row.user_id
          }
        )
        serialize_review_group_reviewer(row)
      end
    end

    def create_work_category!(company:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        category = TimekeepingWorkCategory.new(
          company: locked_company,
          name: params[:name],
          code: params[:code],
          status: "active",
          created_by_user: locked_actor
        )
        save_catalog_record!(category, "work_category")
        audit_catalog!(locked_company, locked_actor, category, action: "timekeeping_work_category#create")
        serialize_work_category(category)
      end
    end

    def archive_work_category!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        category = find_catalog_record!(TimekeepingWorkCategory, locked_company, id, "work_category")
        archive_catalog_record!(category, locked_company, locked_actor, action: "timekeeping_work_category#archive")
        serialize_work_category(category)
      end
    end

    def create_schedule!(company:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        schedule = TimekeepingSchedule.new(
          company: locked_company,
          name: params[:name],
          timezone: params[:timezone].presence || PayrollBusinessClock::TIME_ZONE,
          workdays: params[:workdays],
          start_time_minutes: params[:start_time_minutes],
          end_time_minutes: params[:end_time_minutes],
          crosses_midnight: ActiveModel::Type::Boolean.new.cast(params[:crosses_midnight]) || false,
          early_clock_in_minutes: params[:early_clock_in_minutes].nil? ? 5 : params[:early_clock_in_minutes],
          status: "active",
          created_by_user: locked_actor
        )
        save_catalog_record!(schedule, "schedule")
        audit_catalog!(locked_company, locked_actor, schedule, action: "timekeeping_schedule#create")
        serialize_schedule(schedule)
      end
    end

    def archive_schedule!(company:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        schedule = find_catalog_record!(TimekeepingSchedule, locked_company, id, "schedule")
        archive_catalog_record!(schedule, locked_company, locked_actor, action: "timekeeping_schedule#archive")
        serialize_schedule(schedule)
      end
    end

    def assign_worker!(company:, employee_id:, params:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        emp_id = self.class.parse_positive_id(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
        employee = Employee.where(company_id: locked_company.id).find_by(id: emp_id)
        raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

        subject = find_or_create_clock_subject!(locked_company, employee)

        schedule = resolve_optional_active!(TimekeepingSchedule, locked_company, params[:schedule_id], "schedule")
        review_group = resolve_optional_active!(TimekeepingReviewGroup, locked_company, params[:review_group_id], "review_group")
        sites = resolve_active_collection!(TimekeepingSite, locked_company, params[:site_ids], "site")
        categories = resolve_active_collection!(TimekeepingWorkCategory, locked_company, params[:work_category_ids], "work_category")

        primary_site_id = if params[:primary_site_id].present?
          pid = self.class.parse_positive_id(params[:primary_site_id], code: "invalid_primary_site", message: "Invalid primary site ID.")
          unless sites.any? { |s| s.id == pid }
            raise ValidationError.new("primary_site_not_in_sites", "Primary site must be one of the assigned sites.")
          end
          pid
        else
          sites.first&.id
        end

        now = Time.current
        previous = TimekeepingWorkerAssignment.active
          .where(company_id: locked_company.id, clock_subject_id: subject.id)
          .lock("FOR UPDATE")
          .first

        next_version = (TimekeepingWorkerAssignment.where(company_id: locked_company.id, clock_subject_id: subject.id).maximum(:version) || 0) + 1
        # Flexible hours carries over from the previous revision unless the
        # request sets it, so an older client cannot silently drop it. A new
        # worker with no schedule takes the company's default.
        flexible_hours = if params.key?(:flexible_hours)
          parse_strict_boolean!(params[:flexible_hours], code: "invalid_flexible_hours", message: "Flexible hours must be true or false.")
        else
          previous ? previous.flexible_hours : schedule.nil? && FlexibleHoursDefault.for_company?(locked_company)
        end

        if previous
          previous.update!(
            status: "superseded",
            superseded_at: now,
            superseded_by_user: locked_actor
          )
        end

        assignment = TimekeepingWorkerAssignment.create!(
          company: locked_company,
          clock_subject: subject,
          employee: employee,
          schedule: schedule,
          review_group: review_group,
          flexible_hours: flexible_hours,
          status: "active",
          version: next_version,
          assigned_by_user: locked_actor,
          assigned_at: now
        )

        sites.each do |site|
          TimekeepingWorkerAssignmentSite.create!(
            company: locked_company,
            worker_assignment: assignment,
            site: site,
            is_primary: site.id == primary_site_id,
            created_at: now
          )
        end

        categories.each do |category|
          TimekeepingWorkerAssignmentCategory.create!(
            company: locked_company,
            worker_assignment: assignment,
            work_category: category,
            created_at: now
          )
        end

        AuditLog.create!(
          company_id: locked_company.id,
          user_id: locked_actor.id,
          action: "timekeeping_worker_assignment#assign",
          record_type: "TimekeepingWorkerAssignment",
          record_id: assignment.id,
          metadata: {
            employee_id: employee.id,
            version: assignment.version,
            schedule_id: schedule&.id,
            review_group_id: review_group&.id,
            site_ids: sites.map(&:id),
            primary_site_id: primary_site_id,
            work_category_ids: categories.map(&:id),
            flexible_hours: flexible_hours
          }
        )

        assignment.reload
        serialize_assignment(assignment)
      end
    end

    def worker_portal_payload(context:, actor:, link:, impersonated: false, page: nil, per_page: nil)
      company = context.company
      employee = context.employee
      require_module_on!(company)
      unless Timekeeping::PhoneClock.can_view?(link: link, user: actor, impersonated: impersonated, company: company, employee: employee, check_switch: true)
        raise AuthorizationError.new
      end

      can_clock = Timekeeping::PhoneClock.can_clock?(link: link, user: actor, impersonated: impersonated, company: company, employee: employee, check_switch: true)
      subject = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).first

      assignment = if subject
        TimekeepingWorkerAssignment.active
          .where(company_id: company.id, clock_subject_id: subject.id)
          .includes(:schedule, :review_group, assignment_sites: :site, assignment_categories: :work_category)
          .first
      end

      evidence, pagination = if subject
        scope = TimekeepingWorkChoiceRecord.where(company_id: company.id, clock_subject_id: subject.id)
          .includes(:site, :work_category, :schedule, :review_group)
          .recent_first
        paginate_evidence(scope, page: page, per_page: per_page)
      else
        empty_evidence_pagination(per_page: per_page)
      end

      active_schedule = assignment&.schedule&.active? ? assignment.schedule : nil
      active_review_group = assignment&.review_group&.active? ? assignment.review_group : nil
      active_sites = assignment ? assignment.assignment_sites.select { |as| as.site&.active? } : []
      active_categories = assignment ? assignment.assignment_categories.select { |ac| ac.work_category&.active? } : []

      {
        can_select_work: can_clock && active_sites.any? && active_categories.any?,
        assignment_version: assignment&.version,
        assigned_at: assignment&.assigned_at&.iso8601,
        schedule: active_schedule ? serialize_schedule(active_schedule) : nil,
        review_group: active_review_group ? serialize_review_group(active_review_group) : nil,
        allowed_sites: active_sites.sort_by { |as| [ as.is_primary? ? 0 : 1, as.site.name.downcase, as.site.id ] }.map do |as|
          serialize_site(as.site).merge(is_primary: as.is_primary?)
        end,
        allowed_work_categories: active_categories.sort_by { |ac| [ ac.work_category.name.downcase, ac.work_category.id ] }.map do |ac|
          serialize_work_category(ac.work_category)
        end,
        recorded_choices: evidence.map { |r| serialize_work_choice_record(r) },
        recorded_choices_pagination: pagination
      }
    end

    private

    def require_module_on!(company)
      raise ModuleSwitch::Off, "Phone clock is off for this company" unless ModuleSwitch.on?(company, SWITCH_KEY)
    end

    # Canonical operator lock order (compatible with PhoneClock#with_fenced_write_locks
    # and ModuleSwitch.with_open_locks):
    #   Organization (FOR SHARE)
    #     -> Company (FOR UPDATE; conflicts with PhoneClock's Company FOR SHARE)
    #     -> CompanyModuleSwitch (FOR SHARE via ModuleSwitch.with_open!)
    #     -> User + CompanyAssignment revalidation (authorize.call)
    #     -> target TimekeepingClockSubject / TimekeepingWorkerAssignment / catalog rows (FOR UPDATE)
    def with_operator_write_lock(company:, authorize:, lock_user_ids: [])
      raise ArgumentError, "authorize callable required" unless authorize

      result = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.uncached do
          locked_organization = OrganizationLock.acquire(company.organization_id, mode: "FOR SHARE")
          raise AuthorizationError.new unless locked_organization&.active?

          locked_company = Company.lock("FOR UPDATE").find_by(id: company.id)
          raise AuthorizationError.new unless locked_company &&
            locked_company.organization_id == locked_organization.id &&
            locked_company.active? &&
            locked_company.operating? &&
            !locked_company.practice_copy?

          locked_company.association(:organization).target = locked_organization

          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
            ordered_user_ids = Array(lock_user_ids).compact.uniq.sort
            if ordered_user_ids.any?
              # The write authorizer also locks the actor for update. Acquire the
              # final lock mode in ID order so concurrent requests cannot upgrade it.
              User.where(id: ordered_user_ids).order(:id).lock("FOR UPDATE").load
              CompanyAssignment.where(company_id: locked_company.id, user_id: ordered_user_ids)
                .order(:user_id, :id)
                .lock("FOR SHARE")
                .load
            end
            locked_actor = authorize.call(locked_company)
            result = yield(locked_company, locked_actor)
          end
        end
      end
      result
    end

    def paginate_evidence(scope, page:, per_page:)
      parsed_page = parse_page_number(page)
      parsed_per_page = parse_per_page_number(per_page)
      total_count = scope.count
      total_pages = [ (total_count.to_f / parsed_per_page).ceil, 1 ].max
      parsed_page = [ parsed_page, total_pages ].min
      offset = (parsed_page - 1) * parsed_per_page
      records = scope.offset(offset).limit(parsed_per_page).to_a
      has_more = parsed_page < total_pages

      [
        records,
        {
          page: parsed_page,
          per_page: parsed_per_page,
          total_count: total_count,
          total_pages: total_pages,
          has_more: has_more,
          next_page: has_more ? parsed_page + 1 : nil,
          prev_page: parsed_page > 1 ? parsed_page - 1 : nil
        }
      ]
    end

    def empty_evidence_pagination(per_page:)
      parsed_per_page = parse_per_page_number(per_page)
      [
        [],
        {
          page: 1,
          per_page: parsed_per_page,
          total_count: 0,
          total_pages: 1,
          has_more: false,
          next_page: nil,
          prev_page: nil
        }
      ]
    end

    def parse_page_number(raw)
      return 1 if raw.nil? || raw.to_s.strip.empty?

      value = self.class.parse_positive_id(raw, code: "invalid_page", message: "Page must be a positive integer.")
      raise ValidationError.new("invalid_page", "Page exceeds supported range.") if value > MAX_EVIDENCE_PAGE

      value
    end

    def parse_per_page_number(raw)
      return DEFAULT_EVIDENCE_PER_PAGE if raw.nil? || raw.to_s.strip.empty?

      value = self.class.parse_positive_id(raw, code: "invalid_per_page", message: "Per-page size must be a positive integer.")
      [ value, MAX_EVIDENCE_PER_PAGE ].min
    end

    def parse_strict_boolean!(raw, code:, message:)
      return raw if raw == true || raw == false
      return true if raw == "true"
      return false if raw == "false"

      raise ValidationError.new(code, message)
    end

    def find_or_create_clock_subject!(company, employee)
      subject = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).lock("FOR UPDATE").first
      return subject if subject

      Timekeeping::GoLiveGuard.refuse_new_subject!(company, error_class: ConflictError)
      begin
        TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      rescue ActiveRecord::RecordNotUnique
        TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).lock("FOR UPDATE").first!
      end
    end

    def save_catalog_record!(record, kind)
      record.save!
    rescue ActiveRecord::RecordInvalid => error
      raise ValidationError.new("invalid_#{kind}", error.record.errors.full_messages.to_sentence)
    rescue ActiveRecord::RecordNotUnique
      raise ConflictError.new("duplicate_#{kind}", "An active #{kind.tr('_', ' ')} with that name or code already exists.")
    end

    def find_catalog_record!(klass, company, raw_id, kind)
      id = self.class.parse_positive_id(raw_id, code: "invalid_#{kind}", message: "Invalid #{kind.tr('_', ' ')} ID.")
      record = klass.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
      raise NotFoundError.new("#{kind}_not_found", "#{kind.tr('_', ' ').capitalize} not found.") unless record

      record
    end

    def archive_catalog_record!(record, company, actor, action:)
      return record if record.archived?

      record.update!(status: "archived", archived_at: Time.current, archived_by_user: actor)
      audit_catalog!(company, actor, record, action: action)
      record
    end

    def audit_catalog!(company, actor, record, action:, metadata: {})
      AuditLog.create!(
        company_id: company.id,
        user_id: actor.id,
        action: action,
        record_type: record.class.name,
        record_id: record.id,
        metadata: { name: record.name, status: record.status }.merge(metadata)
      )
    end

    def resolve_optional_active!(klass, company, raw_id, kind)
      return nil if raw_id.blank?

      id = self.class.parse_positive_id(raw_id, code: "invalid_#{kind}", message: "Invalid #{kind.tr('_', ' ')} ID.")
      record = klass.where(company_id: company.id).lock("FOR SHARE").find_by(id: id)
      unless record
        raise ValidationError.new("#{kind}_not_found", "Selected #{kind.tr('_', ' ')} does not exist in this company.")
      end
      if record.archived?
        raise ValidationError.new("#{kind}_archived", "Archived #{kind.tr('_', ' ')} cannot be assigned to new work.")
      end

      record
    end

    def resolve_active_collection!(klass, company, raw_ids, kind)
      return [] if raw_ids.nil?
      unless raw_ids.is_a?(Array)
        raise ValidationError.new("invalid_#{kind}", "Invalid #{kind.tr('_', ' ')} list.")
      end

      ids = raw_ids.map do |raw|
        self.class.parse_positive_id(raw, code: "invalid_#{kind}", message: "Invalid #{kind.tr('_', ' ')} ID.")
      end.uniq
      return [] if ids.empty?

      records = klass.where(company_id: company.id, id: ids).order(:id).lock("FOR SHARE").index_by(&:id)
      ids.map do |id|
        record = records[id]
        unless record
          raise ValidationError.new("#{kind}_not_found", "Selected #{kind.tr('_', ' ')} does not exist in this company.")
        end
        if record.archived?
          raise ValidationError.new("#{kind}_archived", "Archived #{kind.tr('_', ' ')} cannot be assigned to new work.")
        end

        record
      end
    end

    def serialize_site(site)
      {
        id: site.id,
        name: site.name,
        code: site.code,
        timezone: site.timezone,
        status: site.status,
        archived_at: site.archived_at&.iso8601
      }
    end

    def serialize_review_group(group, reviewers: nil)
      payload = {
        id: group.id,
        name: group.name,
        code: group.code,
        status: group.status,
        archived_at: group.archived_at&.iso8601
      }
      payload[:reviewers] = reviewers.map { |r| serialize_review_group_reviewer(r) } unless reviewers.nil?
      payload
    end

    def serialize_review_group_reviewer(row)
      {
        id: row.id,
        review_group_id: row.review_group_id,
        user_id: row.user_id,
        user_name: row.user&.name,
        user_email: row.user&.email,
        user_role: row.user&.role,
        status: row.status,
        assigned_at: row.assigned_at.iso8601,
        assigned_by_name: row.assigned_by_user&.name,
        revoked_at: row.revoked_at&.iso8601
      }
    end

    def eligible_reviewers_for(company, exclude_user_id: nil)
      candidates = User.where(organization_id: company.organization_id, active: true)
        .where(role: %w[super_admin org_admin admin manager accountant time_supervisor])
        .order(Arel.sql("lower(name) ASC, id ASC"))
      candidates = candidates.where.not(id: exclude_user_id) if exclude_user_id.present?
      candidates = candidates.to_a

      candidates.select do |candidate|
        Timekeeping::ShiftReview.can_review_company?(user: candidate, company: company)
      end.map do |candidate|
        {
          id: candidate.id,
          name: candidate.name,
          email: candidate.email,
          role: candidate.role
        }
      end
    end

    def serialize_work_category(category)
      {
        id: category.id,
        name: category.name,
        code: category.code,
        status: category.status,
        archived_at: category.archived_at&.iso8601
      }
    end

    def serialize_schedule(schedule)
      {
        id: schedule.id,
        name: schedule.name,
        timezone: schedule.timezone,
        workdays: schedule.workdays,
        start_time_minutes: schedule.start_time_minutes,
        end_time_minutes: schedule.end_time_minutes,
        crosses_midnight: schedule.crosses_midnight?,
        early_clock_in_minutes: schedule.early_clock_in_minutes,
        status: schedule.status,
        archived_at: schedule.archived_at&.iso8601
      }
    end

    def serialize_assignment(assignment)
      {
        id: assignment.id,
        employee_id: assignment.employee_id,
        version: assignment.version,
        status: assignment.status,
        assigned_at: assignment.assigned_at.iso8601,
        assigned_by_name: assignment.assigned_by_user&.name,
        superseded_at: assignment.superseded_at&.iso8601,
        flexible_hours: assignment.flexible_hours,
        schedule: assignment.schedule ? serialize_schedule(assignment.schedule) : nil,
        review_group: assignment.review_group ? serialize_review_group(assignment.review_group) : nil,
        sites: assignment.assignment_sites.sort_by { |as| [ as.is_primary? ? 0 : 1, as.site&.name.to_s.downcase, as.site_id ] }.map do |as|
          serialize_site(as.site).merge(is_primary: as.is_primary?)
        end,
        work_categories: assignment.assignment_categories.sort_by { |ac| [ ac.work_category&.name.to_s.downcase, ac.work_category_id ] }.map do |ac|
          serialize_work_category(ac.work_category)
        end
      }
    end

    def serialize_work_choice_record(record)
      {
        id: record.id,
        shift_id: record.shift_id,
        punch_id: record.punch_id,
        worker_assignment_id: record.worker_assignment_id,
        assignment_version: record.assignment_version,
        site_id: record.site_id,
        site_name: record.site_name_snapshot,
        site_status: record.site&.status || "archived",
        work_category_id: record.work_category_id,
        work_category_name: record.work_category_name_snapshot,
        work_category_status: record.work_category&.status || "archived",
        schedule_id: record.schedule_id,
        schedule_name: record.schedule_name_snapshot,
        schedule_status: record.schedule&.status,
        review_group_id: record.review_group_id,
        review_group_name: record.review_group_name_snapshot,
        review_group_status: record.review_group&.status,
        note: record.note,
        recorded_at: record.recorded_at.in_time_zone(record.timezone).iso8601,
        work_date: record.work_date.iso8601,
        timezone: record.timezone
      }
    end
  end
end
