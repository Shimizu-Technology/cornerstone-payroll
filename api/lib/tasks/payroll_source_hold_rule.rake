# frozen_string_literal: true

# W-F shadow report for PAYROLL_SOURCE_HOLD_RULE (design 5.2). Read-only: a
# rolled-back READ ONLY transaction, no locks, nothing sent. stdout is JSON
# with IDs, codes and counts only; the database target goes to stderr.
namespace :payroll_source do
  desc "Compare today's payment hold decision with the W-F rule for every approved or committed run " \
       "(read-only JSON, IDs/codes/counts only). Optional COMPANY_IDS=1,2"
  task hold_rule_shadow_report: :environment do
    company_ids = ENV["COMPANY_IDS"].presence&.split(",")&.map(&:strip)
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    target = [ config[:database], config[:host].presence || ENV["PGHOST"].presence || "local socket",
               config[:port] || ENV["PGPORT"] ].compact.join(" ")
    $stderr.puts "Database target: #{target} (env=#{Rails.env}); read-only, rolled back."
    $stderr.flush

    report = PayrollSourceHoldRuleShadowReport.new(company_ids: company_ids).call
    puts JSON.pretty_generate(report)
  rescue ArgumentError
    abort "COMPANY_IDS must be numbers separated by commas."
  end
end
