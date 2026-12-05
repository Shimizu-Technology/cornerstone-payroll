# frozen_string_literal: true

module Timekeeping
  class Assignments
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    RECENT_EVIDENCE_LIMIT = 50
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

    class SessionFencedError < Error
      def initialize(code = EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:code),
                     message = EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:error))
        super(code, message, status: :unauthorized)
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
      # Reusable integration seam for punch/shift flows (e.g. p1.02/p1.04) to
      # validate a worker's site and work category selection inside an already
      # locked transaction.
      def validate_selection!(company:, clock_subject:, site_id:, work_category_id:, expected_assignment_version: nil)
        assignment = TimekeepingWorkerAssignment.active
          .where(company_id: company.id, clock_subject_id: clock_subject.id)
          .lock
          .first
        unless assignment
          raise ValidationError.new(
            "no_active_assignment",
            "No active schedule or work choices are assigned to you yet."
          )
        end

        if !expected_assignment_version.nil? && assignment.version != expected_assignment_version
          raise ConflictError.new(
            "assignment_changed",
            "Your assigned schedule or work choices changed. Refresh and select from your current choices.",
            details: { current_assignment_version: assignment.version }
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

        site = TimekeepingSite.where(company_id: company.id).find_by(id: parsed_site_id)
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

        category = TimekeepingWorkCategory.where(company_id: company.id).find_by(id: parsed_category_id)
        if category.nil? || category.archived?
          raise ValidationError.new(
            "work_category_archived",
            "That work category has been archived and cannot be selected for new work."
          )
        end

        schedule = assignment.schedule_id ? TimekeepingSchedule.where(company_id: company.id).find_by(id: assignment.schedule_id) : nil
        review_group = assignment.review_group_id ? TimekeepingReviewGroup.where(company_id: company.id).find_by(id: assignment.review_group_id) : nil

        ValidatedSelection.new(
          assignment: assignment,
          site: site,
          work_category: category,
          schedule: schedule&.active? ? schedule : nil,
          review_group: review_group&.active? ? review_group : nil
        )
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

    def workspace_payload(company:)
      require_module_on!(company)

      sites = TimekeepingSite.where(company_id: company.id).ordered.to_a
      review_groups = TimekeepingReviewGroup.where(company_id: company.id).ordered.to_a
      work_categories = TimekeepingWorkCategory.where(company_id: company.id).ordered.to_a
      schedules = TimekeepingSchedule.where(company_id: company.id).ordered.to_a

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
        sites: sites.map { |s| serialize_site(s) },
        review_groups: review_groups.map { |g| serialize_review_group(g) },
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

    def worker_detail_payload(company:, employee_id:)
      require_module_on!(company)
      emp_id = self.class.parse_positive_id(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      employee = Employee.where(company_id: company.id).find_by(id: emp_id)
      raise NotFoundError.new("employee_not_found", "Worker not found.") unless employee

      assignments = TimekeepingWorkerAssignment.where(company_id: company.id, employee_id: employee.id)
        .includes(:schedule, :review_group, :assigned_by_user, :superseded_by_user, assignment_sites: :site, assignment_categories: :work_category)
        .recent_first
        .limit(HISTORY_LIMIT)
        .to_a

      evidence = TimekeepingWorkChoiceRecord.where(company_id: company.id, employee_id: employee.id)
        .includes(:site, :work_category, :schedule, :review_group)
        .recent_first
        .limit(RECENT_EVIDENCE_LIMIT)
        .to_a

      {
        employee: {
          id: employee.id,
          full_name: employee.full_name,
          status: employee.status
        },
        current_assignment: assignments.find(&:active?)&.then { |a| serialize_assignment(a) },
        assignment_history: assignments.map { |a| serialize_assignment(a) },
        work_choice_evidence: evidence.map { |r| serialize_work_choice_record(r) }
      }
    end

    def create_site!(company:, actor:, params:, authorize:)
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

    def archive_site!(company:, actor:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_catalog_record!(TimekeepingSite, locked_company, id, "site")
        archive_catalog_record!(site, locked_company, locked_actor, action: "timekeeping_site#archive")
        serialize_site(site)
      end
    end

    def create_review_group!(company:, actor:, params:, authorize:)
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

    def archive_review_group!(company:, actor:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        group = find_catalog_record!(TimekeepingReviewGroup, locked_company, id, "review_group")
        archive_catalog_record!(group, locked_company, locked_actor, action: "timekeeping_review_group#archive")
        serialize_review_group(group)
      end
    end

    def create_work_category!(company:, actor:, params:, authorize:)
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

    def archive_work_category!(company:, actor:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        category = find_catalog_record!(TimekeepingWorkCategory, locked_company, id, "work_category")
        archive_catalog_record!(category, locked_company, locked_actor, action: "timekeeping_work_category#archive")
        serialize_work_category(category)
      end
    end

    def create_schedule!(company:, actor:, params:, authorize:)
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

    def archive_schedule!(company:, actor:, id:, authorize:)
      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        schedule = find_catalog_record!(TimekeepingSchedule, locked_company, id, "schedule")
        archive_catalog_record!(schedule, locked_company, locked_actor, action: "timekeeping_schedule#archive")
        serialize_schedule(schedule)
      end
    end

    def assign_worker!(company:, actor:, employee_id:, params:, authorize:)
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
          .lock
          .first

        next_version = (TimekeepingWorkerAssignment.where(company_id: locked_company.id, clock_subject_id: subject.id).maximum(:version) || 0) + 1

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
            work_category_ids: categories.map(&:id)
          }
        )

        assignment.reload
        serialize_assignment(assignment)
      end
    end

    def worker_portal_payload(context:, actor:, link:, impersonated: false)
      company = context.company
      employee = context.employee
      require_module_on!(company)
      unless Timekeeping::PhoneClock.can_view?(link: link, user: actor, impersonated: impersonated, company: company, employee: employee, check_switch: true)
        raise AuthorizationError.new
      end

      can_select = Timekeeping::PhoneClock.can_clock?(link: link, user: actor, impersonated: impersonated, company: company, employee: employee, check_switch: true)
      subject = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).first

      assignment = if subject
        TimekeepingWorkerAssignment.active
          .where(company_id: company.id, clock_subject_id: subject.id)
          .includes(:schedule, :review_group, assignment_sites: :site, assignment_categories: :work_category)
          .first
      end

      evidence = if subject
        TimekeepingWorkChoiceRecord.where(company_id: company.id, clock_subject_id: subject.id)
          .includes(:site, :work_category, :schedule, :review_group)
          .recent_first
          .limit(RECENT_EVIDENCE_LIMIT)
          .to_a
      else
        []
      end

      active_schedule = assignment&.schedule&.active? ? assignment.schedule : nil
      active_review_group = assignment&.review_group&.active? ? assignment.review_group : nil
      active_sites = assignment ? assignment.assignment_sites.select { |as| as.site&.active? } : []
      active_categories = assignment ? assignment.assignment_categories.select { |ac| ac.work_category&.active? } : []

      {
        can_select_work: can_select && active_sites.any? && active_categories.any?,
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
        recorded_choices: evidence.map { |r| serialize_work_choice_record(r) }
      }
    end

    def record_selection!(context:, actor:, link:, site_id:, work_category_id:, expected_assignment_version: nil,
                          note: nil, azp: nil, origin: nil, impersonated: false,
                          verified_session: nil, verified_assisted_fence_generation: nil)
      company = context.company
      employee = context.employee

      ActiveRecord::Base.transaction(requires_new: true) do
        locked_company = Company.lock.find_by(id: company.id)
        raise AuthorizationError.new unless locked_company

        locked_org = Organization.lock.find_by(id: locked_company.organization_id)
        raise AuthorizationError.new unless locked_org

        ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
          locked_user = User.lock.find_by(id: actor&.id)
          locked_employee = Employee.where(company_id: locked_company.id).lock.find_by(id: employee&.id)
          locked_link = EmployeeAccountLink.where(company_id: locked_company.id).lock.find_by(id: link&.id)

          unless locked_user && locked_employee && locked_link
            raise AuthorizationError.new
          end

          if verified_assisted_fence_generation && locked_user.assisted_session_fence_generation != verified_assisted_fence_generation
            raise SessionFencedError.new
          end

          if verified_session && EmployeeLinks::SessionFence.fenced_for_locked_user?(locked_user, verified_session: verified_session)
            raise SessionFencedError.new
          end

          unless Timekeeping::PhoneClock.can_clock?(
            link: locked_link,
            user: locked_user,
            impersonated: impersonated,
            company: locked_company,
            employee: locked_employee,
            check_switch: false
          )
            raise AuthorizationError.new
          end

          subject = find_or_create_clock_subject!(locked_company, locked_employee)

          parsed_version = if expected_assignment_version.present?
            self.class.parse_positive_id(expected_assignment_version, code: "invalid_assignment_version", message: "Invalid assignment version.")
          end

          validated = self.class.validate_selection!(
            company: locked_company,
            clock_subject: subject,
            site_id: site_id,
            work_category_id: work_category_id,
            expected_assignment_version: parsed_version
          )

          cleaned_note = note.is_a?(String) ? note.strip.presence : nil
          if cleaned_note && cleaned_note.length > 240
            raise ValidationError.new("invalid_note", "Note must be 240 characters or fewer.")
          end

          now = Time.current
          tz = validated.site.timezone.presence || PayrollBusinessClock::TIME_ZONE
          work_date = now.in_time_zone(tz).to_date

          record = TimekeepingWorkChoiceRecord.create!(
            company: locked_company,
            clock_subject: subject,
            employee: locked_employee,
            worker_assignment: validated.assignment,
            module_switch: activation,
            site: validated.site,
            work_category: validated.work_category,
            schedule: validated.schedule,
            review_group: validated.review_group,
            actor_user: locked_user,
            employee_account_link: locked_link,
            site_name_snapshot: validated.site.name,
            work_category_name_snapshot: validated.work_category.name,
            schedule_name_snapshot: validated.schedule&.name,
            review_group_name_snapshot: validated.review_group&.name,
            note: cleaned_note,
            recorded_at: now,
            work_date: work_date,
            timezone: tz,
            created_at: now
          )

          {
            selection: serialize_work_choice_record(record),
            schedule_state: worker_portal_payload(
              context: locked_link,
              actor: locked_user,
              link: locked_link,
              impersonated: impersonated
            )
          }
        end
      end
    end

    private

    def require_module_on!(company)
      raise ModuleSwitch::Off, "Phone clock is off for this company" unless ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def with_operator_write_lock(company:, authorize:)
      raise ArgumentError, "authorize callable required" unless authorize

      result = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        locked_company = Company.lock.find_by(id: company.id)
        raise AuthorizationError.new unless locked_company

        locked_actor = authorize.call(locked_company)

        ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
          result = yield(locked_company, locked_actor)
        end
      end
      result
    end

    def find_or_create_clock_subject!(company, employee)
      subject = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).lock.first
      return subject if subject

      begin
        TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      rescue ActiveRecord::RecordNotUnique
        TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).lock.first!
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
      record = klass.where(company_id: company.id).lock.find_by(id: id)
      raise NotFoundError.new("#{kind}_not_found", "#{kind.tr('_', ' ').capitalize} not found.") unless record

      record
    end

    def archive_catalog_record!(record, company, actor, action:)
      return record if record.archived?

      record.update!(status: "archived", archived_at: Time.current, archived_by_user: actor)
      audit_catalog!(company, actor, record, action: action)
      record
    end

    def audit_catalog!(company, actor, record, action:)
      AuditLog.create!(
        company_id: company.id,
        user_id: actor.id,
        action: action,
        record_type: record.class.name,
        record_id: record.id,
        metadata: { name: record.name, status: record.status }
      )
    end

    def resolve_optional_active!(klass, company, raw_id, kind)
      return nil if raw_id.blank?

      id = self.class.parse_positive_id(raw_id, code: "invalid_#{kind}", message: "Invalid #{kind.tr('_', ' ')} ID.")
      record = klass.where(company_id: company.id).find_by(id: id)
      unless record
        raise ValidationError.new("#{kind}_not_found", "Selected #{kind.tr('_', ' ')} does not exist in this company.")
      end
      if record.archived?
        raise ValidationError.new("#{kind}_archived", "Archived #{kind.tr('_', ' ')} cannot be assigned to new work.")
      end

      record
    end

    def resolve_active_collection!(klass, company, raw_ids, kind)
      ids = Array(raw_ids).reject(&:blank?).map do |raw|
        self.class.parse_positive_id(raw, code: "invalid_#{kind}", message: "Invalid #{kind.tr('_', ' ')} ID.")
      end.uniq
      return [] if ids.empty?

      records = klass.where(company_id: company.id, id: ids).index_by(&:id)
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

    def serialize_review_group(group)
      {
        id: group.id,
        name: group.name,
        code: group.code,
        status: group.status,
        archived_at: group.archived_at&.iso8601
      }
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
        worker_assignment_id: record.worker_assignment_id,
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
        recorded_at: record.recorded_at.iso8601,
        work_date: record.work_date.iso8601,
        timezone: record.timezone
      }
    end
  end
end
