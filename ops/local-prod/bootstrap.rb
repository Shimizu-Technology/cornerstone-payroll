# frozen_string_literal: true

# First-run data for the local production copy, run once by up.sh through
# `rails local_prod:synthetic:bootstrap` on the owner connection (guard off),
# after that task has verified ops/local-prod/fixtures.lock. Fictional names only.
#
# - a demo organization with its own demo office company (the converted demo
#   shape: live payroll plus the demo flag, fixture key cornerstone-office) and
#   one super admin bound to the Clerk user up.sh set up (payroll.admin+clerk_test@...);
# - the Harbor Finch demo employers, through the repo's own demo seed;
# - the Employee App Terms and Privacy Notice files the manifest pins, recorded
#   as a draft the way employee_terms:publish does;
# - the managed identities in ops/local-prod/fixtures.json, bound to the Clerk
#   user ids up.sh wrote to LP_CLERK_JSON, with their grants (company access,
#   the Kitchen time_supervisor review group, two linked employee logins), and
#   Employee 07's unlinked +clerk_test address for invitation tests;
# - Kitchen's timekeeping fixtures: the phone clock switch (an audited demo
#   override), one pinned site, an enabled location policy, active site
#   assignments for Employee 01 (phone) and Employee 02 (kiosk), and Employee
#   02's kiosk PIN, read from standard input (up.sh keeps it only in Keychain);
# - the isolation probes' known records for Kitchen and Catering, the capture
#   tests' recipients and the demo organization's list of its staff (M1.3).
#
# The employee app switch, subdomains and invitations stay off: up.sh's
# activate_tenants phase turns Kitchen's on through the staff app, as in
# production.

abort "bootstrap.rb runs only in a local production copy" unless LocalProd::SyntheticSeed.local_production?

origin_suffix = ENV.fetch("LP_TENANT_ORIGIN_SUFFIX")
manifest = LocalProd::FixtureManifest.load
office_key = "cornerstone-office"
fixtures = JSON.parse(manifest.file!("ops/local-prod/fixtures.json").read)
clerk_ids = JSON.parse(File.read(ENV.fetch("LP_CLERK_JSON"))).fetch("identities")
kiosk_pins = JSON.parse($stdin.read.presence || "{}")
identities = fixtures.fetch("identities").index_by { |identity| identity.fetch("key") }
staff = identities.fetch("payroll-admin")
clerk_id = clerk_ids.fetch("payroll-admin")

organization, actor = TenantScope.as_system(reason: "Bootstrap the local production copy") do
  organization = Organization.find_or_create_by!(slug: "cornerstone-local") do |org|
    org.name = "Cornerstone Payroll Local"
    org.status = "active"
    org.demo = true
  end
  abort "The cornerstone-local organization exists and is not a demo organization; purge this copy (down.sh --purge)" unless organization.demo?

  office = organization.companies.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", office_key).first
  office ||= organization.companies.create!(
    name: "Cornerstone Payroll Local Office", address_line1: "1 Finchwater Lane", city: "Hagåtña", state: "GU", zip: "96910",
    phone: "(671) 555-0100", email: "office@cornerstone.localhost", pay_frequency: "biweekly", ein: "00-0000101",
    active: true, demo: true, payroll_environment: "live",
    test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => office_key },
    auto_create_fit_check: false, check_stock_type: "top_check", next_check_number: 1001
  )
  organization.update!(primary_company: office) unless organization.primary_company_id

  actor = User.find_or_initialize_by(email: staff.fetch("email"))
  actor.assign_attributes(organization: organization, company: office, name: "#{staff.fetch('first_name')} #{staff.fetch('last_name')}",
    role: staff.fetch("role"), active: true, clerk_id: clerk_id)
  actor.save!
  DemoCompany::Entitlements.ensure!(office, actor: actor)
  [ organization, actor ]
end

result = Current.set(user: actor) { DemoCompany::Seed.new(organization: organization, actor: actor).call }
puts "demo companies=#{result.companies.map(&:id).join(',')} employees_created=#{result.employees_created} " \
     "periods_committed=#{result.periods_committed}"

# The seed builds the old test-workspace demo shape, which never posts payroll
# liabilities. Convert to Track B's shape (live + demo flag) the way
# docs/rollout/TRACK_B_DEMO_SHAPE_MIGRATION_RUNBOOK.md does, then post the
# liabilities the seeded periods skipped, so checks, the liability center and
# year-end match production after Track B.
demo_ids = result.companies.map(&:id)
converted = Current.set(user: actor) do
  DemoCompany::ConvertToFlag.new(organization: organization, actor: actor, company_ids: demo_ids.join(","), dry_run: false).call
