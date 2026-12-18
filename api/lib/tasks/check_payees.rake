# frozen_string_literal: true

namespace :check_payees do
  desc "List the saved payees one company's past payments suggest; set APPLY=true to save them"
  task seed: :environment do
    company_id = Integer(ENV.fetch("COMPANY_ID", ""), 10, exception: false)
    abort "COMPANY_ID is required." unless company_id&.positive?

    apply = ENV["APPLY"] == "true"
    TenantScope.with_company(company_id) do
      company = Company.find(company_id)
      seeder = CheckPayees::Seeder.new(company: company)
      result = seeder.call(apply: apply)
      invalid = result[:invalid].index_by { |row| row[:name] }
      seeder.candidates.each do |candidate|
        line = "#{candidate.name}: #{candidate.payments} payments, default type #{candidate.default_check_type}"
        line += " (can't be saved: #{invalid[candidate.name][:errors].join('; ')})" if invalid.key?(candidate.name)
        puts line
      end
      puts result.merge(applied: apply).to_json
    end
  rescue ActiveRecord::ActiveRecordError => e
    abort "Seeding saved payees failed (#{e.class}). No changes were saved."
  end
end
