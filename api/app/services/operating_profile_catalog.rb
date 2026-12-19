# frozen_string_literal: true

class OperatingProfileCatalog
  BOX12_PROPOSALS_OPTION = "year_end.native_box12_proposals"

  Entry = Data.define(
    :id,
    :label,
    :section,
    :storage,
    :type,
    :default,
    :allowed,
    :capability,
    :what,
    :example,
    :effect,
    :requires
  ) do
    def option?
      storage == :option
    end

    def column?
      storage == :column
    end

    def path
      id.split(".")
    end

    def deprecated?
      OperatingProfileCatalog::DEPRECATED_IDS.include?(id)
    end

    def as_json(*)
      {
        id: id,
        label: label,
        section: section,
        storage: storage.to_s,
        type: type,
        default: default,
        allowed: allowed,
        capability: capability.to_s,
        what: what,
        example: example,
        effect: effect,
        requires: requires,
        deprecated: deprecated?,
        locked_until_milestone: OperatingProfileCatalog.locked_milestone_for(self),
        managed_by_employee_app_switch: OperatingProfileCatalog::EMPLOYEE_APP_SWITCH_IDS.include?(id)
      }
    end
  end

  REQUIRED_METADATA_FIELDS = %i[
    id label section storage type default allowed capability what example effect requires
  ].freeze

  OFFERINGS = %w[payroll_service payroll_portals workforce_suite].freeze
  HOURS_SOURCES = %w[connected_app intake_adapter manual salaried_only].freeze
  REGISTERED_INTAKE_ADAPTERS = Company::PAYROLL_INTAKE_SOURCE_TYPES
  INTAKE_RULES_FORMAT = "intake_rules_format"
  TIPS_DEFAULTS = %w[paid_in_check already_paid_out].freeze
  OVERTIME_MODES = %w[source_reports weekly_split total_as_regular_warn_over_80 daily_records].freeze
  WORKWEEK_ALIGNMENTS = %w[aligned warn_if_offset].freeze
  SUPPLEMENTAL_WITHHOLDING_METHODS = %w[flat_rate aggregate].freeze
  CONFIGURABLE_REVIEW_FIRST_GROUPS = %w[profile contact address pay termination].freeze
  ALWAYS_REVIEWED_GROUPS = %w[bank w4 identity].freeze
  ALL_REVIEW_FIRST_GROUPS = (CONFIGURABLE_REVIEW_FIRST_GROUPS + ALWAYS_REVIEWED_GROUPS).freeze
  DEPRECATED_IDS = CONFIGURABLE_REVIEW_FIRST_GROUPS.map { |group| "client_portal.review_first.#{group}" }.freeze
  EMPLOYEE_LIFECYCLE_MODES = %w[approval_first client_managed].freeze
  EMPLOYEE_PORTAL_FEATURES = %w[
    stubs tax_forms profile_requests delivery_consent documents pto bank_requests w4_requests
  ].freeze
  KIND_OF_EMPLOYER_VALUES = %w[N F S T Y].freeze
  FORMER_ACCESS_YEARS_RANGE = (1..10).freeze

  LOCKED_TOGGLE_MILESTONES = {
    "employee_portal_enabled" => 4,
    "employee_portal.features.stubs" => 4,
    "employee_portal.features.tax_forms" => 4,
    "employee_portal.features.profile_requests" => 4,
    "employee_portal.features.delivery_consent" => 4,
    "employee_portal.features.documents" => 5,
    "employee_portal.features.pto" => 5,
    "employee_portal.features.bank_requests" => 4,
    "subdomain_enabled" => 4,
    "time_module_enabled" => 6
  }.freeze
  M4_TO_M6_TOGGLE_IDS = LOCKED_TOGGLE_MILESTONES.keys.freeze
  # Preferences that only take effect once their portal is on. They can be set
  # ahead of time, so they don't inherit their portal flag's milestone lock.
  MILESTONE_LOCK_EXEMPT_IDS = %w[employee_portal.former_access_years employee_portal.phone_sign_in].freeze
  PORTAL_FLAGS = %w[client_portal_enabled employee_portal_enabled].freeze
  # Stored values stay readable, but nothing acts on them, so the operating
  # profile page doesn't offer them. View-only access is how a client user is
  # kept from uploading.
  RETIRED_FROM_SCREEN_IDS = %w[client_portal.uploaders].freeze
  DORMANT_PORTAL_OPTION_IDS = %w[
    client_portal.sensitive_documents_visible employee_portal.former_access_years employee_portal.phone_sign_in
  ].freeze
  # Turned on per company from the Employee app switch (M4-9d), behind its
  # readiness checks; see EmployeeAppSwitch::KEYS.
  EMPLOYEE_APP_SWITCH_IDS = %w[
    employee_portal_enabled subdomain_enabled employee_portal.features.stubs employee_portal.features.tax_forms
    employee_portal.features.profile_requests employee_portal.features.delivery_consent employee_portal.features.w4_requests
  ].freeze

  OFFERING_PRESETS = {
    "payroll_service" => { "hours_source" => "manual", "intake_adapter" => nil, "client_portal_enabled" => false },
    "payroll_portals" => { "hours_source" => "manual", "intake_adapter" => nil, "client_portal_enabled" => true },
    "workforce_suite" => { "hours_source" => "connected_app", "intake_adapter" => nil, "client_portal_enabled" => false }
  }.freeze

  ENTRIES = [
    Entry.new(
      id: "offering",
      label: "Service offering",
      section: "core",
      storage: :column,
      type: "enum",
      default: "payroll_service",
      allowed: OFFERINGS,
      capability: :manage_client_administration,
      what: "Named service tier preset describing which Cornerstone payroll, portal, and workforce capabilities are active for this client.",
      example: "Payroll portals for a client that uploads hours in the client portal; Workforce suite for a client on a connected time app; Payroll service for a client that sends hours to Cornerstone.",
      effect: "Guides default portal and workflow posture for the client; individual switches remain explicit in the operating profile.",
      requires: [].freeze
    ),
    Entry.new(
      id: "hours_source",
      label: "Hours source",
      section: "core",
      storage: :column,
      type: "enum",
      default: "manual",
      allowed: HOURS_SOURCES,
      capability: :manage_organization,
      what: "How employee work hours enter payroll for each pay period.",
      example: "Choose Upload payroll files when regular payroll hours arrive in a file.",
      effect: "Records where payroll hours are expected to come from. Use Payroll file formats under Edit Client to enable uploads and imports.",
      requires: [].freeze
    ),
    Entry.new(
      id: "intake_adapter",
      label: "File format for these rules",
      section: "core",
      storage: :column,
      type: "nullable_enum",
      default: nil,
      allowed: REGISTERED_INTAKE_ADAPTERS,
      capability: :manage_organization,
      what: "The file format to which this profile's effective-dated tips, overtime, workweek, and required-file rules apply.",
      example: "Choose Revel hours + change workbook to set rules for that format.",
      effect: "Changes the rules used to review that format. Enable formats and choose the portal format under Edit Client → Payroll file formats.",
      requires: [ "hours_source=intake_adapter" ].freeze
    ),
    Entry.new(
      id: "client_portal_enabled",
      label: "Client portal enabled",
      section: "client_portal",
      storage: :column,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Controls whether employer managers and client office users can access the Cornerstone client portal for this company.",
      example: "On for clients who upload payroll files in the portal; off for clients who email hours directly to Cornerstone.",
      effect: "Enables client portal routes, payroll submissions, document exchange, and review workflows.",
      requires: [].freeze
    ),
    Entry.new(
      id: "employee_portal_enabled",
      label: "Employee portal enabled",
      section: "employee_portal",
      storage: :column,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Master switch for employee self-service sign-in and employee API access for this company.",
      example: "Off until the client is ready to invite employees; on once the employee app launches for them.",
      effect: "When off, this company's workers can't sign in to the employee app. Never turned on for test workspaces.",
      requires: [].freeze
    ),
    Entry.new(
      id: INTAKE_RULES_FORMAT,
      label: "File format for intake rules",
      section: "intake",
      storage: :column,
      type: "nullable_enum",
      default: "inherit",
      allowed: [ "inherit", *REGISTERED_INTAKE_ADAPTERS ].freeze,
      capability: :manage_organization,
      what: "The file format governed by these review rules.",
      example: "Select the hours workbook to configure the rules staff use to review it.",
      effect: "Applies these effective-dated intake rules to the selected file format.",
      requires: [].freeze
    ),
    Entry.new(
      id: "intake.required_sources",
      label: "Required intake source files",
      section: "intake",
      storage: :option,
      type: "nullable_string_array",
      default: nil,
      allowed: nil,
      capability: :manage_client_configuration,
      what: "Overrides which source file roles must be present (or explicitly waived) before an intake package can be applied.",
      example: "Require the Revel hours report and the change workbook together, allow a single file, or use the defaults for the file format.",
      effect: "Controls package completeness checks before staff can apply an imported payroll package.",
      requires: [ "hours_source=intake_adapter" ].freeze
    ),
    Entry.new(
      id: "tips.default",
      label: "Default tip treatment",
      section: "intake",
      storage: :option,
      type: "enum",
      default: "paid_in_check",
      allowed: TIPS_DEFAULTS,
      capability: :manage_client_configuration,
      what: "Determines whether imported reported tips default to being paid on the paycheck or marked as already paid out in cash/daily.",
      example: "Paid on the check when tips are added to payroll; Already paid out when the client pays tips in cash daily.",
      effect: "Seeds the default tips-already-paid treatment during intake normalization unless overridden on an individual row.",
      requires: [].freeze
    ),
    Entry.new(
      id: "overtime.mode",
      label: "Overtime calculation mode",
      section: "intake",
      storage: :option,
      type: "enum",
      default: "weekly_split",
      allowed: OVERTIME_MODES,
      capability: :manage_client_configuration,
      what: "How regular and overtime hours are determined from imported or recorded hours.",
      example: "Source reports when the time system already splits overtime; Weekly split for weekly hour totals; Total as regular (warn over 80 hours) for biweekly totals without a weekly split.",
      effect: "Controls whether Payroll trusts source-reported overtime or splits hours using the company's legal workweek. Note: Total as regular (warn over 80 hours) cannot detect weekly overtime when a biweekly total is 80 hours or less (for example, 45 hours in week 1 and 35 hours in week 2) unless daily or weekly hours are also supplied.",
      requires: [].freeze
    ),
    Entry.new(
      id: "workweek.alignment",
      label: "Workweek alignment policy",
      section: "intake",
      storage: :option,
      type: "enum",
      default: "aligned",
      allowed: WORKWEEK_ALIGNMENTS,
      capability: :manage_client_configuration,
      what: "Controls how intake handles a pay period whose start weekday differs from the client's saved legal workweek.",
      example: "Warn if offset when the time system splits overtime; Aligned when Payroll calculates weekly overtime itself.",
      effect: "Determines whether an offset pay period blocks weekly overtime calculation or proceeds with an explicit warning.",
      requires: [].freeze
    ),
    Entry.new(
      id: "withholding.supplemental_method",
      label: "Bonus and commission withholding",
      section: "payroll",
      storage: :option,
      type: "enum",
      default: "flat_rate",
      allowed: SUPPLEMENTAL_WITHHOLDING_METHODS,
      capability: :manage_client_configuration,
      what: "How income tax is withheld on bonus and commission runs paid separately from regular wages (IRS Pub. 15 section 7, applied to Guam territorial income tax).",
      example: "Flat supplemental rate withholds 22% of a separate bonus; Aggregate with regular pay adds the bonus to the most recent regular paycheck and withholds the difference.",
      effect: "The flat rate falls back to aggregate for an employee with no income tax withheld from regular pay this year or last. Back-pay runs always use aggregate, off-cycle tips are combined with regular pay, and 37% always applies above $1 million of supplemental wages in a year. A draft run can override this with a reason.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.employee_lifecycle_mode",
      label: "Employee lifecycle mode",
      section: "client_portal",
      storage: :option,
      type: "enum",
      default: "approval_first",
      allowed: EMPLOYEE_LIFECYCLE_MODES,
      capability: :manage_organization,
      what: "Chooses whether Cornerstone pre-approves client employee changes or client managers add, edit, terminate, and rehire directly while Cornerstone verifies afterwards.",
      example: "Cornerstone approves first by default; Client manages, Cornerstone verifies once the mode-switch checks pass.",
      effect: "With Cornerstone approves first, new hires and pay or tax changes wait for Cornerstone pre-approval. With Client manages, client managers add, edit, terminate, and rehire directly without pre-approval; incomplete setup blocks pay unless an organization admin overrides it, and Cornerstone is notified to verify changes afterwards before committing payroll.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.review_first.profile",
      label: "Review client profile edits first",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Requires Cornerstone staff approval before a client admin's employee profile changes take effect.",
      example: "true to route client edits through the staff review queue; false to allow direct edits.",
      effect: "When on, client admin profile edits wait in the staff review queue instead of applying immediately.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.review_first.contact",
      label: "Review client contact edits first",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Requires Cornerstone staff approval before a client admin's employee phone or email edits take effect.",
      example: "true for full Cornerstone review; false to let client admins update employee contact details directly.",
      effect: "Controls whether client admin contact updates enter the approval queue or apply directly.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.review_first.address",
      label: "Review client address edits first",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Requires Cornerstone staff approval before a client admin's employee mailing address edits take effect.",
      example: "true during year-end or for supervised clients; false for direct client admin address updates.",
      effect: "Controls whether client admin address updates enter the approval queue or apply directly.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.review_first.pay",
      label: "Review client pay-rate edits first",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Requires Cornerstone staff approval before a client admin's effective-dated pay-rate edits take effect.",
      example: "true when Cornerstone verifies every wage change; false when trusted client admins record effective-dated raises directly.",
      effect: "Controls whether client admin pay changes enter the approval queue before creating a new compensation version.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.review_first.termination",
      label: "Review client terminations first",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Requires Cornerstone staff approval before a client admin's employee termination request finalizes.",
      example: "true so Cornerstone reviews final paycheck timing and Guam compliance before terminating.",
      effect: "Routes client-initiated employee terminations through Cornerstone staff review.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.uploaders",
      label: "Allowed client portal uploaders",
      section: "client_portal",
      storage: :option,
      type: "uploaders",
      default: "all_client_users",
      allowed: [ "all_client_users", "user_id_array" ].freeze,
      capability: :manage_client_administration,
      what: "Specifies whether every active client portal user for this company can submit payroll files or only an explicit list of user IDs.",
      example: "Leave blank so every client user can upload, or list the user IDs of the client admins who may submit payroll files.",
      effect: "Restricts which client portal users can upload payroll packages and supporting documents.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.sensitive_documents_visible",
      label: "Sensitive documents visible to client users",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Controls whether client users see Onboarding (W-4, W-9) and Direct Deposit files in the portal's documents, messages and checklists. " \
        "Identity files stay private, on or off: the only client user who can see one is the person who uploaded it.",
      example: "Off for most clients. Turn it on only if the employer needs these files in the portal.",
      effect: "When off, client users don't see these files, except ones they uploaded themselves. It goes by the category chosen at upload, " \
        "so a file saved under another category, such as Miscellaneous, isn't hidden. Signed paper W-4 and W-9 scans have their own section and access rules.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.manager_app_access",
      label: "Manager app access",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Release gate for manager sign-up tools: printed sign-up codes, sign-up resets and login changes by this client's managers.",
      example: "Off until each manager has two-step sign-in set up and the client is ready to handle worker logins itself.",
      effect: "While off, the manager sign-up settings below do nothing and only Cornerstone prints codes, resets sign-ups and changes logins.",
      requires: [ "client_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.print_codes",
      label: "Managers can print sign-up codes",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers print an employee app sign-up code for a worker, including when they reset a sign-up to a printed code.",
      example: "On for most clients. Turn it off to keep printed codes with Cornerstone for this client.",
      effect: "Works only while Manager app access is on. The manager who printed a code can't approve the first form signed from that login.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.reset_sign_up",
      label: "Managers can reset an unfinished sign-up",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers reset a worker's employee app sign-up that hasn't been finished yet.",
      example: "On for most clients.",
      effect: "Works only while Manager app access is on. Needs a reason and the manager's own second sign-in step.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.change_login",
      label: "Managers can change a worker's login",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers start a login change for a worker who lost a phone or changed email.",
      example: "On for most clients.",
      effect: "Works only while Manager app access is on. The worker is notified at every contact on file before the new login opens.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.review_w4",
      label: "Managers can review W-4s",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers review W-4s: open the masked copy, mark one invalid, and apply one where the signing evidence allows it.",
      example: "On for most clients. Turn it off to keep W-4 review with Cornerstone for this client.",
      effect: "Works only while Form requests is on. A W-4 a manager applies appears for Cornerstone to verify before payroll is committed.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.review_w9",
      label: "Managers can review W-9s",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers review W-9s: open the masked copy, mark one invalid, and apply a signed paper W-9 or a W-9 whose signing evidence allows it.",
      example: "On for most clients. Turn it off to keep W-9 review with Cornerstone for this client.",
      effect: "Works only while Form requests is on. A W-9 a manager applies appears for Cornerstone to verify before payroll is committed.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.engage_contractor",
      label: "Managers can engage contractors",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers engage a contractor who was added before their W-9 arrived.",
      example: "On for most clients.",
      effect: "Works only while Form requests is on. A contractor a manager engages appears for Cornerstone to verify before payroll pays them.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.quarantine_w9",
      label: "Managers can quarantine a misdirected W-9",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers close a W-9 that reached the wrong person so nobody sees it again outside an incident review.",
      example: "On for most clients.",
      effect: "Works only while Form requests is on. The incident owner is notified automatically.",
      requires: [].freeze
    ),
    Entry.new(
      id: "client_portal.manager_actions.full_form_copy",
      label: "Managers can open full W-4 and W-9 copies",
      section: "client_portal",
      storage: :option,
      type: "boolean",
      default: true,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets this client's managers download the unmasked W-4 or W-9 copy for an agency or payer.",
      example: "On for most clients. Turn it off if only Cornerstone should handle full taxpayer IDs for this client.",
      effect: "Works only while Form requests is on. Each copy needs a reason and the manager's own second sign-in step, and is audited.",
      requires: [].freeze
    ),
    Entry.new(
      id: "employee_portal.features.stubs",
      label: "Employee portal: pay stubs",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows active and former employees to view and download committed pay stubs in the employee portal.",
      example: "Off until the employee app launches for this client; on once employees should see their pay stubs.",
      effect: "Shows pay stubs in the employee app when the employee app is on.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.tax_forms",
      label: "Employee portal: tax forms",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows employees to view and download posted W-2GU and 1099-NEC copies and manage electronic delivery consent.",
      example: "Off until electronic year-end forms are posted; on once they are.",
      effect: "Shows tax forms and delivery consent in the employee app when the employee app is on.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.profile_requests",
      label: "Employee portal: profile & contact change requests",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows employees to submit verified contact and address update requests through the employee portal.",
      example: "Off until the client wants employees to request contact changes; on once Cornerstone is ready to review them.",
      effect: "Gates employee-submitted contact and address change requests.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.delivery_consent",
      label: "Employee portal: electronic delivery consent",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Shows electronic-delivery consent screens for pay statements and Form W-2GU and records employee consent and withdrawals.",
      example: "Off while employees still get paper copies only; on once consent screens are turned on for a client.",
      effect: "Shows the consent screens in the employee app; paper delivery continues regardless of consent.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.documents",
      label: "Employee portal: HR documents",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows employees to access employee-visible documents and acknowledgments in the employee portal.",
      example: "Off until the client shares documents with employees; on when handbook and document distribution turns on.",
      effect: "Shows shared documents in the employee app.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.pto",
      label: "Employee portal: PTO balances & requests",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Shows employee PTO balances and enables leave requests in the employee portal.",
      example: "Off until the client sets up PTO policies; on once it has.",
      effect: "Gates employee PTO balance views and leave request submissions.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.bank_requests",
      label: "Employee portal: direct deposit bank change requests",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows employees to submit direct deposit bank account change requests subject to OTP verification and Cornerstone staff approval.",
      example: "false until SMS/OTP verification and Cornerstone bank-verification workflow are active.",
      effect: "Gates employee bank-change submissions; bank changes always require Payroll verification and staff approval.",
      requires: [ "employee_portal_enabled", "sms_provider" ].freeze
    ),
    Entry.new(
      id: "employee_portal.features.w4_requests",
      label: "Employee portal: electronic W-4 requests",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Allows employees to submit electronic W-4 withholding elections with jurat and e-signature.",
      example: "false until the W-4 go-live checks pass and an admin turns it on.",
      effect: "Gates employee electronic W-4 submission endpoints.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.former_access_years",
      label: "Former employee portal access window (years)",
      section: "employee_portal",
      storage: :option,
      type: "integer",
      default: 2,
      allowed: { min: FORMER_ACCESS_YEARS_RANGE.min, max: FORMER_ACCESS_YEARS_RANGE.max }.freeze,
      capability: :manage_client_administration,
      what: "Number of years after termination that a former employee retains read-only access to pay stubs and tax forms.",
      example: "2 years by default; any value from 1 to 10.",
      effect: "Sets how long a former employee keeps access, starting when they leave.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: "employee_portal.phone_sign_in",
      label: "Employees can sign in with a phone number",
      section: "employee_portal",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_client_administration,
      what: "Lets an employee with no email sign up and sign in to the employee app with a mobile phone number, a password and a text-message code.",
      example: "false by default; true for a restaurant whose staff often have no email. Turning it on first tries a phone sign-up on a throwaway account and stops if Clerk isn't set up for it.",
      effect: "Offers \"Use my phone number instead\" at sign-up and sign-in. Turning it off also stops existing phone logins until it is on again. Email sign-in keeps working.",
      requires: [ "employee_portal_enabled" ].freeze
    ),
    Entry.new(
      id: PaydayRule::RULE_SETTING,
      label: "If payday falls on a weekend or bank holiday",
      section: "payday",
      storage: :option,
      type: "enum",
      default: PaydayRule::DEFAULT_RULE,
      allowed: PaydayRule::RULES,
      capability: :manage_client_configuration,
      what: "Moves a scheduled payday that falls on a weekend or bank holiday. keep_in_calendar_year pays the business day before, " \
        "unless that moves the payday into the prior calendar year; then it pays the business day after if that is still within " \
        "7 days of the period end (22 GCA § 3201), and otherwise asks staff to confirm the year change. A payday never changes " \
        "calendar year without staff confirming it.",
      example: "keep_in_calendar_year (recommended default, Dec 7, 2026); no_shift keeps the scheduled date, as before this setting.",
      effect: "Sets the pay date proposed for new pay periods and payday edits. Existing pay periods keep their stored pay dates. " \
        "Companies that existed before this setting keep scheduled dates (no_shift) until staff choose a rule for them; " \
        "companies added later follow the firm default, or keep_in_calendar_year.",
      requires: [].freeze
    ),
    Entry.new(
      id: PaydayRule::CALENDAR_SETTING,
      label: "Bank closure calendar for paydays",
      section: "payday",
      storage: :option,
      type: "enum",
      default: BankingCalendar::DEFAULT_CALENDAR,
      allowed: BankingCalendar::CALENDARS,
      capability: :manage_client_configuration,
      what: "Which days count as bank closures for paydays. fed_and_guam closes on Federal Reserve holidays and Guam legal holidays " \
        "(Liberation Day, All Souls' Day, Our Lady of Camarin Day, Guam History and CHamoru Heritage Day, and Guam's observed " \
        "Fridays). fed_only closes on Federal Reserve holidays only; the Federal Reserve is open the Friday before a Saturday holiday.",
      example: "fed_and_guam (default) unless the client's bank posts deposits on Guam-only holidays.",
      effect: "Decides which scheduled paydays the payday rule moves.",
      requires: [].freeze
    ),
    Entry.new(
      id: "year_end.kind_of_employer",
      label: "Year-end kind of employer (W-3SS / EFW2)",
      section: "year_end",
      storage: :option,
      type: "enum",
      default: "N",
      allowed: KIND_OF_EMPLOYER_VALUES,
      capability: :manage_filing_review,
      what: "SSA / Guam DRT Kind of Employer code reported on W-3SS and EFW2 filings.",
      example: "N (None apply) for standard private employers; F (Federal), S (State/local), T (501c non-govt), Y (State/local 501c).",
      effect: "Populates the Kind of Employer code on year-end W-2GU / W-3SS filings.",
      requires: [].freeze
    ),
    Entry.new(
      id: "year_end.contact.name",
      label: "Year-end filing contact name",
      section: "year_end",
      storage: :option,
      type: "nullable_string",
      default: nil,
      allowed: nil,
      capability: :manage_filing_review,
      what: "Contact person name listed on year-end W-2GU / 1099-NEC employer filing records.",
      example: "Jane Cruz",
      effect: "Populates the employer contact name on year-end transmittals and electronic filing headers.",
      requires: [].freeze
    ),
    Entry.new(
      id: "year_end.contact.phone",
      label: "Year-end filing contact phone",
      section: "year_end",
      storage: :option,
      type: "nullable_string",
      default: nil,
      allowed: nil,
      capability: :manage_filing_review,
      what: "Contact phone number listed on year-end employer filing records.",
      example: "671-555-1234",
      effect: "Populates the employer contact phone number on year-end transmittals and electronic filing headers.",
      requires: [].freeze
    ),
    Entry.new(
      id: BOX12_PROPOSALS_OPTION,
      label: "Draft 2027 tips and overtime proposals",
      section: "year_end",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_filing_review,
      what: "Shows draft Box 12 tips and overtime amounts in year-end review for eligible native 2027 paychecks.",
      example: "Enable for a client after confirming FLSA coverage, tip sources, and Guam reporting treatment.",
      effect: "Staff can copy the suggested amounts into a review and edit them before saving.",
      requires: [].freeze
    ),
    Entry.new(
      id: "year_end.contact.email",
      label: "Year-end filing contact email",
      section: "year_end",
      storage: :option,
      type: "nullable_string",
      default: nil,
      allowed: nil,
      capability: :manage_filing_review,
      what: "Contact email address listed on year-end employer filing records.",
      example: "payroll@example.com",
      effect: "Populates the employer contact email address on year-end transmittals and electronic filing headers.",
      requires: [].freeze
    ),
    Entry.new(
      id: "subdomain_enabled",
      label: "Company web address for the employee app",
      section: "platform",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_organization,
      what: "Enables the client's branded subdomain for its employee app sign-in page.",
      example: "Off until the client's branded employee app address is ready; on once employees should sign in there.",
      effect: "When off, the branded address isn't available and employees use the standard sign-in page. Never turned on for test workspaces.",
      requires: [].freeze
    ),
    Entry.new(
      id: "time_module_enabled",
      label: "Built-in time tracking module enabled",
      section: "platform",
      storage: :option,
      type: "boolean",
      default: false,
      allowed: [ true, false ].freeze,
      capability: :manage_organization,
      what: "Enables the platform's built-in clock-in, kiosk, schedule, and time-approval module for this company.",
      example: "Off for clients on another time system; on when a client adopts the platform time module.",
      effect: "Activates platform time-tracking features for this company.",
      requires: [].freeze
    )
  ].freeze

  # Settings a profile version leaves unset until staff choose them for the
  # client. Unset reads through ClientOperatingProfile#option_value: the
  # company's stored baseline (no_shift for every company that predates the
  # setting), else the firm default, else the platform default. A save that
  # doesn't change an unset value leaves it unset, so it keeps following them.
  FOLLOWS_DEFAULT_IDS = [ PaydayRule::RULE_SETTING ].freeze

  BY_ID = ENTRIES.index_by(&:id).freeze
  COLUMN_ENTRIES = ENTRIES.select(&:column?).freeze
  OPTION_ENTRIES = ENTRIES.select(&:option?).freeze
  OPTION_BY_ID = OPTION_ENTRIES.index_by(&:id).freeze
  WORKBOOK_DEFAULT_KEYS = %w[overtime.mode workweek.alignment].freeze
  WORKBOOK_DEFAULTS_MARKER = "inherit_workbook_schedule_defaults"

  # Precomputed nested tree of valid option groups and leaf entries so validation
  # rejects both unknown top-level/nested keys and structural mismatches.
  OPTION_TREE = begin
    tree = {}
    OPTION_ENTRIES.each do |entry|
      cursor = tree
      entry.path[0...-1].each do |segment|
        cursor[segment] ||= {}
        cursor = cursor[segment]
      end
      cursor[entry.path.last] = entry
    end
    tree.freeze
  end

  class << self
    def entries
      ENTRIES
    end

    def option_entries
      OPTION_ENTRIES
    end

    def column_entries
      COLUMN_ENTRIES
    end

    def ids
      BY_ID.keys
    end

    def option_ids
      OPTION_BY_ID.keys
    end

    def column_ids
      COLUMN_ENTRIES.map(&:id)
    end

    def registered_intake_adapters
      PayrollIntake::Registry.keys
    end

    def find(id)
      BY_ID[id.to_s]
    end

    def fetch(id)
      BY_ID.fetch(id.to_s)
    end

    def default_for(id)
      deep_dup_value(fetch(id).default)
    end

    def locked_default_for(id)
      entry = find(id)
      entry ? deep_dup_value(entry.default) : nil
    end

    def default_options
      result = {}
      OPTION_ENTRIES.each do |entry|
        # Leave the opt-in absent from existing and legacy profiles while it is off.
        next if entry.id == BOX12_PROPOSALS_OPTION
        next if FOLLOWS_DEFAULT_IDS.include?(entry.id)

        write_nested_value(result, entry.path, deep_dup_value(entry.default))
      end
      result
    end

    def resolve_options(raw_options)
      resolved = default_options
      raw_options = {} unless raw_options.is_a?(Hash)

      OPTION_ENTRIES.each do |entry|
        found, value = fetch_nested_value(raw_options, entry.path)
        write_nested_value(resolved, entry.path, deep_dup_value(value)) if found
      end
      resolved
    end

    def option_value(raw_options, id)
      entry = OPTION_BY_ID.fetch(id.to_s)
      if raw_options.is_a?(Hash)
        found, value = fetch_nested_value(raw_options, entry.path)
        return deep_dup_value(value) if found
      end
      deep_dup_value(entry.default)
    end

    def option_stored?(raw_options, id)
      raw_options.is_a?(Hash) && fetch_nested_value(raw_options, OPTION_BY_ID.fetch(id.to_s).path).first
    end

    # Writes one option into raw stored options, leaving the rest as stored.
    def write_option(raw_options, id, value)
      write_nested_value(raw_options, OPTION_BY_ID.fetch(id.to_s).path, value)
    end

    # default_on: the date an unset follows-default setting resolves on (its
    # firm default is dated), so two versions compared on one date agree.
    def values_for(profile, on: profile.effective_on, default_on: on)
      options = profile.inherits_legacy_workbook_defaults? ? profile.resolved_options(on: on) : profile.options
      ENTRIES.to_h do |entry|
        value = if entry.column? then profile.public_send(entry.id)
        elsif FOLLOWS_DEFAULT_IDS.include?(entry.id) then profile.option_value(entry.id, on: default_on)
        else option_value(options, entry.id)
        end
        [ entry.id, value ]
      end
    end

    # previous: the version the values start from. A follows-default setting
    # it left unset stays unset when the values keep what it resolved to,
    # unless the new version makes it an explicit override (explicit_keys):
    # an override stores its value, so it no longer tracks firm defaults.
    def attributes_from(values, inherit_workbook_defaults: false, previous: nil, before: nil, explicit_keys: [])
      columns = values.slice(*column_ids)
      options = {}
      OPTION_ENTRIES.each do |entry|
        value = values.fetch(entry.id)
        next if entry.id == BOX12_PROPOSALS_OPTION && value == false
        next if FOLLOWS_DEFAULT_IDS.include?(entry.id) && previous && before && !Array(explicit_keys).include?(entry.id) &&
          !option_stored?(previous.options, entry.id) && before[entry.id] == value

        write_nested_value(options, entry.path, value)
      end
      options = inherited_workbook_options(options) if inherit_workbook_defaults
      columns.merge("options" => options).symbolize_keys
    end

    def inherited_workbook_options(options)
      options.except("overtime", "workweek").merge(WORKBOOK_DEFAULTS_MARKER => true)
    end

    # before: the values the change starts from. A portal setting it already
    # held stays dormant when its portal turns off.
    def change_errors(values, before: nil)
      errors = ENTRIES.flat_map do |entry|
        value = values.fetch(entry.id)

        if entry.type.in?(%w[boolean enum nullable_enum]) && !entry.allowed.include?(value) &&
            !(entry.type == "nullable_enum" && value.nil?)
          next [ "#{entry.label} has an invalid value." ]
        end

        # Defaults can be stored while a parent feature is off. They remain
        # dormant until its prerequisites are met.
        next [] if value == entry.default

        entry.requires.filter_map do |requirement|
          prerequisite, expected = requirement.split("=", 2)
          next if values[prerequisite] == (expected || true)
          next if PORTAL_FLAGS.include?(prerequisite) && dormant_portal_value?(entry, value, before)
          next if entry.id == "intake.required_sources" && values[INTAKE_RULES_FORMAT].in?(REGISTERED_INTAKE_ADAPTERS)

          label = find(prerequisite)&.label || prerequisite
          "#{entry.label} requires #{[ label, expected ].compact.join(' = ')}."
        end
      end
      if errors.empty? && incompatible_workweek_alignment?(values.fetch("overtime.mode"), values.fetch("workweek.alignment"))
        errors << "Warn if offset requires Source reports. Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned."
      end
      errors
    end

    def validate_options(raw_options, intake_adapter: nil)
      return [ "must be a JSON object" ] unless raw_options.is_a?(Hash)

      if raw_options.key?(WORKBOOK_DEFAULTS_MARKER)
        if intake_adapter != "cornerstone_workbook" || raw_options[WORKBOOK_DEFAULTS_MARKER] != true ||
            raw_options.key?("overtime") || raw_options.key?("workweek")
          return [ "workbook schedule defaults require a workbook profile without saved overtime or workweek settings" ]
        end
        raw_options = raw_options.except(WORKBOOK_DEFAULTS_MARKER)
      end
      errors = []
      validate_node(raw_options, OPTION_TREE, [], errors, intake_adapter: intake_adapter)
      if errors.empty?
        resolved_overtime = option_value(raw_options, "overtime.mode")
        resolved_alignment = option_value(raw_options, "workweek.alignment")
        if incompatible_workweek_alignment?(resolved_overtime, resolved_alignment)
          errors << "option 'workweek.alignment' cannot be 'warn_if_offset' when option 'overtime.mode' is '#{resolved_overtime}' " \
                    "(computed overtime requires aligned 7-day workweeks per 29 CFR 778.104)"
        end
      end
      errors
    end

    def locked_milestone_for(entry)
      milestones = [ LOCKED_TOGGLE_MILESTONES[entry.id] ]
      unless MILESTONE_LOCK_EXEMPT_IDS.include?(entry.id)
        entry.requires.each do |requirement|
          milestones << LOCKED_TOGGLE_MILESTONES[requirement.split("=", 2).first]
        end
      end
      milestones.compact.max
    end

    def locked_keys
      ENTRIES.select { |entry| locked_milestone_for(entry) }.map(&:id)
    end

    def editable_keys_for(user:, company:)
      return [] unless user && company
      return [] if company.test_workspace_read_only?

      ENTRIES.filter_map do |entry|
        next unless StaffRolePolicy.allowed?(user, entry.capability, company: company)
        next unless TestWorkspaceAccessPolicy.allowed?(
          user: user,
          company: company,
          request_method: "PATCH",
          capability: entry.capability
        )

        entry.id
      end
    end

    def serialize
      ENTRIES.reject { |entry| RETIRED_FROM_SCREEN_IDS.include?(entry.id) }.map(&:as_json)
    end

    private

    # Employee app switches and forthcoming portal features still need their
    # master switch; they turn off with it.
    def dormant_portal_value?(entry, value, before)
      return true if DORMANT_PORTAL_OPTION_IDS.include?(entry.id)
      return false if EMPLOYEE_APP_SWITCH_IDS.include?(entry.id) || M4_TO_M6_TOGGLE_IDS.include?(entry.id)

      before.is_a?(Hash) && before.key?(entry.id) && before[entry.id] == value
    end

    def incompatible_workweek_alignment?(overtime, alignment)
      alignment == "warn_if_offset" && overtime != "source_reports"
    end

    def validate_node(node, schema, prefix, errors, intake_adapter:)
      node.each do |raw_key, value|
        key = raw_key.to_s
        path = prefix + [ key ]
        dotted = path.join(".")

        unless schema.key?(key)
          errors << "contains unknown option key '#{dotted}'"
          next
        end

        spec = schema.fetch(key)
        if spec.is_a?(Entry)
          validate_entry_value(spec, value, errors, intake_adapter: intake_adapter)
        elsif value.is_a?(Hash)
          validate_node(value, spec, path, errors, intake_adapter: intake_adapter)
        else
          errors << "option group '#{dotted}' must be a JSON object"
        end
      end
    end

    def validate_entry_value(entry, value, errors, intake_adapter:)
      case entry.type
      when "boolean"
        unless value == true || value == false
          errors << "option '#{entry.id}' must be a boolean"
        end
      when "enum"
        unless value.is_a?(String) && entry.allowed.include?(value)
          errors << "option '#{entry.id}' must be one of: #{entry.allowed.join(', ')}"
        end
      when "integer"
        min = entry.allowed.fetch(:min)
        max = entry.allowed.fetch(:max)
        unless value.is_a?(Integer) && value >= min && value <= max
          errors << "option '#{entry.id}' must be an integer between #{min} and #{max}"
        end
      when "nullable_string"
        unless value.nil? || value.is_a?(String)
          errors << "option '#{entry.id}' must be a string or null"
        end
      when "nullable_string_array"
        validate_required_sources(entry, value, errors, intake_adapter: intake_adapter)
      when "uploaders"
        validate_uploaders(entry, value, errors)
      else
        errors << "option '#{entry.id}' has unsupported catalog type '#{entry.type}'"
      end
    end

    def validate_required_sources(entry, value, errors, intake_adapter:)
      return if value.nil?

      unless value.is_a?(Array) && value.all? { |item| item.is_a?(String) && item.present? }
        errors << "option '#{entry.id}' must be null or an array of source role strings"
        return
      end

      if intake_adapter.blank?
        return if value.empty?

        errors << "option '#{entry.id}' cannot specify source roles without an intake_adapter"
        return
      end

      known_roles = PayrollIntake::SourceCompleteness.roles_for(intake_adapter).keys
      unknown = value - known_roles
      return if unknown.empty?

      errors << "option '#{entry.id}' lists unknown #{intake_adapter} source role(s): #{unknown.join(', ')}"
    end

    def validate_uploaders(entry, value, errors)
      return if value == "all_client_users"
      return if value.is_a?(Array) && value.all? { |item| item.is_a?(Integer) && item.positive? }

      errors << "option '#{entry.id}' must be 'all_client_users' or an array of positive user IDs"
    end

    def fetch_nested_value(hash, path)
      cursor = hash
      path.each_with_index do |segment, index|
        return [ false, nil ] unless cursor.is_a?(Hash)

        if cursor.key?(segment)
          value = cursor[segment]
        elsif cursor.key?(segment.to_sym)
          value = cursor[segment.to_sym]
        else
          return [ false, nil ]
        end

        return [ true, value ] if index == path.length - 1

        cursor = value
      end
      [ false, nil ]
    end

    def write_nested_value(hash, path, value)
      cursor = hash
      path[0...-1].each do |segment|
        cursor[segment] ||= {}
        cursor = cursor[segment]
      end
      cursor[path.last] = value
    end

    def deep_dup_value(value)
      case value
      when Hash
        value.transform_values { |item| deep_dup_value(item) }
      when Array
        value.map { |item| deep_dup_value(item) }
      when String
        value.dup
      else
        value
      end
    end
  end
end