end
puts "demo shape converted=#{converted.converted_company_ids.join(',')} already=#{converted.already_converted_company_ids.join(',')}"
TenantScope.as_system(reason: "Post liabilities for the seeded demo payroll") do
  Company.where(id: demo_ids).find_each do |company|
    posted = PayrollLiabilityBackfillService.new(company: company, actor: actor).call(confirm: true)
    abort "liability backfill failed for company #{company.id}: #{posted[:errors].inspect}" if posted[:errors].any?
    puts "liabilities company=#{company.id} posted=#{posted[:posted_count]}"
  end
end

TenantScope.as_system(reason: "Record the draft Employee App Terms") do
  legal = manifest.terms.map { |entry| manifest.file!(entry.path) }
  terms = legal.find { |path| path.basename.to_s.start_with?("employee-terms-") }
  privacy = legal.find { |path| path.basename.to_s.start_with?("employee-privacy-") }
  abort "ops/local-prod/fixtures.lock must list one employee-terms-*.html and one employee-privacy-*.html (kind terms)" unless terms && privacy && legal.size == 2
  version = terms.basename.to_s[/\d{4}-\d{2}-\d{2}/]
  unless EmployeeTermsVersion.exists?(version: version)
    EmployeeTermsVersion.create!(version: version, status: "draft",
      terms_url: "https://harborfinch#{origin_suffix}/legal/#{terms.basename}",
      privacy_url: "https://harborfinch#{origin_suffix}/legal/#{privacy.basename}",
      text_digest: Digest::SHA256.file(terms).hexdigest, published_at: Time.current)
  end
  puts "terms=#{version} staff_user=#{actor.id} organization=#{organization.id} office=#{office_key}"
end

# -- Identities and grants (fixtures.json) -------------------------------------

timekeeping = fixtures.fetch("timekeeping")
companies = TenantScope.as_system(reason: "Find the local demo companies") do
  organization.companies.where.not(test_workspace_manifest: nil).index_by { |company| company.test_workspace_manifest["demo_fixture_key"] }
end
kitchen = companies.fetch(timekeeping.fetch("company"))
find_employee = lambda do |company, key|
  person = DemoCompany::Roster.find_person(company.test_workspace_manifest.fetch("demo_fixture_key"), key: key) ||
    abort("fixtures.json names #{key}, which the demo roster doesn't have for #{company.name}")
  TenantScope.with_company(company.id) { Employee.find_by!(company: company, ssn_encrypted: DemoCompany::Roster.ssn_variants(person)) }
end
# Worker-facing logins on a demo company need their address on its list.
approve = lambda do |company, email|
  TenantScope.with_company(company.id) do
    DemoEmailApproval.find_or_create_by!(company: company, email: email) do |approval|
      approval.source = "admin_added"
      approval.created_by = actor
    end
  end
end
authorize = ->(_locked_company) { actor }

# The phone clock first: a time_supervisor's company access needs it on.
Current.set(user: actor) do
  TenantScope.with_company(kitchen.id) do
    key = Timekeeping::PhoneClock::SWITCH_KEY
    unless ModuleSwitch.on?(kitchen, key)
      latest = CompanyModuleSwitch.where(company_id: kitchen.id, key: key).order(id: :desc).first&.id
      ModuleSwitch.turn_on_for_demo!(kitchen, key, actor: actor, expected_id: latest, reason: timekeeping.fetch("phone_clock_override"))
    end
    abort "timekeeping.phone_clock did not turn on for #{kitchen.name}" unless ModuleSwitch.on?(kitchen, key)
  end
end

logins = {}
identities.each_value do |identity|
  key = identity.fetch("key")
  next logins[key] = actor if key == "payroll-admin"

  company = identity["company"] && companies.fetch(identity["company"])
  approve.call(company, identity.fetch("email")) if company&.demo? && %w[client portal_employee time_supervisor].include?(identity.fetch("role"))
  login = TenantScope.as_system(reason: "Bootstrap the local mirror's managed identities") do
    user = User.find_or_initialize_by(email: identity.fetch("email"))
    user.assign_attributes(organization: organization, company: company, role: identity.fetch("role"), active: true,
      name: "#{identity.fetch('first_name')} #{identity.fetch('last_name')}", clerk_id: clerk_ids.fetch(key))
    user.client_access_level = identity.fetch("client_access_level") if identity["client_access_level"]
    user.save!
    Array(identity["assigned"]).each do |assigned|
      CompanyAssignment.find_or_create_by!(user: user, company: companies.fetch(assigned)) { |grant| grant.granted_by = actor }
    end
    user
  end
  logins[key] = login
