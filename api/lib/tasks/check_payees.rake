# frozen_string_literal: true

namespace :check_payees do
  desc "List the saved payees one company's past payments suggest; set APPLY=true to save them"
  task seed: :environment do
    company_id = Integer(ENV.fetch("COMPANY_ID", ""), 10, exception: false)
    abort "COMPANY_ID is required." unless company_id&.positive?

    apply = ENV["APPLY"] == "true"
    result = nil
    TenantScope.with_company(company_id) do
      result = CheckPayees::Seeder.new(company: Company.find(company_id)).call(apply: apply)
    end

    # Printed from the candidates the run read under its lock: no second query
    # after the commit, so the list matches what was saved.
    invalid = result[:invalid].index_by { |row| row[:name] }
    result[:candidates].each do |candidate|
      line = "#{candidate.name}: #{candidate.payments} payments, default type #{candidate.default_check_type}"
      line += " (can't be saved: #{invalid[candidate.name][:errors].join('; ')})" if invalid.key?(candidate.name)
      puts line
    end
    puts result.except(:candidates).merge(applied: apply).to_json
  rescue ActiveRecord::ActiveRecordError, CheckWriteLock::Error => e
    abort "Seeding saved payees failed (#{e.class}). No changes were saved."
  end
end
