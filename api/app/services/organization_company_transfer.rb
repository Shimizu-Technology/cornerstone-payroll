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
class OrganizationCompanyTransfer
  class Conflict < StandardError; end

  ENTITLEMENT_REASON = "Company transfer: initial entitlements for the new organization"

  def initialize(company:, billing_profile: nil)
    @company = company
    @source = company.organization
    @billing_profile = billing_profile
  end

  def preview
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
      home_users_to_move: home_users.where(role: %w[client employee]).count,
      staff_home_users_to_rehome: home_users.where.not(role: %w[client employee]).count,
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

  def transfer!(name:, slug:, expected_source_organization_id:, actor:, issuer_legal_name: nil, enforcement_mode: nil)
    raise Conflict, "Source organization changed; preview again" unless source.id == expected_source_organization_id.to_i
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

      # audit_logs is append-only for payroll_app (WISP addendum G-8, #943).
      # Perform the company organization move and audit_logs rehome atomically
      # inside the SECURITY DEFINER function (which also appends an immutable
      # audit_logs#rehomed row).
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
      if preserved_assignment_ids.any?
        replacement_grantor_id = actor&.super_admin? ? actor.id : nil
        CompanyAssignment.where(id: preserved_assignment_ids)
          .where.not(granted_by_id: nil)
          .where.not(granted_by_id: User.where(role: User.roles.fetch("super_admin")).select(:id))
          .update_all(granted_by_id: replacement_grantor_id)
      end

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
      AuditLog.record!(user: actor, organization_id: source.id, company_id: nil,
                       action: "organizations#company_transferred_out", record_type: "companies",
                       record_id: company.id, subject_name: company.name, metadata: metadata)
      AuditLog.record!(user: actor, organization_id: destination.id, company_id: company.id,
                       action: "organizations#company_transferred_in", record_type: "companies",
                       record_id: company.id, subject_name: company.name, metadata: metadata)
      destination
    end
  end

  private

  attr_reader :company, :source, :billing_profile

  def home_users
    User.where(organization_id: source.id, company_id: company.id)
  end

  def moving_client_valid_assignments
    CompanyAssignment.active_access.where(
      company_id: company.id,
      user_id: home_users.where(role: "client").select(:id)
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
    issues << "Client user has assignments to other companies" if CompanyAssignment.where(user_id: home_users.where(role: %w[client employee]).select(:id)).where.not(company_id: company.id).exists?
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
      issues << "Turn off switches that need #{modules.to_sentence} before transfer (the new organization starts without it): " \
                "#{switches.join(', ')}"
    end
    issues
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
      CompanyModuleSwitch.open.where(company_id: company.id).order(:key).pluck(:key).select do |key|
        definition = PlatformModuleCatalog::SWITCHES[key]
        next false unless definition && organization_modules_for(key).any?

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
    return OrganizationConfigDefault.none unless ClientOperatingProfile.where(company_id: company.id, legacy_pinned: false).exists?

    OrganizationConfigDefault.current.where(organization_id: source.id).order(:effective_on, :version)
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