end

# Employee account links: the employee-app logins, each bound to its roster employee.
identities.each_value.select { |identity| identity["employee"] }.each do |identity|
  company = companies.fetch(identity.fetch("company"))
  employee = find_employee.call(company, identity.fetch("employee"))
  TenantScope.with_company(company.id) do
    employee.update!(email: identity.fetch("email")) unless employee.email == identity.fetch("email")
    link = EmployeeAccountLink.find_or_initialize_by(company: company, employee: employee)
    link.assign_attributes(user: logins.fetch(identity.fetch("key")), status: "active", activated_at: link.activated_at || Time.current)
    link.save!
  end
end

# The unlinked fixture employee kept for invitation tests: an address, no link.
invitee = timekeeping.fetch("unlinked_invitee")
invitee_employee = find_employee.call(kitchen, invitee.fetch("employee"))
approve.call(kitchen, invitee.fetch("email"))
TenantScope.with_company(kitchen.id) do
  invitee_employee.update!(email: invitee.fetch("email")) unless invitee_employee.email == invitee.fetch("email")
  abort "#{invitee.fetch('employee')} must stay unlinked for invitation tests" if EmployeeAccountLink.exists?(employee: invitee_employee)
end

# The tax client: its own Tax profile and an active self link.
identities.each_value.select { |identity| identity.fetch("role") == "tax_client" }.each do |identity|
  TenantScope.with_tax_staff(organization.id) do
    profile = TaxClient.find_or_create_by!(organization: organization, email: identity.fetch("email")) do |tax_client|
      tax_client.client_type = "individual"
      tax_client.first_name = identity.fetch("first_name")
      tax_client.last_name = identity.fetch("last_name")
    end
    TaxClientAccountLink.find_or_create_by!(organization: organization, tax_client: profile, user: logins.fetch(identity.fetch("key"))) do |link|
      link.relationship = "self"
      link.status = "active"
      link.accepted_at = Time.current
    end
  end
end

# -- Kitchen timekeeping fixtures ----------------------------------------------

Current.set(user: actor) do
  TenantScope.with_company(kitchen.id) do
    assignments = Timekeeping::Assignments.new
    rules = Timekeeping::SiteLocationRules.new
    site_spec = timekeeping.fetch("site")
    site = TimekeepingSite.find_by(company_id: kitchen.id, code: site_spec.fetch("code")) ||
      TimekeepingSite.find(assignments.create_site!(company: kitchen, params: { name: site_spec.fetch("name"), code: site_spec.fetch("code") },
        authorize: authorize).fetch(:id))
    rules.update_site_pin!(company: kitchen, site_id: site.id, authorize: authorize, params: {
      latitude: site_spec.fetch("latitude").to_s, longitude: site_spec.fetch("longitude").to_s,
      radius_meters: site_spec.fetch("radius_meters"), label: site_spec.fetch("label")
    })
    policy = timekeeping.fetch("location_policy")
    rules.update_policy!(company: kitchen, authorize: authorize,
      params: { enforcement: policy.fetch("enforcement"), unavailable_action: policy.fetch("unavailable_action") })
    abort "the Kitchen location policy is not enabled" unless Timekeeping::SiteLocationRules.enabled?(kitchen)

    group_spec = timekeeping.fetch("review_group")
    group = TimekeepingReviewGroup.find_by(company_id: kitchen.id, code: group_spec.fetch("code")) ||
      TimekeepingReviewGroup.find(assignments.create_review_group!(company: kitchen, authorize: authorize,
        params: { name: group_spec.fetch("name"), code: group_spec.fetch("code") }).fetch(:id))
    identities.each_value.select { |identity| identity["review_group"] == group_spec.fetch("code") }.each do |identity|
      reviewer = logins.fetch(identity.fetch("key"))
      next if TimekeepingReviewGroupReviewer.exists?(review_group_id: group.id, user_id: reviewer.id)

      assignments.assign_reviewer!(company: kitchen, review_group_id: group.id, user_id: reviewer.id, authorize: authorize, actor: actor)
    end

    kiosk = Timekeeping::Kiosk.new
    timekeeping.fetch("workers").each do |worker|
      employee = find_employee.call(kitchen, worker.fetch("employee"))
      # The seed terminates Employee 04 for good; a kiosk worker must be active.
      unless employee.active? && employee.termination_date.nil?
        abort "#{worker.fetch('employee')} is not an active worker without a termination; choose another in fixtures.json"
      end
      unless TimekeepingWorkerAssignment.active.exists?(company_id: kitchen.id, employee_id: employee.id)
        assignments.assign_worker!(company: kitchen, employee_id: employee.id, authorize: authorize,
          params: { site_ids: [ site.id ], primary_site_id: site.id, review_group_id: group.id })
      end
      next unless worker["kiosk_pin"]

      pin = kiosk_pins.fetch(worker.fetch("employee")) { abort "no kiosk PIN for #{worker.fetch('employee')} on standard input" }
      kiosk.assign_worker_pin!(company: kitchen, employee_id: employee.id, authorize: authorize, mode: "custom", pin: pin)
    end
    puts "timekeeping company=#{kitchen.test_workspace_manifest['demo_fixture_key']} site=#{site.code} " \
         "workers=#{timekeeping.fetch('workers').map { |worker| worker.fetch('employee') }.join(',')} policy=#{policy.fetch('enforcement')}"
  end
