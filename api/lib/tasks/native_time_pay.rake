# frozen_string_literal: true

namespace :timekeeping do
  desc "Authorize a demo company to pay reviewed Payroll time from a date (dry-run unless APPLY=true). " \
       "COMPANY_ID, EXPECTED_COMPANY_NAME, STARTS_ON, optional ENDS_ON, ACTOR_USER_ID, REASON"
  task authorize_native_pay: :environment do |task|
    required = %w[COMPANY_ID EXPECTED_COMPANY_NAME STARTS_ON ACTOR_USER_ID REASON]
    missing = required.select { |key| ENV[key].blank? }
    abort "Missing required values: #{missing.join(', ')}" if missing.any?

    # Look the company up in system scope, then leave it: a company scope cannot
    # open inside the system scope while the RLS context guard is on.
    company = actor = nil
    TenantScope.as_system(reason: task.name) do
      company = Company.find(Integer(ENV.fetch("COMPANY_ID"), 10))
      actor = User.find(Integer(ENV.fetch("ACTOR_USER_ID"), 10))
      covering = NativeTimePayAuthorization.active.where(company_id: company.id).order(:starts_on).map do |row|
        "##{row.id} #{row.starts_on.iso8601}..#{row.ends_on&.iso8601 || 'open'}"
      end
      puts "company=##{company.id} #{company.name.inspect} demo=#{company.demo?} " \
           "phone_clock=#{ModuleSwitch.on?(company, Timekeeping::ShiftReview::SWITCH_KEY)}"
      puts "active_authorizations=#{covering.presence&.join(', ') || 'none'}"
    end
    puts "request starts_on=#{ENV.fetch('STARTS_ON')} ends_on=#{ENV['ENDS_ON'].presence || 'open'}"
    unless ENV["APPLY"] == "true"
      puts "DRY RUN ONLY. Re-run with APPLY=true after the values above are reviewed."
      next
    end

    TenantScope.with_company(company.id) do
      authorization = Timekeeping::NativePayOwnership.new(actor: actor).authorize!(
        company: company, expected_company_name: ENV.fetch("EXPECTED_COMPANY_NAME"),
        starts_on: ENV.fetch("STARTS_ON"), ends_on: ENV["ENDS_ON"].presence, reason: ENV.fetch("REASON")
      )
      puts "OK    authorization=##{authorization.id} starts_on=#{authorization.starts_on.iso8601} " \
           "ends_on=#{authorization.ends_on&.iso8601 || 'open'}"
    end
  rescue Timekeeping::NativePayOwnership::Error, ActiveRecord::RecordNotFound, ArgumentError => e
    abort "FAIL  timekeeping:authorize_native_pay #{e.message}"
  end

  desc "Revoke a Payroll time pay authorization (dry-run unless APPLY=true). AUTHORIZATION_ID, ACTOR_USER_ID, REASON"
  task revoke_native_pay: :environment do |task|
    required = %w[AUTHORIZATION_ID ACTOR_USER_ID REASON]
    missing = required.select { |key| ENV[key].blank? }
    abort "Missing required values: #{missing.join(', ')}" if missing.any?

    authorization = actor = nil
    TenantScope.as_system(reason: task.name) do
      authorization = NativeTimePayAuthorization.find(Integer(ENV.fetch("AUTHORIZATION_ID"), 10))
      actor = User.find(Integer(ENV.fetch("ACTOR_USER_ID"), 10))
    end
    puts "authorization=##{authorization.id} company=##{authorization.company_id} " \
         "#{authorization.starts_on.iso8601}..#{authorization.ends_on&.iso8601 || 'open'} revoked=#{authorization.revoked_at.present?}"
    unless ENV["APPLY"] == "true"
      puts "DRY RUN ONLY. Re-run with APPLY=true after the values above are reviewed."
      next
    end

    TenantScope.with_company(authorization.company_id) do
      Timekeeping::NativePayOwnership.new(actor: actor).revoke!(authorization_id: authorization.id, reason: ENV.fetch("REASON"))
      puts "OK    revoked authorization=##{authorization.id}"
    end
  rescue Timekeeping::NativePayOwnership::Error, ActiveRecord::RecordNotFound, ArgumentError => e
    abort "FAIL  timekeeping:revoke_native_pay #{e.message}"
  end
end
