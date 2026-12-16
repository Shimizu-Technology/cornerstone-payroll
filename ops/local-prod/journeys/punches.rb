# frozen_string_literal: true

# The journeys' persisted results, read as payroll_app in Kitchen's tenant
# context (journeys/run.sh runs this with staff.env), matched to this run's
# own actions: the phone punch with the phone journey's action key, for the
# phone worker, with location result inside; the kiosk punch with the kiosk
# journey's action key, for the kiosk worker, on the device that journey
# created and paired. Prints one PUNCH line per check.
#
#   rails runner journeys/punches.rb PHONE_ACTION_KEY KIOSK_ACTION_KEY KIOSK_DEVICE_ID
phone_key, kiosk_key, device_id = ARGV.first(3)
abort "usage: punches.rb PHONE_ACTION_KEY KIOSK_ACTION_KEY KIOSK_DEVICE_ID" unless [ phone_key, kiosk_key, device_id ].all?(&:present?)
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read).fetch("timekeeping")
kitchen = TenantScope.as_system(reason: "Find Kitchen for the journey check") do
  Company.demo.find_by!("test_workspace_manifest ->> 'demo_fixture_key' = ?", fixtures.fetch("company"))
end
employee = lambda do |key|
  person = DemoCompany::Roster.find_person(fixtures.fetch("company"), key: key)
  Employee.find_by!(company: kitchen, ssn_encrypted: DemoCompany::Roster.ssn_variants(person))
end
phone_worker, kiosk_worker = fixtures.fetch("workers").partition { |worker| !worker["kiosk_pin"] }.map { |list| list.first.fetch("employee") }

failed = false
TenantScope.with_company(kitchen.id) do
  abort "staff web must read as payroll_app" unless ActiveRecord::Base.connection.select_value("SELECT current_user") == "payroll_app"
  phone = TimekeepingPunch.find_by(company_id: kitchen.id, client_action_key: phone_key, employee_id: employee.call(phone_worker).id,
    capture_channel: "phone", punch_type: "clock_in", undone_at: nil)
  result = phone&.metadata&.dig("location_check", "result")
  failed ||= result != "inside"
  puts "PUNCH phone #{phone_worker} id=#{phone&.id.inspect} location=#{result.inspect}"

  kiosk = TimekeepingPunch.find_by(company_id: kitchen.id, client_action_key: kiosk_key, employee_id: employee.call(kiosk_worker).id,
    capture_channel: "kiosk", punch_type: "clock_in", undone_at: nil)
  device = kiosk && TimekeepingKioskDevice.find_by(id: kiosk.kiosk_device_id, company_id: kitchen.id)
  failed ||= device.nil? || device.id.to_s != device_id.to_s || device.paired_at.nil?
  puts "PUNCH kiosk #{kiosk_worker} id=#{kiosk&.id.inspect} device=#{device&.id.inspect}"
end
exit(failed ? 1 : 0)