end
puts "identities=#{logins.keys.sort.join(',')}"

# -- Isolation and capture fixtures (M1.3) --------------------------------------
# Known records per employer for the isolation probes, the capture tests'
# recipients, and the demo organization's own list of its staff addresses
# (fixtures.json, isolation and capture).

isolation = fixtures.fetch("isolation")
capture = fixtures.fetch("capture")
# Staff notices (admin overrides, account-team alerts) go to the firm's own
# staff, whose addresses a demo organization must list to reach them.
TenantScope.as_system(reason: "List the local mirror's staff addresses on its demo organization") do
  identities.each_value.select { |identity| capture.fetch("organization_staff_roles").include?(identity.fetch("role")) }.each do |identity|
    DemoOrganizationEmailApproval.find_or_create_by!(organization: organization, email: identity.fetch("email")) do |approval|
      approval.source = "admin_added"
      approval.created_by = actor
    end
  end
end

shift = isolation.fetch("shift")
isolation.fetch("companies").each do |spec|
  company = companies.fetch(spec.fetch("company"))
  employee = find_employee.call(company, spec.fetch("employee"))
  key = company.test_workspace_manifest.fetch("demo_fixture_key")
  Current.set(user: actor) do
    TenantScope.with_company(company.id) do
      switch = Timekeeping::PhoneClock::SWITCH_KEY
      unless ModuleSwitch.on?(company, switch)
        latest = CompanyModuleSwitch.where(company_id: company.id, key: switch).order(id: :desc).first&.id
        ModuleSwitch.turn_on_for_demo!(company, switch, actor: actor, expected_id: latest, reason: isolation.fetch("phone_clock_override"))
      end
      assignments = Timekeeping::Assignments.new
      site = spec["site_code"] && TimekeepingSite.find_by!(company_id: company.id, code: spec.fetch("site_code"))
      site ||= TimekeepingSite.find_by(company_id: company.id, code: spec.dig("site", "code")) ||
        TimekeepingSite.find(assignments.create_site!(company: company, params: spec.fetch("site").slice("name", "code").symbolize_keys,
          authorize: authorize).fetch(:id))
      group_spec = spec.fetch("review_group")
      group = TimekeepingReviewGroup.find_by(company_id: company.id, code: group_spec.fetch("code")) ||
        TimekeepingReviewGroup.find(assignments.create_review_group!(company: company, authorize: authorize,
          params: group_spec.slice("name", "code").symbolize_keys).fetch(:id))
      # The staff admin records the fixture shift, as a reviewer of the worker's
      # group; nobody may assign themselves, so qa-superadmin assigns them.
      unless TimekeepingReviewGroupReviewer.exists?(review_group_id: group.id, user_id: actor.id)
        granter = logins.fetch("qa-superadmin")
        assignments.assign_reviewer!(company: company, review_group_id: group.id, user_id: actor.id, authorize: ->(_locked) { granter },
          actor: granter)
      end
      unless TimekeepingWorkerAssignment.active.exists?(company_id: company.id, employee_id: employee.id)
        assignments.assign_worker!(company: company, employee_id: employee.id, authorize: authorize,
          params: { site_ids: [ site.id ], primary_site_id: site.id, review_group_id: group.id })
      end

      # A short shift recorded live (clock in, then out a moment later): a
      # reviewer can only record time after the worker's group assignment.
      action_key = "lp-isolation-#{key}"
      unless TimekeepingPunch.exists?(company_id: company.id, client_action_key: [ "#{action_key}-in", "#{action_key}-out" ])
        # Exactly one second long, whatever the scheduling, so every build
        # stores the same worked time. It starts at the next whole second
        # (after the worker's assignment) and both instants are past when used.
        entry = Timekeeping::StaffAssistedEntry.new
        clocked_in_at = Time.current.change(usec: 0) + 1.second
        sleep(clocked_in_at - Time.current + 0.1)
        opened = entry.clock_in!(company: company, actor: actor, employee_id: employee.id, action_key: "#{action_key}-in",
          clocked_in_at: clocked_in_at.iso8601(6), reason: shift.fetch("reason"))
        sleep 1.5
        entry.clock_out!(company: company, actor: actor, employee_id: employee.id, shift_id: opened.payload.dig("shift", "id"),
          action_key: "#{action_key}-out", clocked_out_at: (clocked_in_at + 1.second).iso8601(6), reason: shift.fetch("reason"))
      end
      day = Time.find_zone!("Pacific/Guam").today - shift.fetch("days_ago")

      card = Timecard.find_or_create_by!(company: company, employee_name: isolation.dig("timecard", "employee_name")) do |timecard|
        timecard.ocr_status = "reviewed"
        timecard.period_start = day - 6
        timecard.period_end = day
        timecard.applied_employee = employee
      end
      PunchEntry.find_or_create_by!(timecard: card, company_id: company.id, date: day) do |entry|
        entry.clock_in = shift.fetch("timecard_clock_in")
        entry.clock_out = shift.fetch("timecard_clock_out")
        entry.hours_worked = 4.0
      end

      # One posted pay stub per worker, for the employee app's statement probe
      # (a statement's id is its employee document's id).
      paid = PayrollItem.joins(:pay_period).where(company_id: company.id, employee_id: employee.id, pay_periods: { status: "committed" })
        .order("pay_periods.pay_date").last || abort("#{spec.fetch('employee')} has no committed paycheck for the statement probe")
      EmployeeDocuments::PostPayStub.new(paid).call unless EmployeeDocument.exists?(payroll_item_id: paid.id)
      abort "no pay stub posted for #{spec.fetch('employee')}" unless EmployeeDocument.exists?(payroll_item_id: paid.id, status: "posted")

      document = isolation.fetch("document")
      unless ClientDocument.exists?(company_id: company.id, file_name: document.fetch("file_name"))
        data = "Isolation probe document for #{company.name} (local mirror fixture).\n"
        file_key = "client-documents/#{company.id}/local-mirror/#{document.fetch('file_name')}"
        R2StorageService.new.upload(file_key, data, content_type: "text/plain")
        ClientDocument.create!(company: company, employee: employee, title: document.fetch("title"), category: document.fetch("category"),
          file_name: document.fetch("file_name"), file_key: file_key, content_type: "text/plain", file_size: data.bytesize,
          uploaded_by: actor, visible_to_client: true, scan_status: "clean", preview_status: "not_required")
      end
      punches = TimekeepingPunch.where(company_id: company.id, employee_id: employee.id).count
      puts "isolation company=#{key} employee=#{spec.fetch('employee')} punches=#{punches} punch_entries=#{card.punch_entries.count} stub=#{paid.id} " \
           "documents=#{ClientDocument.where(company_id: company.id, file_name: document.fetch('file_name')).count}"
    end
  end
