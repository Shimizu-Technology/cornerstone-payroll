# frozen_string_literal: true

# Cornerstone Payroll - Database Seeds
# Updated: 2026-02-06 for Guam/IRS 2026 tax tables

# The local production copy and staging never run these seeds: the local copy
# seeds only the files pinned in ops/local-prod/fixtures.lock
# (local_prod:synthetic:seed), and a staging database is a migrated clone
# (docs/STAGING_ENVIRONMENT.md). Refused before anything is loaded or written.
if %w[local staging].include?(ENV["DEPLOYMENT_ENV"].to_s.strip.downcase)
  raise "db/seeds.rb is refused for DEPLOYMENT_ENV=#{ENV['DEPLOYMENT_ENV'].to_s.strip.downcase}: " \
        "the local production copy uses local_prod:synthetic:seed, and staging never seeds"
end

# Load the new Tax Configuration seeds first
load Rails.root.join("db/seeds/tax_configs.rb")
load Rails.root.join("db/seeds/information_return_thresholds.rb")
load Rails.root.join("db/seeds/delivery_disclosures.rb")
load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
load Rails.root.join("db/seeds/guam_ccpwr_schedules.rb")
load Rails.root.join("db/seeds/prevailing_wage_cash_fringe_tax_rule.rb")
load Rails.root.join("db/seeds/annual_retirement_limits.rb")
load Rails.root.join("db/seeds/legacy_tax_tables.rb")

# =============================================================================
# Seed Cornerstone Tax Services (the real first customer)
# =============================================================================

if Rails.env.development?
  puts "\nSeeding Cornerstone Tax Services..."

  organization = Organization.find_or_create_by!(slug: "cornerstone-tax-services") do |org|
    org.name = "Cornerstone Tax Services"
    org.status = "active"
  end

  company = organization.companies.find_or_create_by!(name: "Cornerstone Tax Services") do |c|
    c.address_line1 = "100 Development Seed Way"
    c.city = "Tamuning"
    c.state = "GU"
    c.zip = "96913"
    c.phone = "(671) 555-0100"
    c.email = "payroll@development-seed.example"
    c.pay_frequency = "biweekly"
    c.ein = "07-0000001"  # Fictional EIN
  end

  # Departments
  admin_dept = Department.find_or_create_by!(company: company, name: "Administration")
  tax_dept = Department.find_or_create_by!(company: company, name: "Tax Services")

  # Development seed employees — all hourly, biweekly
  employees_data = [
    {
      first_name: "Employee",
      last_name: "01",
      department: admin_dept,
      employment_type: "hourly",
      pay_rate: 15.00,
      filing_status: "single",
      allowances: 0,
      hire_date: Date.new(2024, 1, 15)
    },
    {
      first_name: "Employee",
      last_name: "02",
      department: tax_dept,
      employment_type: "hourly",
      pay_rate: 13.00,
      filing_status: "single",
      allowances: 0,
      hire_date: Date.new(2024, 3, 1)
    },
    {
      first_name: "Employee",
      last_name: "03",
      department: tax_dept,
      employment_type: "hourly",
      pay_rate: 13.00,
      filing_status: "single",
      allowances: 0,
      hire_date: Date.new(2024, 6, 1)
    },
    {
      first_name: "Employee",
      last_name: "04",
      department: admin_dept,
      employment_type: "hourly",
      pay_rate: 18.00,
      filing_status: "single",
      allowances: 0,
      hire_date: Date.new(2024, 2, 1)
    }
  ]

  employees_data.each_with_index do |emp_data, index|
    Employee.find_or_create_by!(
      company: company,
      first_name: emp_data[:first_name],
      last_name: emp_data[:last_name]
    ) do |e|
      e.department = emp_data[:department]
      e.middle_name = emp_data[:middle_name]
      e.employment_type = emp_data[:employment_type]
      e.pay_rate = emp_data[:pay_rate]
      e.pay_frequency = "biweekly"
      e.filing_status = emp_data[:filing_status]
      e.allowances = emp_data[:allowances]
      e.status = "active"
      e.hire_date = emp_data[:hire_date]
      e.address_line1 = "#{index + 1} Development Seed Lane"
      e.city = "Tamuning"
      e.state = "GU"
      e.zip = "96913"
      e.ssn_encrypted = format("900-00-%04d", index + 1)
    end
  end

  puts "Created Cornerstone Tax Services with #{company.employees.count} employees"

  # Admin user for development
  platform_owner = User.find_or_initialize_by(email: User::PRIMARY_PLATFORM_OWNER_EMAIL)
  platform_owner.name = "Leon Shimizu" if platform_owner.name.blank?
  platform_owner.company ||= company
  platform_owner.organization ||= company.organization
  platform_owner.role = :super_admin
  platform_owner.active = true
  platform_owner.platform_owner = true
  platform_owner.save!

  puts "Created admin user: shimizutechnology@gmail.com"

  # =============================================================================
  # Seed placeholder companies for Cornerstone's clients (empty, ready to populate)
  # =============================================================================

  puts "\nSeeding placeholder client companies..."

  client_companies = [
    { name: "Island Bistro LLC", pay_frequency: "biweekly", city: "Dededo" },
    { name: "Pacific Auto Parts", pay_frequency: "biweekly", city: "Tamuning" },
    { name: "Guam Medical Clinic", pay_frequency: "biweekly", city: "Hagåtña" },
    { name: "Sunset Construction Co.", pay_frequency: "weekly", city: "Barrigada" }
  ]

  client_companies.each do |client_data|
    organization.companies.find_or_create_by!(name: client_data[:name]) do |c|
      c.city = client_data[:city]
      c.state = "GU"
      c.pay_frequency = client_data[:pay_frequency]
    end
  end

  puts "Created #{Company.count} companies total (including client placeholders)"
end

puts "\n✅ Seed complete!"
