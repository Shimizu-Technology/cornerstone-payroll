# frozen_string_literal: true

# Moves an existing payroll company into a new organization without changing its
# id or any company-owned payroll records. The caller must review the preview and
# supply the source organization id again when executing.
#
# The new organization starts with its own entitlement row (one client, no
# organization modules) and takes the company's entitlement history. A company
# with unpinned operating profiles takes a copy of the source's firm-default
# timeline so its pay settings resolve the same on every date. Checklist
# overrides of source-firm templates are removed, and checklist rows keep no
# user outside the new organization.
#
# With destination_organization:, a demo company moves into an existing active
# demo organization instead (p2.03b). That path never creates or re-assigns
# the destination's entitlements, keeps its primary company and firm defaults
# when it has them, leaves its finance books alone, moves no invoices, and
# refuses anything that isn't demo on both sides.
class OrganizationCompanyTransfer
  class Conflict < StandardError; end

  ENTITLEMENT_REASON = "Company transfer: initial entitlements for the new organization"
  EXISTING_DEMO_MODE = "existing_demo_organization"
  # Home logins that move with the company. A demo's own logins (DemoAccess)
  # are clients, employee-app logins and time supervisors. Staff stay with
  # the source; any other role needs a person to decide where it belongs.
  NEW_ORGANIZATION_HOME_ROLES = %w[client employee].freeze
  EXISTING_DEMO_HOME_ROLES = %w[client employee portal_employee time_supervisor].freeze
  STAFF_HOME_ROLES = %w[super_admin org_admin admin manager accountant].freeze

  # Stable codes for every blocker and refusal message, so operator output can
  # name a problem without repeating free text. Unknown text maps to
  # "unclassified".
  ISSUE_CODES = {
    "Source organization changed" => "source_changed",
    "Company moved" => "company_moved",
    "Name, slug, issuer and enforcement mode" => "new_organization_options_given",
    "Company is the source organization's primary company" => "company_is_source_primary",
    "Source organization needs a different primary company" => "source_needs_other_primary",
    "Selected billing profile does not belong" => "billing_profile_wrong_organization",
    "Resolve the company's existing financial book" => "company_finance_book",
    "Company has an invoice in another organization" => "invoice_in_other_organization",
    "Company has an invoice assistant session in another organization" => "assistant_session_in_other_organization",
    "Selected billing profile has invoices assigned" => "billing_profile_other_company_invoices",
    "A linked test workspace" => "linked_test_workspace",
    "Client user has assignments to other companies" => "login_assigned_elsewhere",
    "Unlinked invoice assistant sessions" => "unlinked_assistant_sessions",
    "Selected invoice assistant uses another recipient" => "assistant_other_recipient",
    "Selected invoice assistant belongs to another company" => "assistant_other_company",
    "Recurring invoices" => "recurring_invoices",
    "Scheduled invoice email" => "scheduled_invoice_email",
    "Agent-created invoice drafts" => "agent_invoice_drafts",
    "Selected billing profile has Tax Practice invoices" => "tax_practice_invoices",
    "Selected invoices bill a Tax Practice recipient" => "tax_practice_recipient",
    "Company is linked from Tax Practice clients or a Website site" => "tax_or_website_links",
    "Turn off switches" => "organization_module_switches_open",
    "Only a demo company" => "company_not_demo",
    "Destination must be an active demo organization" => "destination_not_active_demo",
    "Destination is the company's current organization" => "destination_is_source",
    "Invoices don't move into an existing organization" => "billing_profile_given",
    "Destination organization is at its client limit" => "destination_client_limit",
    "Reassign " => "other_home_login_roles",
    "Employee app links belong to logins that stay" => "employee_links_staying_logins",
    "Moving logins have employee app links" => "employee_links_other_companies",
    "Time-only grants for the company belong" => "time_only_grants_staying_logins",
    "Moving logins have time-only grants" => "time_only_grants_other_companies",
    "Wait for pending employee app sign-in revocations" => "pending_clerk_revocations",
    "Work-hour links" => "work_hour_links",
    "Demo shape conversion" => "demo_shape_conversion_not_revertible",
    "The company's unpinned operating profiles" => "destination_firm_defaults_apply",
    "Destination admins, managers and accountants" => "destination_staff_need_assignment",
    "This transfer can't be reversed" => "not_reversible"
  }.freeze

  # Conflict joins messages with "; ", and some messages carry a lowercase
  # "; preview again"-style tail of their own; every message starts with a
  # capital letter, so lowercase parts are tails.
  def self.issue_codes(message)
    message.to_s.split("; ").grep(/\A[^[:lower:]]/).map do |part|
      ISSUE_CODES.find { |prefix, _code| part.start_with?(prefix) }&.last || "unclassified"
    end.uniq
  end

  def initialize(company:, billing_profile: nil, destination_organization: nil)
    @company = company
    @source = company.organization
    @billing_profile = billing_profile
    @destination_organization = destination_organization
  end

  def preview
    summary = base_preview
    return summary unless into_existing?

    summary.merge(existing_destination_preview)
  end

  # A new organization needs name: and slug:; a missing or blank one raises
  # Conflict (not ArgumentError), as a blank one always has. An existing
  # destination refuses them, and the issuer and enforcement mode, with
  # Conflict too.
  def transfer!(expected_source_organization_id:, actor:, name: nil, slug: nil, issuer_legal_name: nil, enforcement_mode: nil)
    raise Conflict, "Source organization changed; preview again" unless source.id == expected_source_organization_id.to_i
    if into_existing?
      if [ name, slug, issuer_legal_name, enforcement_mode ].any? { |value| value.to_s.strip.present? }
        raise Conflict, "Name, slug, issuer and enforcement mode apply only to a new organization"
      end

      return transfer_into_existing!(actor: actor)
    end

    transfer_into_new!(name: name, slug: slug, actor: actor, issuer_legal_name: issuer_legal_name,
                       enforcement_mode: enforcement_mode)
  end

  private

  def base_preview
    invoices = selected_invoices
    {
      company: { id: company.id, name: company.name },
      source_organization: { id: source.id, name: source.name },
      payroll_periods: company.pay_periods.count,
      employee_count: company.employees.count,
      billing_profiles: source.invoice_billing_profiles.order(:name).map do |profile|
        { id: profile.id, name: profile.name, legal_name: profile.legal_name,
          invoice_count: profile.invoices.count }
      end,
      selected_invoice_count: invoices.count,
      company_invoice_count: Invoice.where(company_id: company.id).count,
      selected_invoice_numbers: invoices.order(:id).pluck(:invoice_number),
      source_invoice_numbers_to_unlink: source_invoices_to_unlink.order(:id).pluck(:invoice_number),
      assistant_sessions_to_move: selected_invoice_sessions.count,
      assistant_sessions_to_unlink: source_invoice_sessions.count,
      home_users_to_move: home_users.where(role: moving_home_roles).count,
      staff_home_users_to_rehome: home_users.where.not(role: moving_home_roles).count,
      assignments_to_remove: CompanyAssignment.where(company_id: company.id)
                                              .where.not(id: moving_client_valid_assignments.select(:id))
                                              .count,
      destination_enforcement_mode: moves_invoices? ? PlatformEntitlements::ADVISORY : source_enforcement_mode,
      company_entitlement_versions_to_move: CompanyEntitlement.where(company_id: company.id).count,
      firm_default_versions_to_copy: firm_default_versions_to_copy.count,
      checklist_overrides_to_remove: firm_checklist_overrides.count,
      blockers: blockers
    }
  end

  def transfer_into_new!(name:, slug:, actor:, issuer_legal_name:, enforcement_mode:)
    raise Conflict, "Organization name is required" if name.to_s.strip.empty?
    raise Conflict, "Organization slug is required" if slug.to_s.strip.empty?
    raise Conflict, "Invoice issuer legal name is required" if billing_profile && issuer_legal_name.to_s.strip.empty?
    requested_mode = enforcement_mode.to_s.strip.presence
    if requested_mode && EntitlementVersioning::ENFORCEMENT_MODES.exclude?(requested_mode)
      raise Conflict, "Enforcement mode must be advisory or enforced"
    end
    if requested_mode == PlatformEntitlements::ENFORCED && moves_invoices?
      raise Conflict, "The new organization starts advisory while invoices move with the company"
    end

    ApplicationRecord.transaction do
      OrganizationLock.acquire!(source, mode: "FOR UPDATE")
      company.lock!
      raise Conflict, "Company moved; preview again" unless company.organization_id == source.id
      problems = blockers
      raise Conflict, problems.join("; ") if problems.any?

      destination = Organization.create!(name: name.strip, slug: slug.strip, status: "active", client_limit: 1)
      invoice_count = selected_invoices.count
      source_invoice_ids = source_invoices_to_unlink.pluck(:id)
      source_session_ids = source_invoice_sessions.pluck(:id)
      fallback_company_id = source.primary_company_id
      moving_user_ids = home_users.where(role: %w[client employee]).pluck(:id)
      preserved_assignment_ids = moving_client_valid_assignments.pluck(:id)
      home_users.where.not(role: %w[client employee]).update_all(company_id: fallback_company_id)
      CompanyAssignment.where(company_id: company.id).where.not(id: preserved_assignment_ids).delete_all

      rehome_company!(destination)
      destination.update!(primary_company: company)
      destination_book = destination.finance_books.find_by!(is_default: true)
      destination_book.update!(company: company)
      User.where(id: moving_user_ids).update_all(organization_id: destination.id)
      # Invoices moving without Firm Operations stay actionable only while the
      # new organization is advisory.
      PlatformEntitlements::InitialAssigner.new(actor: actor, reason: ENTITLEMENT_REASON).assign_organization!(
        organization: destination, enabled_module_keys: [], limits: { "client_limit" => 1 },
        enforcement_mode: moves_invoices? ? PlatformEntitlements::ADVISORY : requested_mode || source_enforcement_mode
      )
      # Bypasses the row's history guard on purpose: only the owning
      # organization changes, and every version moves together.
      CompanyEntitlement.where(company_id: company.id).update_all(organization_id: destination.id, updated_at: Time.current)
      copied_firm_default_versions = copy_firm_default_timeline!(destination)
      removed_checklist_overrides = clean_up_checklists!(destination)
      reassign_grantors!(preserved_assignment_ids, actor: actor)

      transfer_invoices!(destination, destination_book: destination_book, issuer_legal_name: issuer_legal_name)
      # Legacy invoice creation used the selected payroll company even when the
      # sender was Cornerstone. Keep those invoices and their chats in the source
      # organization, without a cross-tenant company reference.
      Invoice.where(id: source_invoice_ids).update_all(company_id: nil)
      InvoiceChatSession.where(id: source_session_ids).update_all(company_id: nil)

      metadata = { company_id: company.id, source_organization_id: source.id,
                   destination_organization_id: destination.id, invoice_count: invoice_count,
                   copied_firm_default_versions: copied_firm_default_versions,
                   removed_checklist_overrides: removed_checklist_overrides }
      record_transfer_audit!(destination, actor: actor, metadata: metadata)
      destination
    end
  end

  # Moves a demo company into an existing demo organization. Both
  # organizations lock in ascending id order (OrganizationLock refuses any
  # other order in one transaction), so two transfers in opposite directions
  # queue instead of deadlocking. Everything the preview checked is checked
  # again under the locks.
  def transfer_into_existing!(actor:)
    ApplicationRecord.transaction do
      [ source, destination_organization ].sort_by(&:id).each { |org| OrganizationLock.acquire!(org, mode: "FOR UPDATE") }
      company.lock!
      raise Conflict, "Company moved; preview again" unless company.organization_id == source.id

      source.reload
      destination_organization.reload
      problems = blockers
      raise Conflict, problems.join("; ") if problems.any?

      destination = destination_organization
      source_invoice_ids = source_invoices_to_unlink.pluck(:id)
      source_session_ids = source_invoice_sessions.pluck(:id)
      moving_user_ids = home_users.where(role: moving_home_roles).pluck(:id)
      preserved_assignment_ids = moving_client_valid_assignments.pluck(:id)
      becomes_primary = destination.primary_company_id.blank?
      plan = firm_default_plan
      home_users.where(role: STAFF_HOME_ROLES).update_all(company_id: source.primary_company_id)
      CompanyAssignment.where(company_id: company.id).where.not(id: preserved_assignment_ids).delete_all

      rehome_company!(destination)
      # An existing primary company stays. Finance books never link to a demo
      # company, so the destination's default book is left as it is.
      destination.update!(primary_company: company) if becomes_primary
      User.where(id: moving_user_ids).update_all(organization_id: destination.id)
      # Today's activity rollups follow the logins; earlier days stay.
      moved_activity_rows = UserDailyActivity.move_current_day!(user_ids: moving_user_ids, from_organization_id: source.id,
                                                                to_organization_id: destination.id)
      # The destination's own entitlement row stays as assigned; only the
      # company's history moves, as on the new-organization path.
      CompanyEntitlement.where(company_id: company.id).update_all(organization_id: destination.id, updated_at: Time.current)
      copied_firm_default_versions = copy_firm_default_timeline!(destination)
      removed_checklist_overrides = clean_up_checklists!(destination)
      reassign_grantors!(preserved_assignment_ids, actor: actor)
      # Portal notification recipients are read from the event's organization.
      moved_notification_events = PortalNotificationEvent.where(company_id: company.id, organization_id: source.id)
                                                         .update_all(organization_id: destination.id, updated_at: Time.current)
      Invoice.where(id: source_invoice_ids).update_all(company_id: nil)
      InvoiceChatSession.where(id: source_session_ids).update_all(company_id: nil)
      InvoiceRecipient.where(organization_id: source.id, company_id: company.id).update_all(company_id: nil)

      metadata = { company_id: company.id, source_organization_id: source.id,
                   destination_organization_id: destination.id, destination_mode: EXISTING_DEMO_MODE,
                   invoice_count: 0, copied_firm_default_versions: copied_firm_default_versions,
                   firm_defaults: plan.to_s, became_primary_company: becomes_primary,
                   removed_checklist_overrides: removed_checklist_overrides,
                   moved_portal_notification_events: moved_notification_events,
                   moved_daily_activity_rows: moved_activity_rows }
      record_transfer_audit!(destination, actor: actor, metadata: metadata)
      destination
    end
  end

  def into_existing?
    destination_organization.present?
  end

  # audit_logs is append-only for payroll_app (WISP addendum G-8, #943).
  # Perform the company organization move and audit_logs rehome atomically
  # inside the SECURITY DEFINER function (which also appends an immutable
  # audit_logs#rehomed row).
  def rehome_company!(destination)
    Current.forget_client_firms
    ApplicationRecord.current_transaction.after_rollback { Current.forget_client_firms }
    ApplicationRecord.connection.select_value(
      ActiveRecord::Base.sanitize_sql_array([
        "SELECT rehome_company_audit_logs(?::bigint, ?::bigint, ?::bigint)",
        company.id,
        source.id,
        destination.id
      ])
    )
    company.reload
    # The move no longer goes through company.update!, so run the model's
    # validations explicitly (the controller maps RecordInvalid to 422).
    company.validate!
  end

  # A grantor must be a super admin or in the company's organization, and
  # before the move every other grantor is source staff.
  def reassign_grantors!(preserved_assignment_ids, actor:)
    return if preserved_assignment_ids.empty?

    replacement_grantor_id = actor&.super_admin? ? actor.id : nil
    CompanyAssignment.where(id: preserved_assignment_ids)
      .where.not(granted_by_id: nil)
      .where.not(granted_by_id: User.where(role: User.roles.fetch("super_admin")).select(:id))
      .update_all(granted_by_id: replacement_grantor_id)
  end

  def record_transfer_audit!(destination, actor:, metadata:)
    AuditLog.record!(user: actor, organization_id: source.id, company_id: nil,
                     action: "organizations#company_transferred_out", record_type: "companies",
                     record_id: company.id, subject_name: company.name, metadata: metadata)
    AuditLog.record!(user: actor, organization_id: destination.id, company_id: company.id,
                     action: "organizations#company_transferred_in", record_type: "companies",
                     record_id: company.id, subject_name: company.name, metadata: metadata)
  end

  def existing_destination_preview
    view = PlatformEntitlements.for_organization(destination_organization)
    {
      destination_mode: EXISTING_DEMO_MODE,
      destination_organization: { id: destination_organization.id, name: destination_organization.name,
                                  demo: destination_organization.demo?, status: destination_organization.status },
      destination_enforcement_mode: view.enforcement_mode,
      destination_module_keys: view.module_keys,
      destination_primary_company: destination_organization.primary_company_id.present? ? "kept" : "set_to_company",
      reverse_transfer_possible: reverse_transfer_possible?,
      destination_client_capacity: PlatformEntitlements::Capacity.summary(view).fetch(:live_payroll_clients),
      firm_defaults: firm_default_plan.to_s,
      switches_kept_open: switches_kept_open_by_destination,
      portal_notification_events_to_move: PortalNotificationEvent.where(company_id: company.id, organization_id: source.id).count,
      warnings: existing_destination_warnings
    }
  end

  attr_reader :company, :source, :billing_profile, :destination_organization

  def home_users
    User.where(organization_id: source.id, company_id: company.id)
  end

  def moving_home_roles
    into_existing? ? EXISTING_DEMO_HOME_ROLES : NEW_ORGANIZATION_HOME_ROLES
  end

  # A demo time supervisor reaches the company through its assignment too.
  def moving_client_valid_assignments
    CompanyAssignment.active_access.where(
      company_id: company.id,
      user_id: home_users.where(role: into_existing? ? %w[client time_supervisor] : "client").select(:id)
    )
  end

  def selected_invoices
    return Invoice.none unless billing_profile

    Invoice.where(organization_id: source.id, invoice_billing_profile_id: billing_profile.id)
  end

  def source_invoices_to_unlink
    Invoice.where(organization_id: source.id, company_id: company.id)
           .where.not(id: selected_invoices.select(:id))
  end

  def selected_invoice_sessions
    InvoiceChatSession.where(organization_id: source.id, invoice_id: selected_invoices.select(:id))
  end

  def source_invoice_sessions
    InvoiceChatSession.where(organization_id: source.id, company_id: company.id)
                      .where.not(id: selected_invoice_sessions.select(:id))
  end

  def blockers
    issues = []
    issues << "Company is the source organization's primary company" if source.primary_company_id == company.id
    issues << "Source organization needs a different primary company for staff" unless source.primary_company_id && source.primary_company_id != company.id
    issues << "Selected billing profile does not belong to the source organization" if billing_profile && billing_profile.organization_id != source.id
    issues << "Resolve the company's existing financial book before transfer" if FinanceBook.where(company_id: company.id).exists?
    issues << "Company has an invoice in another organization" if Invoice.where(company_id: company.id).where.not(organization_id: source.id).exists?
    issues << "Company has an invoice assistant session in another organization" if InvoiceChatSession.where(company_id: company.id).where.not(organization_id: source.id).exists?
    issues << "Selected billing profile has invoices assigned to another company" if selected_invoices.where.not(company_id: [ nil, company.id ]).exists?
    issues << "A linked test workspace must be resolved first" if Company.where(migration_source_company_id: company.id).exists?
    issues << "Client user has assignments to other companies" if CompanyAssignment.where(user_id: home_users.where(role: moving_home_roles).select(:id)).where.not(company_id: company.id).exists?
    issues << "Unlinked invoice assistant sessions need manual assignment first" if source_invoice_sessions.where(invoice_id: nil).exists?
    issues << "Selected invoice assistant uses another recipient" if selected_invoice_sessions.joins(:invoice)
      .where("invoice_chat_sessions.invoice_recipient_id IS NOT NULL AND invoice_chat_sessions.invoice_recipient_id <> invoices.invoice_recipient_id").exists?
    issues << "Selected invoice assistant belongs to another company" if selected_invoice_sessions.where.not(company_id: [ nil, company.id ]).exists?
    issues << "Recurring invoices must be paused and resolved first" if InvoiceRecurrence.where(source_invoice_id: selected_invoices.select(:id)).exists?
    issues << "Scheduled invoice email must be cancelled or resolved first" if InvoiceSendSchedule.where(invoice_id: selected_invoices.select(:id)).exists?
    issues << "Agent-created invoice drafts need manual review before transfer" if FinanceApiRequest.where(invoice_id: selected_invoices.select(:id)).exists?
    # §7216 (#976): Tax Practice invoices and recipients, and Tax clients
    # linked to the company, never cross into another organization. A Tax
    # client link must be removed in Tax Practice first; p3.05 extends the
    # check to company-scoped Website sites.
    issues << "Selected billing profile has Tax Practice invoices" if selected_invoices.where(tax_practice_origin: true).exists?
    if InvoiceRecipient.where(id: selected_invoices.select(:invoice_recipient_id), tax_practice_origin: true).exists?
      issues << "Selected invoices bill a Tax Practice recipient"
    end
    issues << "Company is linked from Tax Practice clients or a Website site; unlink or tear down first" if company_has_tax_or_website_links?
    open_keys = organization_module_switch_keys
    if open_keys.any?
      modules = open_keys.flat_map { |key| organization_modules_for(key) }.uniq
                         .map { |key| PlatformModuleCatalog.module_definition(key)[:label] }
      switches = open_keys.map { |key| ModuleSwitch::LABELS[key] || key.split(".").last.humanize }
      reason = into_existing? ? "the destination organization doesn't include it" : "the new organization starts without it"
      issues << "Turn off switches that need #{modules.to_sentence} before transfer (#{reason}): " \
                "#{switches.join(', ')}"
    end
    issues.concat(existing_destination_blockers) if into_existing?
    issues
  end

  # Fails closed: only a demo company moves, only into another active demo
  # organization, and nothing it touches may stay behind in the source.
  def existing_destination_blockers
    issues = []
    issues << "Only a demo company (not a practice copy) can move into an existing organization" unless company.demo? && !company.practice_copy?
    issues << "Destination must be an active demo organization" unless destination_organization.demo? && destination_organization.active?
    issues << "Destination is the company's current organization" if destination_organization.id == source.id
    issues << "Invoices don't move into an existing organization; preview without a billing profile" if billing_profile
    issues << "Destination organization is at its client limit" if destination_at_client_limit?
    other_roles = home_users.where.not(role: moving_home_roles + STAFF_HOME_ROLES).distinct.pluck(:role)
    issues << "Reassign #{other_roles.sort.to_sentence} home logins before transfer" if other_roles.any?
    issues.concat(cross_organization_access_blockers)
    if EmployeeAppClerkRevocation.pending.where(company_id: company.id).exists?
      issues << "Wait for pending employee app sign-in revocations to finish"
    end
    if WorkHourClientLink.where(company_id: company.id).exists? ||
        WorkHourStaffLink.where(employee_id: Employee.where(company_id: company.id).select(:id)).exists?
      issues << "Work-hour links in the source organization point to the company; unlink them first"
    end
    issues
  end

  # Employee app links and time-only grants work only while the login and the
  # company share an organization (EmployeeLinks::Claim, Timekeeping::TimeOnly),
  # so none may span the move in either direction. Revoked links and grants
  # are history and grant nothing; a former link still opens past pay stubs.
  def cross_organization_access_blockers
    moving = home_users.where(role: moving_home_roles).select(:id)
    other_source_companies = Company.where(organization_id: source.id).where.not(id: company.id).select(:id)
    open_links = EmployeeAccountLink.where(status: %w[invited active former])
    issues = []
    on_company = open_links.where(company_id: company.id)
    staying_on_company = on_company.where.not(user_id: nil).where.not(user_id: moving)
      .or(on_company.where.not(claim_user_id: nil).where.not(claim_user_id: moving))
    issues << "Employee app links belong to logins that stay in the source organization" if staying_on_company.exists?
    on_other_companies = open_links.where(company_id: other_source_companies)
    if on_other_companies.where(user_id: moving).or(on_other_companies.where(claim_user_id: moving)).exists?
      issues << "Moving logins have employee app links to other companies in the source organization"
    end
    grants = TimekeepingTimeOnlyGrant.active
    if grants.where(company_id: company.id).where.not(user_id: moving).exists?
      issues << "Time-only grants for the company belong to logins that stay in the source organization"
    end
    if grants.where(user_id: moving).where.not(company_id: company.id).exists?
      issues << "Moving logins have time-only grants for other companies in the source organization"
    end
    issues
  end

  # Client capacity counts active live payroll clients only, so a demo
  # company never takes a slot; the check stays for any other company.
  def destination_at_client_limit?
    return false unless company.live_payroll? && company.active?

    limit = PlatformEntitlements.for_organization(destination_organization).limits["client_limit"]
    !limit.nil? && PlatformEntitlements::Capacity.active_live_payroll_client_count(destination_organization) >= limit
  end

  # Moving back runs this same path, which needs a demo destination (the
  # source) and refuses the destination's primary company.
  def reverse_transfer_possible?
    source.demo? && destination_organization.primary_company_id.present?
  end

  def existing_destination_warnings
    warnings = []
    warnings << "This transfer can't be reversed with this tool; confirm a recovery plan first" unless reverse_transfer_possible?
    DemoShapeConversion.where(company_id: company.id, organization_id: source.id, reverted_at: nil).order(:id).pluck(:id).each do |id|
      warnings << "Demo shape conversion ##{id} stays recorded under the source organization and can't be reverted after the move"
    end
    if firm_default_plan == :destination
      warnings << "The company's unpinned operating profiles will read the destination organization's firm defaults"
    end
    staff_roles = %w[admin manager accountant]
    if User.where(organization_id: destination_organization.id, role: staff_roles, active: true).exists?
      warnings << "Destination admins, managers and accountants see the company only once assigned to it"
    end
    warnings
  end

  def switches_kept_open_by_destination
    ActiveRecord::Base.uncached do
      view = PlatformEntitlements.for_organization(destination_organization)
      CompanyModuleSwitch.open.where(company_id: company.id).order(:key).pluck(:key).select do |key|
        PlatformModuleCatalog::SWITCHES.key?(key) && organization_modules_for(key).any? { |module_key| view.entitled?(module_key) }
      end
    end
  end

  # Tax client rows are invisible to Payroll scopes, so the narrow SECURITY
  # DEFINER check answers for them (TaxClientMasterGuards). A missing answer
  # blocks the transfer.
  def company_has_tax_or_website_links?
    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT company_has_tax_or_website_links(?::bigint)", company.id ])
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } != false
  end

  # Invoices move only with a selected billing profile.
  def moves_invoices?
    billing_profile.present?
  end

  def source_enforcement_mode
    PlatformEntitlements.for_organization(source).enforcement_mode
  end

  # The new organization holds no organization modules, so an open switch
  # entitled only through one of the source's (Firm Operations) would stay on
  # without a plan behind it. A switch the company's own add-on also covers
  # (Register Import) can move.
  def organization_module_switch_keys
    ActiveRecord::Base.uncached do
      company_view = PlatformEntitlements.for_company(company)
      destination_view = PlatformEntitlements.for_organization(destination_organization) if into_existing?
      CompanyModuleSwitch.open.where(company_id: company.id).order(:key).pluck(:key).select do |key|
        definition = PlatformModuleCatalog::SWITCHES[key]
        next false unless definition && organization_modules_for(key).any?
        # An existing destination that already holds the module keeps the
        # switch backed by a plan.
        next false if destination_view && organization_modules_for(key).any? { |module_key| destination_view.entitled?(module_key) }

        [ definition[:owning_module], *definition[:also_entitled_by] ]
          .none? { |module_key| PlatformModuleCatalog.scope_of(module_key) == :company && company_view.entitled?(module_key) }
      end
    end
  end

  def organization_modules_for(switch_key)
    definition = PlatformModuleCatalog.switch_definition(switch_key)
    [ definition[:owning_module], *definition[:also_entitled_by] ]
      .select { |module_key| PlatformModuleCatalog.scope_of(module_key) == :organization }
  end

  # Legacy-pinned versions never read firm defaults, so only a company with an
  # unpinned version needs the timeline.
  def firm_default_versions_to_copy
    return OrganizationConfigDefault.none unless firm_default_plan == :copy

    OrganizationConfigDefault.current.where(organization_id: source.id).order(:effective_on, :version)
  end

  # :none when nothing reads firm defaults, :copy to bring the source's
  # timeline, :destination when an existing organization keeps its own. An
  # existing organization takes a copy only while it has no firm-default
  # rows (versions are unique per organization) and no company of its own
  # that reads them, so no other company's settings change.
  def firm_default_plan
    return :none unless ClientOperatingProfile.where(company_id: company.id, legacy_pinned: false).exists?
    return :copy unless into_existing?
    return :destination if OrganizationConfigDefault.where(organization_id: destination_organization.id).exists?
    destination_companies = Company.where(organization_id: destination_organization.id).where.not(id: company.id)
    if ClientOperatingProfile.where(company_id: destination_companies.select(:id), legacy_pinned: false).exists?
      return :destination
    end

    :copy
  end

  def copy_firm_default_timeline!(destination)
    destination_user_ids = User.where(organization_id: destination.id).pluck(:id)
    firm_default_versions_to_copy.to_a.each do |row|
      OrganizationConfigDefault.create!(
        organization: destination, effective_on: row.effective_on, ends_on: row.ends_on, version: row.version,
        options: row.options, allow_historical_effective_on: true,
        # The source's reason can hold the firm's internal notes.
        reason: "Copied from the previous organization's firm defaults on company transfer (v#{row.version})",
        changed_by_id: (row.changed_by_id if destination_user_ids.include?(row.changed_by_id))
      )
    end.size
  end

  # Every firm_override row points at a source-firm template, current or
  # since removed.
  def firm_checklist_overrides
    CompanyChecklistItemOverride.where(company_id: company.id, source: "firm_override")
  end

  # Runs after home users move, so the destination's users are final.
  # Pending run items already generated from source-firm templates stay open
  # (unassigned) for in-flight pay periods; later runs no longer use them.
  def clean_up_checklists!(destination)
    destination_users = User.where(organization_id: destination.id).select(:id)
    removed = firm_checklist_overrides.delete_all
    overrides = CompanyChecklistItemOverride.where(company_id: company.id)
    overrides.update_all(organization_id: destination.id, updated_at: Time.current)
    overrides.where.not(default_assignee_id: nil).where.not(default_assignee_id: destination_users).update_all(default_assignee_id: nil)
    overrides.where.not(updated_by_id: nil).where.not(updated_by_id: destination_users).update_all(updated_by_id: nil)

    items = PayPeriodCustomChecklistItem.where(company_id: company.id)
    items.where.not(assignee_id: nil).where.not(assignee_id: destination_users).update_all(assignee_id: nil)
    # completed_by_name keeps a completed item readable.
    items.where.not(completed_by_id: nil).where.not(completed_by_id: destination_users).update_all(completed_by_id: nil)
    clear_demo_access_users!(destination_users)

    step_defaults = CompanyFulfillmentStepDefault.where(company_id: company.id)
    step_defaults.where.not(default_assignee_id: nil).where.not(default_assignee_id: destination_users).update_all(default_assignee_id: nil)
    step_defaults.where.not(updated_by_id: nil).where.not(updated_by_id: destination_users).update_all(updated_by_id: nil)

    # Step events keep their actor as append-only history; the live step
    # rows keep no user from another organization. lock_version moves so a
    # form opened before the transfer can't write the old user back.
    steps = PayPeriodFulfillmentStep.where(company_id: company.id)
    steps.where.not(assigned_to_id: nil).where.not(assigned_to_id: destination_users)
      .update_all("assigned_to_id = NULL, lock_version = lock_version + 1")
    steps.where.not(completed_by_id: nil).where.not(completed_by_id: destination_users)
      .update_all("completed_by_id = NULL, lock_version = lock_version + 1")
    removed
  end

  # A demo's approved addresses and its "Only allow listed addresses" switch
  # are keyed by company and move with it unchanged, so its logins keep
  # working. Only who added or changed them is cleared when that person
  # stays behind.
  def clear_demo_access_users!(destination_users)
    DemoEmailApproval.where(company_id: company.id).where.not(created_by_id: nil)
      .where.not(created_by_id: destination_users).update_all(created_by_id: nil, updated_at: Time.current)
    DemoAccessSetting.where(company_id: company.id).where.not(updated_by_id: nil)
      .where.not(updated_by_id: destination_users).update_all(updated_by_id: nil, updated_at: Time.current)
  end

  def transfer_invoices!(destination, destination_book:, issuer_legal_name:)
    invoice_ids = selected_invoices.pluck(:id)
    session_ids = selected_invoice_sessions.pluck(:id)
    recipient_ids = Invoice.where(id: invoice_ids).distinct.pluck(:invoice_recipient_id)

    recipient_ids.each do |recipient_id|
      recipient = InvoiceRecipient.find(recipient_id)
      used_in_source = recipient.invoices.where.not(id: invoice_ids).exists? ||
                       InvoiceChatSession.where(organization_id: source.id, invoice_recipient_id: recipient.id)
                                         .where.not(id: session_ids).exists?
      if used_in_source
        copy = recipient.dup
        copy.organization = destination
        copy.finance_book = destination_book
        copy.company = recipient.company_id == company.id ? company : nil
        copy.save!
        Invoice.where(id: invoice_ids, invoice_recipient_id: recipient.id).update_all(invoice_recipient_id: copy.id)
        InvoiceChatSession.where(id: session_ids, invoice_recipient_id: recipient.id).update_all(invoice_recipient_id: copy.id)
        recipient.update_columns(company_id: nil) if recipient.company_id == company.id
      else
        raise Conflict, "Recipient belongs to another company" if recipient.company_id && recipient.company_id != company.id

        recipient.update_columns(organization_id: destination.id, finance_book_id: destination_book.id)
      end
    end

    # Recipients used only by source invoices, including legacy company-linked
    # recipients, stay with Cornerstone after the payroll company moves.
    InvoiceRecipient.where(organization_id: source.id, company_id: company.id).update_all(company_id: nil)

    if billing_profile
      was_default = billing_profile.is_default?
      billing_profile.update_columns(organization_id: destination.id, finance_book_id: destination_book.id, is_default: true,
                                     legal_name: issuer_legal_name.strip)
      if was_default
        source.invoice_billing_profiles.where.not(id: billing_profile.id).order(:id).first&.update!(is_default: true)
      end
    end

    Invoice.where(id: invoice_ids).update_all(organization_id: destination.id, finance_book_id: destination_book.id)
    InvoiceChatSession.where(id: session_ids).update_all(organization_id: destination.id, finance_book_id: destination_book.id)
    [ InvoiceArtifact, InvoiceEvent, InvoicePayment, InvoiceCreditNote, InvoiceDelivery ].each do |model|
      model.where(invoice_id: invoice_ids).update_all(organization_id: destination.id)
    end
  end
end