end

reminder = capture.fetch("reminder")
reminder_company = companies.fetch(reminder.fetch("company"))
approve.call(reminder_company, reminder.fetch("approved"))
TenantScope.with_company(reminder_company.id) do
  config = PayrollReminderConfig.find_or_initialize_by(company: reminder_company)
  config.assign_attributes(enabled: true, recipients: [ reminder.fetch("approved"), reminder.fetch("unapproved") ])
  config.save!
  abort "#{reminder.fetch('unapproved')} must stay off #{reminder_company.name}'s list" if DemoEmailApproval.approved?(company_id: reminder_company.id, email: reminder.fetch("unapproved"))
end
unlisted = capture.fetch("unapproved_employee")
unlisted_company = companies.fetch(unlisted.fetch("company"))
unlisted_employee = find_employee.call(unlisted_company, unlisted.fetch("employee"))
TenantScope.with_company(unlisted_company.id) do
  unlisted_employee.update!(email: unlisted.fetch("email")) unless unlisted_employee.email == unlisted.fetch("email")
  abort "#{unlisted.fetch('employee')}'s address must stay off the list" if DemoEmailApproval.approved?(company_id: unlisted_company.id, email: unlisted.fetch("email"))
end
puts "capture reminder=#{reminder_company.test_workspace_manifest['demo_fixture_key']} unapproved_employee=#{unlisted.fetch('employee')}"
