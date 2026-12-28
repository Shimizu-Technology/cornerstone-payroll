# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollReminderConfigsController < BaseController
        before_action :require_manager_or_admin!, only: [ :update, :test ]

        # GET /api/v1/admin/payroll_reminder_config
        def show
          config = current_company.payroll_reminder_config || current_company.build_payroll_reminder_config
          render json: { payroll_reminder_config: serialize(config) }
        end

        # PUT /api/v1/admin/payroll_reminder_config
        def update
          current_company.with_lock do
            config = current_company.payroll_reminder_config || current_company.build_payroll_reminder_config
            config.lock! if config.persisted?
            revalidate_current_company_write_access!(capability: :manage_client_configuration)

            if config.update(config_params)
              render json: { payroll_reminder_config: serialize(config) }
            else
              render json: { errors: config.errors.full_messages }, status: :unprocessable_entity
            end
          end
        end

        # POST /api/v1/admin/payroll_reminder_config/test
        def test
          config = current_company.payroll_reminder_config
          unless config&.enabled? && config.recipients.present?
            return render json: { error: "Reminders must be enabled with at least one recipient" }, status: :unprocessable_entity
          end

          unless StagingMailTransport.available?
            return render json: { error: "Email service not configured" }, status: :unprocessable_entity
          end

          from_email = ENV["RESEND_FROM_EMAIL"].presence || ENV["MAILER_FROM_EMAIL"].presence
          unless from_email.present?
            return render json: { error: "From email not configured" }, status: :unprocessable_entity
          end

          failures = []
          captured = 0
          sent = 0
          # The test goes where reminders go: not to a login that is off,
          # whose access ended, or that can't open this company, and once per
          # mailbox. An address with no login gets it without the company name.
          recipients = PayrollReminderRecipients.for(current_company, config.recipients, one_per_mailbox: true).reject(&:same_mailbox_as)
          recipients.each do |recipient|
            email = recipient.email
            # Read again right before this send, past the request's query cache:
            # access can end while earlier ones go out.
            recipient = User.uncached { PayrollReminderRecipients.for(current_company, [ email ]).first }
            unless recipient.sendable?
              failures << { email: email, error: PayrollReminderRecipients.note(recipient, firm_ops: false) }
              next
            end
            company_name = current_company.name if recipient.login?
            payload = {
              from: from_email,
              to: email,
              subject: company_name ? "Test: Payroll Reminder for #{company_name}" : "Test: Payroll Reminder",
              html: test_email_html(company_name)
            }
            # Resolve content before the final permission check. Release the
            # short authorization transaction before calling the provider.
            User.transaction do
              revalidate_current_company_write_access!(capability: :manage_client_configuration)
            end
            unless DemoOutbound.permit?(company: current_company, email: email, channel: "payroll_reminder_test")
              failures << { email: email, error: Company::DEMO_RECIPIENT_REFUSED_MESSAGE }
              next
            end

            begin
              result = DemoOutbound.scoped(current_company) { StagingMailTransport.deliver(payload) }
              StagingOutboundPolicy.staging? && result["staging_captured"] ? captured += 1 : sent += 1
            rescue StandardError => e
              if StagingOutboundPolicy.staging?
                Rails.logger.error("[PayrollReminderTest] Failed company=#{current_company.id}: #{e.class}; content redacted")
                failures << { error: "#{e.class}; content redacted" }
              else
                failures << { email: email, error: e.message }
              end
            end
          end

          if StagingOutboundPolicy.staging?
            message = if sent.zero? && failures.empty?
              "#{captured} recipient(s) captured in staging; no email was sent."
            else
              "Test email sent to #{sent} recipient(s); #{captured} captured in staging; #{failures.size} failed."
            end
            return render json: { message: message, sent: sent, captured: captured, failed: failures.size },
                          status: failures.size == recipients.size ? :unprocessable_entity : :ok
          end

          if failures.size == recipients.size
            render json: { error: "Failed to send test email: #{failures.first[:error]}" }, status: :unprocessable_entity
          elsif failures.any?
            render json: { message: "Test email sent to #{recipients.size - failures.size} of #{recipients.size} recipient(s). #{failures.size} failed." }
          else
            render json: { message: "Test email sent to #{recipients.size} recipient(s)" }
          end
        end

        # GET /api/v1/admin/payroll_reminder_config/logs
        def logs
          logs = current_company.payroll_reminder_logs
                                .includes(:pay_period)
                                .order(sent_at: :desc)
                                .limit(50)
          # An approval reminder keeps its pay run in its delivery record.
          run_ids = logs.filter_map { |log| log.reminded_pay_period_id unless log.pay_period_id }
          runs = current_company.pay_periods.where(id: run_ids).index_by(&:id)

          render json: {
            logs: logs.map { |log|
              entry = {
                id: log.id,
                reminder_type: log.reminder_type,
                sent_at: log.sent_at,
                recipients_snapshot: log.delivered_recipients,
                not_delivered_recipients: log.not_delivered_recipients,
                delivery_unknown_recipients: log.delivery_unknown_recipients,
                skipped_recipients: log.skipped_recipients,
                expected_pay_date: log.expected_pay_date,
                # The payday a files_due / approval_due reminder was sent for,
                # kept even if the pay period's payday changes later.
                scheduled_pay_date: log.scheduled_pay_date,
                cycle_start_date: log.cycle_start_date,
                cycle_end_date: log.cycle_end_date
              }

              pay_period = log.pay_period || runs[log.reminded_pay_period_id.to_i]
              if pay_period
                entry[:pay_period] = {
                  id: pay_period.id,
                  start_date: pay_period.start_date,
                  end_date: pay_period.end_date,
                  pay_date: pay_period.pay_date,
                  status: pay_period.status
                }
              end

              entry
            }
          }
        end

        private

        def config_params
          params.require(:payroll_reminder_config).permit(:enabled, :days_before_due, :send_overdue_alerts, recipients: [])
        end

        def serialize(config)
          firm_ops = ModuleSwitch.on?(current_company, ModuleSwitch::FIRM_OPS_KEY)
          # Read the way the reminder job reads it (PayrollReminderRecipients).
          recipients = PayrollReminderRecipients.for(current_company, config.recipients, one_per_mailbox: true)
          {
            id: config.id,
            enabled: config.enabled,
            recipients: config.recipients || [],
            # Why an address gets less than the full reminder, or nothing.
            recipient_notes: recipients.filter_map do |recipient|
              note = PayrollReminderRecipients.note(recipient, firm_ops: firm_ops)
              note && { email: recipient.email, note: note, gets_nothing: !recipient.sendable? || (firm_ops && recipient.kind == "viewer") }
            end,
            # Said at the top of the page when nobody on the list gets them.
            reach_warning: PayrollReminderRecipients.reach_warning(recipients, firm_ops: firm_ops),
            days_before_due: config.days_before_due,
            send_overdue_alerts: config.send_overdue_alerts,
            # Files due / Approve by replace Create payroll / Upcoming while on.
            firm_ops_enabled: firm_ops,
            created_at: config.created_at,
            updated_at: config.updated_at
          }
        end

        # company_name nil: an address with no login, told nothing about the company.
        def test_email_html(company_name)
          purpose = if company_name
            "payroll reminders are properly configured for <strong style=\"color: #111827;\">#{CGI.escapeHTML(company_name)}</strong>."
          else
            "payroll reminders reach this address."
          end
          <<~HTML
            <!doctype html>
            <html>
              <head><meta charset="utf-8"></head>
              <body style="margin: 0; padding: 0; background-color: #f3f4f6; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif;">
                <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color: #f3f4f6;">
                  <tr>
                    <td align="center" style="padding: 40px 16px;">
                      <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width: 500px; background-color: #ffffff; border: 1px solid #e5e7eb; border-radius: 12px; overflow: hidden;">
                        <tr><td style="height: 4px; background: linear-gradient(90deg, #2563eb, #3b82f6); font-size: 0;">&nbsp;</td></tr>
                        <tr>
                          <td style="padding: 32px; text-align: center;">
                            <p style="margin: 0 0 8px 0; color: #22c55e; font-size: 11px; letter-spacing: 0.18em; text-transform: uppercase; font-weight: 700;">Test Successful</p>
                            <h1 style="margin: 0 0 12px 0; color: #111827; font-size: 22px; font-weight: 700;">Payroll Reminders Are Working</h1>
                            <p style="margin: 0; font-size: 14px; line-height: 1.7; color: #6b7280;">
                              This is a test email from <strong style="color: #111827;">Cornerstone Payroll</strong> confirming that
                              #{purpose}
                            </p>
                          </td>
                        </tr>
                      </table>
                    </td>
                  </tr>
                </table>
              </body>
            </html>
          HTML
        end
      end
    end
  end
end
