# frozen_string_literal: true

require "uri"

# Who operations emails go to and come from: the ERROR_ALERT_* settings that
# ErrorAlertSubscriber and the new web address alert share
# (docs/runbooks/BACKUPS_AND_ALERTS.md).
module OpsAlertMail
  module_function

  def recipients(env = ENV)
    env["ERROR_ALERT_RECIPIENTS"].to_s
      .split(",")
      .map { |address| address.strip.downcase }
      .reject(&:empty?)
      .select { |address| address.match?(URI::MailTo::EMAIL_REGEXP) }
      .uniq
  end

  def from_email(env = ENV)
    (env["ERROR_ALERT_FROM_EMAIL"].presence ||
      env["RESEND_FROM_EMAIL"].presence ||
      env["MAILER_FROM_EMAIL"].presence).to_s.strip
  end
end
