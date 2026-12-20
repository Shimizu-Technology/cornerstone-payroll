# frozen_string_literal: true

require "tmpdir"

module DemoCompany
  # Seeds the two permanent demo employers from DemoCompany::Roster.
  #
  # Harbor Finch Kitchen starts the way a real migrated client does: its
  # January–July 2026 QuickBooks history is imported, prepared, applied,
  # verified, reviewed, locked and bridged into YTD through the real services,
  # and only then does native payroll run from the August 7 payday. Harbor
  # Finch Catering is native-only. Native periods run through the real
  # calculator and are committed through the normal lifecycle.
  #
  # Safe to run again (a finished run is a no-op), safe if interrupted (each
  # step and period resumes), and serialized per organization. It writes only
  # to demo companies, creates no logins, sends no email and leaves every
  # employee-app switch off. Inside an enforced organization each demo
  # employer gets the demo plan (Entitlements) before anything is seeded.
  #
  # Every Kitchen and Catering worker gets a timekeeping clock subject before
  # the first native period is approved, so approval and commit record the
  # time seal (PayrollSourceFreshness). Clock records made later, by a
  # timekeeping walkthrough, then leave the committed runs releasable instead
  # of putting their payments on the "unsealed" hold.
  class Seed
    class Refused < StandardError; end

    Result = Data.define(:companies, :employees_created, :periods_committed, :periods_skipped, :quickbooks_imported)

    COMPANIES = [
      {
        key: Roster::KITCHEN, name: "Harbor Finch Kitchen", slug: "harborfinch",
        # The 07 EIN prefix is never issued, so the number can't collide with a real employer.
        profile: Roster::KITCHEN_ADDRESS.merge(
          ein: "07-2026101", phone: "(671) 555-0140", email: "office@harborfinch.example",
          filing_contact_name: Roster::CLIENT_MANAGER_LABEL, historical_payroll_enabled: true
        ),
        bank: { bank_name: Roster::BANK_NAME, bank_address: Roster::BANK_ADDRESS },
        branding: { "display_name" => "Harbor Finch Kitchen", "primary_color" => "#1F4E5F", "accent_color" => "#E3A857" },
        help: [ { name: Roster::CLIENT_MANAGER_LABEL, role: "General manager", phone: "(671) 555-0141", email: "manager@harborfinch.example" },
                { name: "Front office", role: "Payroll questions", phone: "(671) 555-0142", email: "office@harborfinch.example" } ],
        departments: [ "Kitchen", "Front of house", "Office" ]
      },
      {
        key: Roster::CATERING, name: "Harbor Finch Catering", slug: "harborfinch-catering",
        profile: Roster::CATERING_ADDRESS.merge(
          ein: "07-2026102", phone: "(671) 555-0150", email: "events@harborfinch-catering.example",
          filing_contact_name: Roster::CLIENT_MANAGER_LABEL
        ),
        bank: { bank_name: Roster::BANK_NAME, bank_address: Roster::BANK_ADDRESS },
        branding: { "display_name" => "Harbor Finch Catering", "primary_color" => "#2E5E4E", "accent_color" => "#F2C14E" },
        help: [ { name: "Events desk", role: "Scheduling and pay", phone: "(671) 555-0151", email: "events@harborfinch-catering.example" } ],
        departments: [ "Events" ]
      }
    ].freeze

    LIFECYCLE_COMPANY = {
      key: Roster::MARKET, name: "Harbor Finch Market", slug: "harborfinch-market",
      profile: Roster::MARKET_ADDRESS.merge(
        ein: "07-2026103", phone: "(671) 555-0160", email: "office@harborfinch-market.example",
        filing_contact_name: Roster::CLIENT_MANAGER_LABEL
      ),
      bank: { bank_name: Roster::BANK_NAME, bank_address: Roster::BANK_ADDRESS },
      branding: { "display_name" => "Harbor Finch Market", "primary_color" => "#244D61", "accent_color" => "#D98E32" },
      help: [ { name: Roster::CLIENT_MANAGER_LABEL, role: "Store manager", phone: "(671) 555-0161", email: "manager@harborfinch-market.example" } ],
      departments: [ "Retail", "Operations", "Office" ]
    }.freeze

    # Saved explicitly, so both break paths stay testable on the demo
    # employers whatever the default offering becomes.
    DEMO_BREAK_TYPES = %w[paid_rest unpaid_meal].freeze

    REVIEW_NOTE = "Verified against the retained QuickBooks employee setup and the client's hiring records."
    # Fixed 64-bit base for the per-organization seed lock, distinct from the
    # other DedicatedAdvisoryLock bases.
    LOCK_KEY_BASE = 4_200_000_000_000_000_000

    def initialize(organization:, actor:, include_lifecycle_showcase: false)
      @organization = organization
      @actor = actor
      @include_lifecycle_showcase = include_lifecycle_showcase
      @employees_created = 0
      @periods_committed = 0
      @periods_skipped = 0
      @quickbooks_imported = false
    end

    # Organization-level reads and company creation run as system; each
    # company's own writes run in that company's scope. Scopes never nest.
    def call
      with_organization_lock do
        companies = system_scope do
          authorize!
          COMPANIES.map { |spec| ensure_company!(spec) }
        end
        companies.each { |company| company_scope(company) { apply_company_profile!(company) } }
        kitchen = companies.find { |company| fixture_key(company) == Roster::KITCHEN }
        company_scope(kitchen) do
          seed_quickbooks_history!(kitchen)
          Timekeeping::KioskSettings.ensure_demo_pin_only!(kitchen)
        end
        companies.each { |company| company_scope(company) { ensure_demo_break_types!(company) } }
        companies.each { |company| company_scope(company) { seed_native_payroll!(company) } }
        if @include_lifecycle_showcase
          market = system_scope { ensure_company!(LIFECYCLE_COMPANY) }
          company_scope(market) do
            apply_company_profile!(market)
            seed_lifecycle_showcase!(market)
          end
          companies << market
        end
        Result.new(companies: companies, employees_created: @employees_created, periods_committed: @periods_committed,
          periods_skipped: @periods_skipped, quickbooks_imported: @quickbooks_imported)
      end
    end

    private

    attr_reader :organization, :actor

    def authorize!
      allowed = organization.present? && actor&.organization_admin? && actor.payroll_access_allowed? &&
        actor.organization_id == organization.id && StaffRolePolicy.allowed?(actor, :manage_organization)
      raise Refused, "An organization administrator is required" unless allowed
    end

    # One run per organization at a time; a second concurrent run is refused.
    # The lock lives on its own connection, so it is safe under transaction
    # pooling and always released when the block ends, even on an error.
    def with_organization_lock(&)
      DedicatedAdvisoryLock.with_lock(LOCK_KEY_BASE + Integer(organization.id), wait_seconds: 0, &)
    rescue DedicatedAdvisoryLock::Unavailable
      raise Refused, "Another seed run is in progress for this organization"
    end

    # Enters a scope only when none is active (the DemoOutbound pattern).
    def system_scope(&)
      TenantScope.current ? yield : TenantScope.as_system(reason: "Seed the demo employers", &)
    end

    def company_scope(company, &)
      TenantScope.current ? yield : TenantScope.with_company(company.id, &)
    end

    def fixture_key(company) = company.test_workspace_manifest["demo_fixture_key"]

    def find_company(spec)
      Company.where(organization_id: organization.id).where("test_workspace_manifest ->> 'demo_fixture_key' = ?", spec[:key]).first
    end

    def ensure_company!(spec)
      company = find_company(spec)
      if company.nil?
        if Company.where("lower(subdomain_slug) = ?", spec[:slug]).exists?
          raise Refused, "The #{spec[:slug]} address belongs to another company"
        end

        begin
          company = Create.new(organization: organization, actor: actor, name: spec[:name], fixture_key: spec[:key], profile: spec[:profile]).call
        rescue ActiveRecord::RecordNotUnique, ArgumentError => error
          # A concurrent run created it first: use that one.
          company = find_company(spec) || raise(error)
        end
      end
      demo!(company)
      Entitlements.ensure!(company, actor: actor)
      company
    end

    def apply_company_profile!(company)
      spec = spec_for(company)
      company.with_lock do
        demo!(company)
        # Fill only what is still blank, so later edits by testers survive.
        updates = spec[:bank].reject { |field, _| company.public_send(field).present? }
        updates[:subdomain_slug] = spec[:slug] if company.subdomain_slug.blank?
        updates[:branding] = spec[:branding] if company.branding.blank?
        updates[:historical_payroll_enabled] = true if spec.dig(:profile, :historical_payroll_enabled) && !company.historical_payroll_enabled?
        company.update!(updates) if updates.any?
        if company.help_contacts.none?
          spec[:help].each_with_index { |contact, index| company.help_contacts.create!(contact.merge(position: index + 1)) }
        end
      end
      company
    end

    # Every write is preceded by this check, so a live company is never touched.
    def demo!(company)
      raise Refused, "Refusing to seed #{company.name}: it is not a demo company" unless company.reload.demo?
    end

    def spec_for(company) = (COMPANIES + [ LIFECYCLE_COMPANY ]).find { |entry| entry[:key] == fixture_key(company) }

    def departments_for(company)
      spec_for(company)[:departments].index_with { |name| Department.find_or_create_by!(company: company, name: name) }
    end

    # -- QuickBooks history (Kitchen) ------------------------------------------

    def seed_quickbooks_history!(company)
      demo!(company)
      begin
        batch = HistoricalImportBatch.where(company: company, source_system: "quickbooks_online").where.not(status: %w[failed reversed]).order(:id).last
        return if batch&.locked? && batch.historical_ytd_bridges.where(status: "applied").exists?

        batch ||= Dir.mktmpdir("harbor-finch-quickbooks") do |dir|
          files = QuickbooksSample.new(output_dir: dir).call.files
          QuickbooksHistory::ImportService.new(company: company, files: files, actor: actor).call.batch
        end
        @quickbooks_imported = true
        prepare_employees_from_quickbooks!(company, batch)

        lifecycle = QuickbooksHistory::LifecycleService.new(batch: batch.reload, actor: actor)
        lifecycle.apply!(acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT) if batch.previewed?
        approve_cutover!(batch.reload) unless batch.reload.locked?
        lifecycle.lock! unless batch.reload.locked?
        activate_ytd_bridge!(batch.reload)
      end
    end

    def prepare_employees_from_quickbooks!(company, batch)
      bootstrap = batch.historical_client_bootstrap
      unless bootstrap&.applied?
        bootstrap = QuickbooksHistory::ClientBootstrapPreviewService.new(batch: batch, actor: actor).call
        # The W-4 elections take effect from the start of the history, so the
        # seeded native payroll (which follows it) can use them.
        QuickbooksHistory::ClientBootstrapApplyService.new(bootstrap: bootstrap, actor: actor,
          acknowledgement: QuickbooksHistory::ClientBootstrapApplyService::ACKNOWLEDGEMENT,
          w4_effective_on: Roster::CALENDAR_ANCHOR).call
      end

      departments = departments_for(company)
      Roster.people_for(company_key(company)).select { |person| person[:quickbooks] }.each do |person|
        employee = find_employee(company, person) || raise(ActiveRecord::RecordNotFound, "Missing QuickBooks employee #{person[:key]}")
        complete_profile!(employee, person, departments.fetch(person[:dept]))
        resolve_setup_reviews!(employee, person)
      end
    end

    def approve_cutover!(batch)
      verification = QuickbooksHistory::CutoverVerificationService.new(batch: batch, actor: actor).call
      raise Refused, "The QuickBooks history did not verify: #{Array(verification.review&.evidence&.dig('exceptions')).size} exception(s)" unless verification.passed

      review = verification.review
      return if review.approved?

      service = QuickbooksHistory::CutoverReviewService.new(review: review, actor: actor)
      service.save!(
        exception_dispositions: Array(review.evidence["exceptions"]).to_h { |exception| [ exception.fetch("key"), "Reviewed against the retained QuickBooks reports." ] },
        attestations: HistoricalImportCutoverReview::ATTESTATIONS.keys.index_with(true),
        approval_notes: "QuickBooks January–July 2026 history reconciled to its Tax and Wage Summaries."
      )
      service.approve!(acknowledgement: HistoricalImportCutoverReview::APPROVAL_ACKNOWLEDGEMENT)
    end

    def activate_ytd_bridge!(batch)
      return if batch.historical_ytd_bridges.where(status: "applied").exists?

      bridge = QuickbooksHistory::YtdBridgePreviewService.new(batch: batch, actor: actor).call
      QuickbooksHistory::YtdBridgeApplyService.new(bridge: bridge, actor: actor,
        acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT).call
    end

    def resolve_setup_reviews!(employee, person)
      employee.reload
      Array(employee.configuration_review_items).map { |item| item["code"] }.uniq.each do |code|
        EmployeeConfigurationReviewService.new(employee: employee.reload, actor: actor).resolve!(
          code: code, resolution_note: REVIEW_NOTE, acknowledgement: EmployeeConfigurationReviewService::ACKNOWLEDGEMENT,
          source_reference: "QuickBooks employee details, #{person[:first]} #{person[:last]}", effective_on: person[:hire_date]
        )
      end
    end

    # -- People ----------------------------------------------------------------

    def company_key(company) = fixture_key(company)

    # Matches strictly by the deterministic fictional SSN so a rerun stays
    # idempotent and never collides with a custom employee sharing a name.
    def find_employee(company, person)
      Employee.find_by(company: company, ssn_encrypted: Roster.ssn_variants(person))
    end

    # Fills the fields the employee app and payroll need, without overwriting
    # anything a tester has since changed.
    def complete_profile!(employee, person, department)
      fill = {
        department: employee.department || department,
        date_of_birth: employee.date_of_birth || person[:dob],
        phone: employee.phone.presence || person[:phone],
        hire_date: employee.hire_date || person[:hire_date],
        payment_delivery_method: employee.payment_delivery_method.presence || person[:delivery],
        bank_routing_number_encrypted: employee.bank_routing_number_encrypted.presence || person[:routing],
        bank_account_number_encrypted: employee.bank_account_number_encrypted.presence || person[:account],
        address_line1: employee.address_line1.presence || Roster.address_line1_for(person),
        city: employee.city.presence || Roster::EMPLOYEE_CITY,
        state: employee.state.presence || Roster::EMPLOYEE_STATE,
        zip: employee.zip.presence || Roster::EMPLOYEE_ZIP
      }
      employee.update!(fill.select { |field, value| employee.public_send(field) != value })
    end

    def ensure_native_employee!(company, department, person)
      existing = find_employee(company, person)
      if existing
        # Repairs a run that stopped between the employee and its election.
        create_initial_w4_election!(existing) unless existing.employee_w4_elections.exists?
        return existing
      end

      salary = person[:type] == "salary"
      # The employee and its initial W-4 election are saved together.
      employee = ApplicationRecord.transaction do
        Employee.create!(
        company: company, department: department, first_name: person[:first], last_name: person[:last],
        email: nil, ssn_encrypted: person[:ssn], employment_type: salary ? "salary" : "hourly",
        salary_type: "annual", pay_rate: person[:rate], pay_frequency: "biweekly", status: "active",
        filing_status: "single", allowances: 0, w4_effective_on: person[:hire_date], hire_date: person[:hire_date],
        date_of_birth: person[:dob], phone: person[:phone], payment_delivery_method: person[:delivery],
        bank_routing_number_encrypted: person[:routing], bank_account_number_encrypted: person[:account],
        address_line1: Roster.address_line1_for(person), city: Roster::EMPLOYEE_CITY,
        state: Roster::EMPLOYEE_STATE, zip: Roster::EMPLOYEE_ZIP
        ).tap { |created| create_initial_w4_election!(created) }
      end
      @employees_created += 1
      employee
    end

    def create_initial_w4_election!(employee)
      EmployeeW4ElectionChangeService.new(
        employee: employee,
        attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) },
        actor: actor, source: "employee_creation", reason: "Initial W-4 election"
      ).call!
    end

    # A fixed uniform deduction for one tipped server, set up once.
    def ensure_deduction!(company, employee, person)
      return unless person[:uniform_deduction]

      definition = company.payroll_field_definitions.find_by(name: "Uniform") || company.payroll_field_definitions.create!(
        name: "Uniform", kind: "deduction", category: "other", tax_treatment: "post_tax_deduction", amount_type: "fixed",
        default_amount: person[:uniform_deduction], show_in_payroll_grid: true
      )
      EmployeePayrollField.find_or_create_by!(employee: employee, payroll_field_definition: definition) do |field|
        field.amount = person[:uniform_deduction]
        field.active = true
      end
    end

    # -- Native payroll --------------------------------------------------------

    def seed_native_payroll!(company)
      demo!(company)
      begin
        departments = departments_for(company)
        workweek, schedule = ensure_calendar!(company)
        people = Roster.people_for(company_key(company))
        employees = people.to_h do |person|
          employee = ensure_native_employee!(company, departments.fetch(person[:dept]), person)
          complete_profile!(employee, person, departments.fetch(person[:dept]))
          ensure_deduction!(company, employee, person)
          [ person, employee ]
        end
        ensure_clock_subjects!(company, employees.values)

        Roster.native_periods.each do |period_spec|
          apply_status_changes!(employees, period_spec)
          apply_raises!(employees, period_spec)
          period = period_for_window!(company, schedule, workweek, period_spec)
          next if period_spec[:open]

          unless period
            @periods_skipped += 1
            next
          end
          run_and_commit!(period, employees, period_spec) ? @periods_committed += 1 : @periods_skipped += 1
        end
      end
    end

    # Clock subjects for every seeded worker, before any period is approved,
    # so approval and commit seal the (empty) native time evidence. Never
    # added beside data from an older seed that would then fail or be held:
    # a run committed without a commit seal (its payments would go on hold),
    # or a run approved without a staff approval seal at that approval (its
    # commit would refuse as unsealed). Such a company keeps no subjects, so
    # its runs stay outside the time checks, as before.
    def ensure_clock_subjects!(company, employees)
      have = TimekeepingClockSubject.where(company_id: company.id, employee_id: employees.map(&:id)).pluck(:employee_id).to_set
      missing = employees.reject { |employee| have.include?(employee.id) }
      return if missing.empty? || unsealed_runs?(company)

      missing.each do |employee|
        TimekeepingClockSubject.create_or_find_by!(company_id: company.id, employee_id: employee.id) do |subject|
          subject.subject_kind = "employee"
        end
      end
    end

    def unsealed_runs?(company)
      seals = PayrollSourceSeal.where(company_id: company.id)
      committed = PayPeriod.where(company_id: company.id, status: "committed")
        .where.not(id: seals.where(stage: "commit").select(:pay_period_id))
      approved = PayPeriod.where(company_id: company.id, status: "approved")
        .where.not(id: seals.where(stage: "staff_approval").where("payroll_source_seals.sealed_at = pay_periods.approved_at")
          .select(:pay_period_id))
      committed.exists? || approved.exists?
    end

    # Kitchen and Catering keep both the paid rest break and the unpaid meal.
    # A choice an operator saved in the app is left alone.
    def ensure_demo_break_types!(company)
      demo!(company)
      ApplicationRecord.transaction do
        Timekeeping::KioskLockout.acquire!(company.id)
        setting = Timekeeping::KioskSettings.lock!(company)
        next if setting.updated_by_user_id.present? || setting.break_types == DEMO_BREAK_TYPES

        setting.update!(break_types: DEMO_BREAK_TYPES)
      end
    end

    def ensure_calendar!(company)
      workweek = company.company_workweeks.order(:effective_on, :id).first || CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
        notes: "Sunday workweek", effective_on: Roster::CALENDAR_ANCHOR
      )
      schedule = company.company_pay_schedules.order(:effective_on, :id).first || CompanyPaySchedule.create!(
        company: company, frequency: "biweekly", period_rule: "biweekly", pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 6, period_start_weekday: 0, period_anchor_date: Roster::CALENDAR_ANCHOR, timezone: "Pacific/Guam",
        source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
        notes: "Biweekly, paid the Friday after the period ends", effective_on: Roster::CALENDAR_ANCHOR
      )
      [ workweek, schedule ]
    end

    # The window's period to work on: an unfinished one to resume, or a new
    # draft. Any other period already in the window (committed or voided,
    # including a voided one with its correction) means the window is done.
    def period_for_window!(company, schedule, workweek, period_spec)
      existing = PayPeriod.where(company: company, start_date: period_spec[:start_date], end_date: period_spec[:end_date]).order(:id).to_a
      # A committed or voided period means the window is done, so a draft
      # beside it is never committed as a second regular payroll.
      return nil if existing.any? { |period| period.committed? || period.voided? }
      if existing.any?
        return existing.find { |period| period.status.in?(%w[draft calculated approved]) && period.correction_status.nil? }
      end

      PayPeriod.create!(company: company, company_pay_schedule: schedule, company_workweek: workweek,
        start_date: period_spec[:start_date], end_date: period_spec[:end_date], pay_date: period_spec[:pay_date],
        status: "draft", run_purpose: "regular", run_purpose_source: "operator_selected", includes_base_salary: true)
    end

    # Terminations and the rehire happen between periods, in pay-date order,
    # and only once.
    def apply_status_changes!(employees, period_spec)
      employees.each do |person, employee|
        employee.reload
        if person[:terminate_after] && period_spec[:index] == person[:terminate_after] + 1 &&
            employee.status == "active" && !employee.employee_status_events.exists?(event_type: "terminated")
          EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: {
            effective_date: period_spec[:start_date] - 1, last_worked_on: period_spec[:start_date] - 1,
            reason_category: "voluntary", source: "operator"
          })
        end
        # Rehire once; a tester's later termination stays in place.
        next unless person[:rehire_before] && period_spec[:index] == person[:rehire_before] && employee.status == "terminated"
        next if employee.employee_status_events.exists?(event_type: "reactivated")

        EmployeeStatusTransitionService.reactivate!(employee: employee, actor: actor, attributes: {
          effective_date: period_spec[:start_date], internal_notes: "Rehired for the fall season", source: "operator"
        })
      end
    end

    # One effective-dated raise, recorded through the normal compensation
    # change service once.
    def apply_raises!(employees, period_spec)
      employees.each do |person, employee|
        raise_spec = person[:raise]
        next unless raise_spec && period_spec[:index] == raise_spec[:from_index]
        next if employee.reload.employee_compensation_changes.where(effective_on: period_spec[:start_date]).exists?

        EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "operator",
          reason: "Annual review raise", effective_on: period_spec[:start_date], pay_rate: raise_spec[:rate]).call!
      end
    end

    # Returns true when the period was committed by this run.
    def run_and_commit!(period, employees, period_spec)
      ModuleSwitch.with_open_locks(
        period.company,
        ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
        organization_lock: "FOR SHARE"
      ) do |locked|
        locked_company = locked.fetch(:company)
        period.lock!
        demo!(locked_company)
        next false if period.committed? || period.voided? || !period.status.in?(%w[draft calculated approved])

        # An approved period resumed after an interruption only needs its commit.
        calculate_period!(period, employees, period_spec) if period.draft? || period.calculated?
        PayPeriodLifecycleService.new(pay_period: period.reload, actor: actor).commit!(
          expected_next_check_number: locked_company.reload.next_check_number
        )
        true
      end
    end

    def calculate_period!(period, employees, period_spec)
      working = employees.select { |_person, employee| employee.reload.status == "active" }
      working.each do |person, employee|
          item = period.payroll_items.find_or_initialize_by(employee_id: employee.id)
          hours = person[:type] == "salary" ? 0 : (person.dig(:short_hours, period_spec[:index]) || person[:hours])
          item.assign_attributes(
            company_id: period.company_id, employee: employee, employment_type: employee.employment_type,
            pay_rate: employee.payroll_rate_on(period.end_date), payment_delivery_method: person[:delivery],
            hours_worked: hours,
            overtime_hours: Array(person[:overtime])[period_spec[:index]] || 0,
            tips: Array(person[:tips])[period_spec[:index]] || 0,
            reported_tips: Array(person[:tips])[period_spec[:index]] || 0
          )
          item.save! if item.new_record?
          item.calculate!
      end
      period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: actor.id, approved_at: nil, approved_by_id: nil)
      PayrollReview::RevisionService.new(pay_period: period, actor: actor).issue!
      PayPeriodLifecycleService.new(pay_period: period.reload, actor: actor).approve!
    end

    # -- Client-managed employee lifecycle showcase (Market) -------------------

    def seed_lifecycle_showcase!(company)
      demo!(company)
      if CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")
        raise Refused, "Client-managed employee lifecycle mode is locked"
      end

      departments = departments_for(company)
      workweek, schedule = ensure_calendar!(company)
      draft_spec = Roster.native_periods.last
      draft_period = period_for_window!(company, schedule, workweek, draft_spec) ||
        company.pay_periods.where(status: "draft").order(:start_date, :id).last

      ensure_lifecycle_operating_profile!(company)
      # An existing profile is left alone, so a Market switched back to
      # approval-first must be switched again before the showcase reseeds.
      unless CompanyFeatures.for(company.reload).employee_lifecycle_mode == "client_managed"
        raise Refused, "#{company.name} isn't in client-managed mode; switch it on in its operating profile and rerun"
      end

      Roster.lifecycle_people.each do |person|
        department = departments.fetch(person[:dept])
        employee = ensure_lifecycle_employee!(company, department, person)
        apply_lifecycle_scenario!(company, employee, person, draft_period)
      end
    end

    def ensure_lifecycle_operating_profile!(company)
      PortalNotificationRecipient.find_or_create_by!(company: company, user: actor) do |recipient|
        recipient.team_role = "lead"
        recipient.added_by = actor
      end

      return if company.client_operating_profiles.exists?

      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Roster::CALENDAR_ANCHOR).merge(
          offering: "payroll_portals",
          hours_source: "manual",
          client_portal_enabled: true,
          employee_portal_enabled: false,
          options: OperatingProfileCatalog.default_options.deep_merge(
            "client_portal" => { "employee_lifecycle_mode" => "client_managed" }
          ),
          lifecycle_mode_activated_at: Time.current,
          changed_by: actor,
          reason: "Seed Harbor Finch Market in client-managed employee lifecycle mode"
        )
      )
    end

    def ensure_lifecycle_employee!(company, department, person)
      existing = find_employee(company, person)
      return existing if existing

      gated = person[:scenario].in?(%i[incomplete_new_hire ready_new_hire readiness_override])
      missing_w4 = person[:scenario].in?(%i[incomplete_new_hire readiness_override])
      grandfathered = person[:scenario] == :grandfathered_missing_items

      employee = ApplicationRecord.transaction do
        attrs = {
          company: company,
          department: department,
          first_name: person[:first],
          last_name: person[:last],
          email: nil,
          ssn_encrypted: person[:ssn],
          employment_type: "hourly",
          salary_type: "annual",
          pay_rate: person[:rate],
          pay_frequency: "biweekly",
          status: "active",
          filing_status: "single",
          allowances: 0,
          w4_effective_on: missing_w4 ? nil : person[:hire_date],
          hire_date: person[:hire_date],
          date_of_birth: person[:dob],
          phone: person[:phone],
          payment_delivery_method: person[:delivery],
          address_line1: Roster.lifecycle_address_line1_for(person),
          city: Roster::EMPLOYEE_CITY,
          state: Roster::EMPLOYEE_STATE,
          zip: Roster::EMPLOYEE_ZIP,
          readiness_gate_enforced: gated
        }
        created = Employee.new(attrs)
        created.save!(validate: !grandfathered)
        unless missing_w4
          source = person[:scenario] == :ready_new_hire ? "client_direct" : "employee_creation"
          create_lifecycle_w4_election!(created, source: source, effective_on: person[:hire_date],
            signed_on: person[:hire_date], reason: "Initial showcase W-4 election")
        end
        created
      end
      @employees_created += 1
      employee
    end

    def create_lifecycle_w4_election!(employee, source:, effective_on:, signed_on:, reason:, filing_status: "single")
      EmployeeW4ElectionChangeService.new(
        employee: employee,
        attributes: EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.merge(
          filing_status: filing_status,
          w4_effective_on: effective_on,
          w4_signed_on: signed_on,
          w4_source_reference: "Synthetic showcase Form W-4 (#{employee.first_name} #{employee.last_name})"
        ),
        actor: actor,
        source: source,
        reason: reason
      ).call!
    end

    # The only scenarios not dated from the showcase draft. Once a tester
    # commits that draft, a rerun leaves the others as the first run made them.
    UNDATED_LIFECYCLE_SCENARIOS = %i[incomplete_new_hire ready_new_hire grandfathered_missing_items].freeze

    def apply_lifecycle_scenario!(company, employee, person, draft_period)
      return if draft_period.nil? && !person[:scenario].in?(UNDATED_LIFECYCLE_SCENARIOS)

      case person[:scenario]
      when :incomplete_new_hire
        ensure_verification_item!(company, employee, event_kind: "new_hire",
          changed_fields: %w[first_name last_name hire_date pay_rate payment_delivery_method],
          after_values: { "first_name" => employee.first_name, "last_name" => employee.last_name,
                          "pay_rate" => person[:rate].to_f, "payment_delivery_method" => "paper_check" },
          effective_on: employee.hire_date)
      when :ready_new_hire
        ensure_verification_item!(company, employee, event_kind: "new_hire",
          changed_fields: %w[first_name last_name hire_date pay_rate w4_effective_on payment_delivery_method],
          after_values: { "first_name" => employee.first_name, "last_name" => employee.last_name,
                          "pay_rate" => person[:rate].to_f, "filing_status" => "single",
                          "payment_delivery_method" => "paper_check" },
          effective_on: employee.hire_date)
      when :pay_change
        unless employee.employee_compensation_changes.where(effective_on: draft_period.start_date).exists?
          EmployeeCompensationChangeService.new(
            employee: employee, actor: actor, source: "client_direct",
            reason: "Showcase step increase", effective_on: draft_period.start_date, pay_rate: person[:new_rate]
          ).call!
        end
        ensure_verification_item!(company, employee, event_kind: "compensation_change",
          changed_fields: %w[pay_rate],
          before_values: { "pay_rate" => person[:rate].to_f },
          after_values: { "pay_rate" => person[:new_rate].to_f },
          effective_on: draft_period.start_date)
      when :w4_change
        if employee.employee_w4_elections.where(source: "client_direct").none?
          create_lifecycle_w4_election!(employee, source: "client_direct",
            effective_on: draft_period.pay_date, signed_on: draft_period.start_date,
            filing_status: "married", reason: "Updated marital status on Form W-4")
        end
        ensure_verification_item!(company, employee, event_kind: "w4_change",
          changed_fields: %w[filing_status w4_effective_on],
          before_values: { "filing_status" => "single", "w4_effective_on" => employee.hire_date.iso8601 },
          after_values: { "filing_status" => "married", "w4_effective_on" => draft_period.pay_date.iso8601 },
          effective_on: draft_period.pay_date)
      when :direct_deposit_missing_bank
        ensure_verification_item!(company, employee, event_kind: "payment_method_change",
          changed_fields: %w[payment_delivery_method],
          before_values: { "payment_delivery_method" => "paper_check" },
          after_values: { "payment_delivery_method" => "direct_deposit" },
          effective_on: draft_period.start_date,
          metadata: { "direct_deposit_missing_bank_details" => true })
      when :returned_to_client
        ensure_verification_item!(company, employee, event_kind: "w4_change",
          status: "returned_to_client",
          changed_fields: %w[filing_status w4_effective_on],
          before_values: { "filing_status" => "single" },
          after_values: { "filing_status" => "head_of_household" },
          effective_on: draft_period.pay_date,
          return_note: "W-4 signed date is after the effective date. Confirm the signed date from the employee's form.",
          returned_by: actor,
          returned_at: Time.current)
      when :termination
        term_date = [ draft_period.start_date + 2.days, PayrollBusinessClock.today ].min
        if employee.reload.status == "active" && !employee.employee_status_events.exists?(event_type: "terminated")
          EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: {
            effective_date: term_date, last_worked_on: term_date,
            reason_category: "voluntary", internal_notes: "Two weeks notice completed.", source: "operator"
          })
        end
        ensure_verification_item!(company, employee, event_kind: "termination",
          changed_fields: %w[status termination_date],
          before_values: { "status" => "active", "termination_date" => nil },
          after_values: { "status" => "terminated", "termination_date" => term_date.iso8601 },
          effective_on: term_date,
          metadata: {
            "reason_category" => "voluntary",
            "last_worked_on" => term_date.iso8601,
            "final_pay_notes" => "Pay final 24 hours worked plus 16 hours accrued PTO.",
            "notes" => "Two weeks notice completed."
          })
      when :rehire
        prior_term = [ Date.new(2026, 10, 15), PayrollBusinessClock.today - 2.days ].min
        rehire_date = [ draft_period.start_date + 1.day, PayrollBusinessClock.today ].min
        rehire_date = prior_term + 1.day if rehire_date <= prior_term
        if employee.reload.employee_status_events.where(event_type: "terminated").none?
          EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: {
            effective_date: prior_term, last_worked_on: prior_term,
            reason_category: "voluntary", source: "operator"
          })
        end
        if employee.reload.status == "terminated" && employee.employee_status_events.where(event_type: "reactivated").none?
          EmployeeStatusTransitionService.reactivate!(employee: employee, actor: actor, attributes: {
            effective_date: rehire_date, internal_notes: "Rehired for seasonal retail coverage.", source: "operator"
          })
        end
        employee.update!(readiness_gate_enforced: true) unless employee.reload.readiness_gate_enforced?
        ensure_verification_item!(company, employee, event_kind: "rehire",
          changed_fields: %w[status termination_date readiness_gate_enforced],
          before_values: { "status" => "terminated", "termination_date" => prior_term.iso8601, "readiness_gate_enforced" => false },
          after_values: { "status" => "active", "termination_date" => nil, "readiness_gate_enforced" => true },
          effective_on: rehire_date,
          metadata: { "notes" => "Rehired for seasonal retail coverage." })
      when :possible_self_action
        term_date = [ draft_period.start_date + 3.days, PayrollBusinessClock.today ].min
        if employee.reload.status == "active" && !employee.employee_status_events.exists?(event_type: "terminated")
          EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: {
            effective_date: term_date, last_worked_on: term_date,
            reason_category: "voluntary", source: "operator"
          })
        end
        ensure_verification_item!(company, employee, event_kind: "termination",
          changed_fields: %w[status termination_date],
          before_values: { "status" => "active", "termination_date" => nil },
          after_values: { "status" => "terminated", "termination_date" => term_date.iso8601 },
          effective_on: term_date,
          metadata: {
            "reason_category" => "voluntary",
            "last_worked_on" => term_date.iso8601,
            "possible_self_lifecycle_action" => true,
            "possible_self_actor_id" => actor.id,
            "own_record_signal" => "name_only",
            "notes" => "Seeded example: the acting user's name matched this employee record; confirm they are different people."
          })
      when :readiness_override
        ensure_lifecycle_readiness_override!(company, employee, draft_period)
      when :grandfathered_missing_items
        nil
      end
    end

    def ensure_verification_item!(company, employee, event_kind:, status: "pending_verification", changed_fields: [],
                                  before_values: {}, after_values: {}, effective_on: nil, metadata: {},
                                  return_note: nil, returned_by: nil, returned_at: nil)
      return if EmployeeVerificationItem.where(company: company, employee: employee, event_kind: event_kind).exists?

      EmployeeVerificationItem.create!(
        company: company,
        employee: employee,
        event_kind: event_kind,
        status: status,
        affects_pay: true,
        effective_on: effective_on,
        source_actor: actor,
        changed_fields: changed_fields,
        before_values: before_values,
        after_values: after_values,
        metadata: metadata,
        return_note: return_note,
        returned_by: returned_by,
        returned_at: returned_at
      )
    end

    def ensure_lifecycle_readiness_override!(company, employee, draft_period)
      return if employee.employee_readiness_overrides.active.exists?(pay_period_id: draft_period.id)

      checklist = EmployeeReadinessEvaluator.for_pay_period(employee, draft_period)
      reason = "Allow first paycheck while signed Form W-4 is in transit; withhold at IRS Pub 15-T Single default."

      ApplicationRecord.transaction do
        admin_override = AdminOverride.create!(
          company: company,
          subject: employee,
          actor: actor,
          reason: reason,
          action: "employee_readiness_override#grant",
          preflight_result: {},
          before_snapshot: { "missing_items" => checklist.missing_keys },
          after_snapshot: { "pay_period_id" => draft_period.id, "missing_items" => checklist.missing_keys, "default_withholding" => true },
          self_override: false
        )
        override = EmployeeReadinessOverride.create!(
          company: company,
          employee: employee,
          pay_period: draft_period,
          missing_items_snapshot: checklist.missing_keys,
          default_w4_acknowledged: true,
          reason: reason,
          granted_by: actor,
          granted_at: Time.current,
          admin_override: admin_override
        )
        effective_on = [ draft_period.pay_date, employee.hire_date ].compact.min
        election = employee.employee_w4_elections.find_by(source: "default_withholding") ||
          EmployeeW4ElectionChangeService.new(
            employee: employee,
            actor: actor,
            source: "default_withholding",
            reason: reason,
            attributes: EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.merge(
              w4_effective_on: effective_on,
              w4_source_reference: "Admin readiness override ##{override.id} — IRS Pub 15-T default (Single, no adjustments)"
            )
          ).call!
        override.update!(default_w4_election: election)
      end
    end
  end
end
