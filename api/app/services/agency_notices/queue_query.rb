# frozen_string_literal: true

module AgencyNotices
  class QueueQuery
    class UnauthorizedError < StandardError; end

    STATUS_FILTERS = (%w[all active closed overdue] + AgencyNotice::STATUSES).freeze
    DEFAULT_PER_PAGE = 50
    MAX_PER_PAGE = 100
    ORG_ADMIN_ROLE_NAMES = %w[super_admin org_admin admin].freeze
    ALLOWED_STAFF_ROLE_NAMES = (
      StaffRolePolicy::CAPABILITY_ROLES.fetch(:payroll_operations) &
      StaffRolePolicy::CAPABILITY_ROLES.fetch(:staff_workspace)
    ).freeze
    NON_ADMIN_STAFF_ROLE_NAMES = (ALLOWED_STAFF_ROLE_NAMES - ORG_ADMIN_ROLE_NAMES).freeze

    def self.accessible_companies_relation(actor, organization_id: actor&.organization_id)
      actor_id = actor&.id
      return Company.none if actor_id.blank? || organization_id.blank?

      now = Time.current
      org_admin_role_values = User.roles.values_at(*ORG_ADMIN_ROLE_NAMES).compact
      non_admin_role_values = User.roles.values_at(*NON_ADMIN_STAFF_ROLE_NAMES).compact

      Company.active
        .joins(:organization)
        .where(organizations: { status: "active" })
        .where(
          organization_id: organization_id,
          payroll_environment: "live",
          test_workspace_archived_at: nil,
          test_workspace_sealed_at: nil
        )
        .where("companies.test_workspace_expires_at IS NULL OR companies.test_workspace_expires_at > ?", now)
        .where(
          <<~SQL.squish,
            EXISTS (
              SELECT 1
              FROM users u
              WHERE u.id = :actor_id
                AND u.active = TRUE
                AND u.practice_company_id IS NULL
                AND u.organization_id = companies.organization_id
                AND u.organization_id = :organization_id
                AND (
                  u.role IN (:org_admin_roles)
                  OR (
                    u.role IN (:non_admin_roles)
                    AND (
                      EXISTS (
                        SELECT 1
                        FROM company_assignments ca
                        WHERE ca.user_id = u.id
                          AND ca.company_id = companies.id
                          AND (ca.expires_at IS NULL OR ca.expires_at > :now)
                      )
                      OR (
                        u.explicit_company_assignments = FALSE
                        AND NOT EXISTS (
                          SELECT 1
                          FROM company_assignments ca_op
                          INNER JOIN companies c_op ON c_op.id = ca_op.company_id
                          WHERE ca_op.user_id = u.id
                            AND (
                              c_op.payroll_environment = 'live'
                              OR (c_op.payroll_environment = 'migration_rehearsal' AND c_op.test_workspace_purpose = 'demo')
                            )
                        )
                        AND NOT EXISTS (
                          SELECT 1
                          FROM company_assignments ca_active
                          WHERE ca_active.user_id = u.id
                            AND (ca_active.expires_at IS NULL OR ca_active.expires_at > :now)
                        )
                        AND u.company_id = companies.id
                      )
                    )
                  )
                )
            )
          SQL
          actor_id: actor_id,
          organization_id: organization_id,
          org_admin_roles: org_admin_role_values,
          non_admin_roles: non_admin_role_values,
          now: now
        )
    end

    def self.with_consistent_read_snapshot
      ApplicationRecord.uncached do
        if ApplicationRecord.connection.open_transactions.zero?
          ApplicationRecord.transaction(isolation: :repeatable_read) do
            ApplicationRecord.connection.execute("SET TRANSACTION READ ONLY")
            yield
          end
        else
          yield
        end
      end
    end

    def initialize(user:, params: {})
      @user = user
      @params = params
      @organization_id = user&.organization_id
      validate_filters!
    end

    def self.access_denial(user, organization_id:, capability: :payroll_operations, deactivate_closed_practice: true)
      if Current.view_as_grant || !user || !StaffRolePolicy.allowed?(user, :staff_workspace)
        return "Staff access required"
      end

      unless user.payroll_access_allowed?(deactivate_closed_practice: deactivate_closed_practice) && StaffRolePolicy.allowed?(user, capability)
        return StaffRolePolicy.error_message(capability)
      end

      if organization_id.present? && organization_id.to_s != user.organization_id.to_s
        return "You do not have access to this organization"
      end

      nil
    end

    def accessible_companies
      self.class.accessible_companies_relation(@user, organization_id: @organization_id)
    end

    def call
      today = PayrollBusinessClock.today
      per_page = parsed_per_page
      page_num = parsed_page
      with_authorized_snapshot do |company_scope, companies, enabled_ids|
        build_snapshot_payload(company_scope, companies, enabled_ids, today:, page_num:, per_page:)
      end || empty_payload(today:, page_num:, per_page:)
    end

    # Readers share the same company and module visibility, including read-only
    # history. Recheck grants after leaving the snapshot before returning rows.
    def with_authorized_snapshot
      actor = @user

      2.times do |attempt|
        snapshot_company_ids, payload = self.class.with_consistent_read_snapshot do
          scope = self.class.accessible_companies_relation(actor, organization_id: @organization_id)
          companies = scope.order(:name, :id).to_a
          enabled_ids = ModuleSwitch.enabled_company_ids(companies, AgencyNotice::SWITCH_KEY).to_set
          [ companies.map(&:id), yield(scope, companies, enabled_ids) ]
        end

        fresh_actor = verify_live_actor!
        fresh_company_ids = ApplicationRecord.uncached do
          self.class.accessible_companies_relation(fresh_actor, organization_id: @organization_id).pluck(:id).to_set
        end

        return payload unless (snapshot_company_ids - fresh_company_ids.to_a).any?

        actor = fresh_actor
        return nil if attempt == 1
      end
    end

    private

    def build_snapshot_payload(company_scope, companies_list, enabled_ids, today:, page_num:, per_page:)
      company_ids_relation = company_scope.select(:id)

      if companies_list.empty?
        empty_payload(today: today, page_num: page_num, per_page: per_page)
      else
        summary_counts = compute_summary(company_ids_relation, today)
        companies_with_notices = AgencyNotice.where(company_id: company_ids_relation).distinct.pluck(:company_id).to_set

        filtered = apply_filters(AgencyNotice.joins(:company).where(company_id: company_ids_relation), today)
        total_count = filtered.count
        total_pages = (total_count.to_f / per_page).ceil
        ordered = order_by_urgency(filtered, today)
          .includes(:company, :assigned_to, :created_by, :resolved_by, { linked_w2c_batch: %i[ssa_filing_record drt_filing_record] }, :linked_form_941x, :notice_documents, :events)
          .offset((page_num - 1) * per_page)
          .limit(per_page)
          .to_a

        {
          data: ordered.map do |notice|
            Serializer.summary(
              notice,
              today: today,
              module_enabled: enabled_ids.include?(notice.company_id)
            )
          end,
          summary: summary_counts,
          meta: {
            total_count: total_count,
            page: page_num,
            per_page: per_page,
            total_pages: total_pages,
            as_of_chst: today.iso8601,
            timezone: PayrollBusinessClock::TIME_ZONE,
            scope_cue: RoutingCue::SCOPE_CUE,
            eastern_time_cutoff_message: RoutingCue::EASTERN_TIME_CUTOFF_MESSAGE,
            eligible_companies: companies_list.select { |c| enabled_ids.include?(c.id) }.map do |c|
              { id: c.id, name: c.name, is_demo: c.demo? }
            end,
            filter_companies: companies_list.select { |c| enabled_ids.include?(c.id) || companies_with_notices.include?(c.id) }.map do |c|
              { id: c.id, name: c.name, is_demo: c.demo?, module_enabled: enabled_ids.include?(c.id) }
            end,
            filter_assignees: build_filter_assignees(company_ids_relation)
          }
        }
      end
    end

    def verify_live_actor!
      raise UnauthorizedError, "Access denied" if @user&.id.blank? || @organization_id.blank?

      ApplicationRecord.uncached do
        fresh_actor = User.includes(:organization).where(
          id: @user.id,
          organization_id: @organization_id,
          active: true
        ).first

        unless fresh_actor &&
            fresh_actor.practice_company_id.nil? &&
            StaffRolePolicy.allowed?(fresh_actor, :staff_workspace) &&
            StaffRolePolicy.allowed?(fresh_actor, :payroll_operations) &&
            fresh_actor.payroll_access_allowed?(deactivate_closed_practice: false)
          raise UnauthorizedError, "Access denied"
        end

        fresh_actor
      end
    end

    def validate_filters!
      if @params[:agency].present? && !AgencyNotice::AGENCIES.include?(@params[:agency].to_s)
        raise ArgumentError, "Invalid agency filter"
      end

      if @params[:status].present? && !STATUS_FILTERS.include?(@params[:status].to_s)
        raise ArgumentError, "Invalid status filter"
      end
    end

    def parsed_per_page
      raw = @params[:per_page].to_i
      raw.positive? ? raw.clamp(1, MAX_PER_PAGE) : DEFAULT_PER_PAGE
    end

    def parsed_page
      raw = @params[:page].to_i
      raw.positive? ? raw.clamp(1, 1000) : 1
    end

    def empty_payload(today:, page_num:, per_page:)
      {
        data: [],
        summary: { overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0 },
        meta: {
          total_count: 0,
          page: page_num,
          per_page: per_page,
          total_pages: 0,
          as_of_chst: today.iso8601,
          timezone: PayrollBusinessClock::TIME_ZONE,
          scope_cue: RoutingCue::SCOPE_CUE,
          eastern_time_cutoff_message: RoutingCue::EASTERN_TIME_CUTOFF_MESSAGE,
          eligible_companies: [],
          filter_companies: [],
          filter_assignees: []
        }
      }
    end

    # Live counters strictly exclude demo companies (companies.demo = FALSE).
    def compute_summary(company_ids_relation, today)
      due_soon_end = today + AgencyNotice::DUE_SOON_DAYS
      active_sql = "agency_notices.status IN ('open', 'in_progress', 'response_sent')"
      response_pending_sql = "agency_notices.status IN ('open', 'in_progress')"
      live_sql = "companies.payroll_environment = 'live' AND companies.demo = FALSE"
      demo_sql = "companies.demo = TRUE"

      row = AgencyNotice.where(company_id: company_ids_relation).joins(:company).pick(
        Arel.sql(sanitize("COUNT(*) FILTER (WHERE #{live_sql} AND #{response_pending_sql} AND agency_notices.response_due_on < ?)", today)),
        Arel.sql(sanitize("COUNT(*) FILTER (WHERE #{live_sql} AND #{response_pending_sql} AND agency_notices.response_due_on >= ? AND agency_notices.response_due_on <= ?)", today, due_soon_end)),
        Arel.sql("COUNT(*) FILTER (WHERE #{live_sql} AND #{active_sql})"),
        Arel.sql("COUNT(*) FILTER (WHERE #{demo_sql} AND #{active_sql})")
      )

      {
        overdue_count: row[0].to_i,
        due_soon_count: row[1].to_i,
        open_count: row[2].to_i,
        demo_open_count: row[3].to_i
      }
    end

    def apply_filters(scope, today)
      if @params[:company_id].present?
        raw_company_id = @params[:company_id].to_s
        return scope.none unless raw_company_id.match?(/\A[1-9]\d{0,18}\z/)

        scope = scope.where(company_id: raw_company_id.to_i)
      end

      scope = scope.where(agency: @params[:agency].to_s) if @params[:agency].present?

      if @params[:assigned_to_id].present?
        raw_assignee = @params[:assigned_to_id].to_s
        if raw_assignee == "unassigned"
          scope = scope.where(assigned_to_id: nil)
        elsif raw_assignee.match?(/\A[1-9]\d{0,18}\z/)
          scope = scope.where(assigned_to_id: raw_assignee.to_i)
        else
          return scope.none
        end
      end

      case @params[:status].to_s
      when "active"
        scope = scope.where(status: AgencyNotice::ACTIVE_STATUSES)
      when "closed"
        scope = scope.where(status: AgencyNotice::CLOSED_STATUSES)
      when "overdue"
        scope = scope.where(status: AgencyNotice::RESPONSE_PENDING_STATUSES).where("agency_notices.response_due_on < ?", today)
      when *AgencyNotice::STATUSES
        scope = scope.where(status: @params[:status].to_s)
      end

      if @params[:search].present?
        term = "%#{AgencyNotice.sanitize_sql_like(@params[:search].to_s.strip.first(200))}%"
        scope = scope.where(
          "agency_notices.notice_code ILIKE :term OR agency_notices.title ILIKE :term OR companies.name ILIKE :term",
          term: term
        )
      end

      scope
    end

    def order_by_urgency(scope, today)
      active_rank = "CASE WHEN agency_notices.status IN ('open', 'in_progress', 'response_sent') THEN 0 ELSE 1 END ASC"
      overdue_rank = sanitize(
        "CASE WHEN agency_notices.status IN ('open', 'in_progress') AND agency_notices.response_due_on < ? THEN 0 ELSE 1 END ASC",
        today
      )
      due_order = "agency_notices.response_due_on ASC NULLS LAST"
      closed_order = "CASE WHEN agency_notices.status IN ('resolved', 'closed_no_action') THEN agency_notices.resolved_at END DESC NULLS LAST"
      active_received_order = "CASE WHEN agency_notices.status IN ('open', 'in_progress', 'response_sent') THEN agency_notices.received_on END DESC NULLS LAST"

      scope.order(Arel.sql("#{active_rank}, #{overdue_rank}, #{due_order}, #{closed_order}, #{active_received_order}, agency_notices.id DESC"))
    end

    def build_filter_assignees(company_ids_relation)
      assigned_ids = AgencyNotice.where(company_id: company_ids_relation).where.not(assigned_to_id: nil).distinct.pluck(:assigned_to_id)
      org_staff = User.active
        .where(organization_id: @organization_id, role: PortalNotifications::Recipients::STAFF_ROLES)
        .pluck(:id)
      user_ids = (assigned_ids + org_staff).uniq
      return [] if user_ids.empty?

      User.where(id: user_ids).order(:name, :id).map { |u| { id: u.id, name: u.name, role: u.role } }
    end

    def sanitize(sql, *values)
      ApplicationRecord.sanitize_sql_array([ sql, *values ])
    end
  end
end
