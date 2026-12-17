# frozen_string_literal: true

# Runs in the worker's environment (payroll_app; acceptance.sh): sends
# Kitchen's overdue payroll reminder through PayrollReminderService's own
# path (ARGV: config id, pay period id), as the daily job would, so the
# approved recipient is captured and the unapproved one suppressed.
config_id, period_id = ARGV.map { |value| Integer(value) }
TenantScope.as_system(reason: "Send the local mirror's capture-test reminder") do
  config = PayrollReminderConfig.find(config_id)
  period = PayPeriod.find(period_id)
  PayrollReminderService.send(:send_period_reminder, config, period, "overdue")
  log = PayrollReminderLog.where(company_id: config.company_id, pay_period_id: period.id, reminder_type: "overdue").order(:id).last
  puts "REMINDER #{JSON.generate(log_id: log&.id, recipients_snapshot: log&.recipients_snapshot)}"
end
