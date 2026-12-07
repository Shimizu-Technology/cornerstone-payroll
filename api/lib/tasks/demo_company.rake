# frozen_string_literal: true

require_relative "../rls_task"

namespace :demo do
  desc "Create an empty permanent demo company (ORGANIZATION_ID, ACTOR_ID, FIXTURE_KEY, NAME, optional PAY_FREQUENCY)"
  RlsTask.system create_company: :environment do
    organization = Organization.find(ENV.fetch("ORGANIZATION_ID"))
    actor = User.find(ENV.fetch("ACTOR_ID"))
    company = Current.set(user: actor) do
      DemoCompany::Create.new(
        organization: organization,
        actor: actor,
        name: ENV.fetch("NAME"),
        fixture_key: ENV.fetch("FIXTURE_KEY"),
        pay_frequency: ENV.fetch("PAY_FREQUENCY", "biweekly")
      ).call
    end
    puts "OK    demo:create_company id=#{company.id} fixture_key=#{company.test_workspace_manifest['demo_fixture_key']}"
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    abort "FAIL  demo:create_company #{e.message}"
  end
end

namespace :demo_company do
  print_w4_go_live_gates = lambda do |result|
    if result.employee_w4_requests_status
      status = result.employee_w4_requests_status[:status]
      detail = result.employee_w4_requests_status[:reason]
      puts "      employee_portal.features.w4_requests=#{status} (#{detail})"
    end
    puts "      W-4 go-live gates (W4GoLiveGates.for):"
    result.w4_go_live_gates.each do |mode, checks|
      puts "        [#{mode}]"
      checks.each do |check|
        badge = check[:status] == "passed" ? "PASS" : "FAIL"
        code_suffix = check[:status] == "passed" ? "" : " [#{check[:code]}]"
        puts format("          %-4s  %-22s %s%s — %s", badge, check[:key], check[:name], code_suffix, check[:detail])
      end
    end
  end

  # Not RlsTask.system: EnableFeatures manages its own company RLS scope so it
  # runs cleanly under RLS_CONTEXT_GUARD_MODE=raise without nested scopes.
  desc "Enable all demo-eligible module switches and seed synthetic feature data for one demo company (company_id, actor_id or COMPANY_ID/ACTOR_ID, optional REASON). Safe to rerun."
  task :enable_features, [ :company_id, :actor_id ] => :environment do |_task, args|
    raw_company_id = args[:company_id].presence || ENV.fetch("COMPANY_ID")
    raw_actor_id = args[:actor_id].presence || ENV.fetch("ACTOR_ID")
    reason = ENV["REASON"].presence || ModuleSwitch::DEMO_SETUP_REASON

    company, actor = TenantScope.as_system(reason: "Load demo company and operator for demo_company:enable_features") do
      [ Company.find(Integer(raw_company_id.to_s, 10)), User.find(Integer(raw_actor_id.to_s, 10)) ]
    end

    result = DemoCompany::EnableFeatures.new(company: company, actor: actor, reason: reason).call
    puts "OK    demo_company:enable_features company_id=#{result.company.id} name=#{result.company.name.inspect} " \
         "enabled=#{result.switches_enabled.size} already_on=#{result.switches_already_on.size} " \
         "left_off=#{result.switches_left_off.size} w4_ceremonies_created=#{result.w4_ceremonies_created.size}"
    puts "      enabled_switches=#{result.switches_enabled.join(',')}" if result.switches_enabled.any?
    puts "      already_on_switches=#{result.switches_already_on.join(',')}" if result.switches_already_on.any?
    puts "      left_off_switches=#{result.switches_left_off.keys.join(',')}"
    puts "      w9_ceremony=#{result.w9_ceremony_skipped_reason}"
    print_w4_go_live_gates.call(result)
    result.notes.each { |note| puts "      note=#{note}" }
  rescue DemoCompany::EnableFeatures::Refused, ModuleSwitch::Forbidden, ModuleSwitch::Invalid, ModuleSwitch::Conflict,
         ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, ArgumentError, KeyError => e
    abort "FAIL  demo_company:enable_features #{e.message}"
  end

  desc "Enable all demo-eligible module switches and seed synthetic feature data for all Harbor Finch demo companies in an organization (organization_id, actor_id or ORGANIZATION_ID/ACTOR_ID, optional REASON). Safe to rerun."
  task :enable_all_harbor_finch, [ :organization_id, :actor_id ] => :environment do |_task, args|
    raw_org_id = args[:organization_id].presence || ENV.fetch("ORGANIZATION_ID")
    raw_actor_id = args[:actor_id].presence || ENV.fetch("ACTOR_ID")
    reason = ENV["REASON"].presence || ModuleSwitch::DEMO_SETUP_REASON

    organization, actor = TenantScope.as_system(reason: "Load organization and operator for demo_company:enable_all_harbor_finch") do
      [ Organization.find(Integer(raw_org_id.to_s, 10)), User.find(Integer(raw_actor_id.to_s, 10)) ]
    end

    results = DemoCompany::EnableFeatures.enable_all_harbor_finch!(
      organization: organization,
      actor: actor,
      reason: reason
    )
    results.each do |result|
      puts "OK    demo_company:enable_all_harbor_finch company_id=#{result.company.id} name=#{result.company.name.inspect} " \
           "enabled=#{result.switches_enabled.size} already_on=#{result.switches_already_on.size} " \
           "left_off=#{result.switches_left_off.size} w4_ceremonies_created=#{result.w4_ceremonies_created.size}"
      print_w4_go_live_gates.call(result)
      result.notes.each { |note| puts "      note=#{note}" }
    end
  rescue DemoCompany::EnableFeatures::Refused, ModuleSwitch::Forbidden, ModuleSwitch::Invalid, ModuleSwitch::Conflict,
         ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, ArgumentError, KeyError => e
    abort "FAIL  demo_company:enable_all_harbor_finch #{e.message}"
  end

  # Not RlsTask.system: MultiYearHistory manages its own system and company scopes.
  desc "Set up the dedicated multi-year register import demo company (organization_id, actor_id or ORGANIZATION_ID/ACTOR_ID). Safe to rerun."
  task :seed_multi_year_history, [ :organization_id, :actor_id ] => :environment do |_task, args|
    raw_org_id = args[:organization_id].presence || ENV.fetch("ORGANIZATION_ID")
    raw_actor_id = args[:actor_id].presence || ENV.fetch("ACTOR_ID")
    organization, actor = TenantScope.as_system(reason: "Load organization and operator for demo_company:seed_multi_year_history") do
      [ Organization.find(Integer(raw_org_id.to_s, 10)), User.find(Integer(raw_actor_id.to_s, 10)) ]
    end

    result = DemoCompany::MultiYearHistory.new(organization: organization, actor: actor).call
    puts "OK    demo_company:seed_multi_year_history company_id=#{result.company.id} name=#{result.company.name.inspect} " \
         "created=#{result.company_created} switch_turned_on=#{result.switch_turned_on} history_recorded=#{result.history_recorded} " \
         "onboarding_id=#{result.onboarding.id} status=#{result.onboarding.status}"
  rescue DemoCompany::MultiYearHistory::Refused, ModuleSwitch::Error, PlatformEntitlements::ModuleNotEntitled,
         PriorProviderHistory::Authorization::NotAuthorized, ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, ArgumentError, KeyError => e
    abort "FAIL  demo_company:seed_multi_year_history #{e.message}"
  end
end
