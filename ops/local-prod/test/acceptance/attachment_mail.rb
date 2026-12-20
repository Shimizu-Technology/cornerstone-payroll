# frozen_string_literal: true

# Runs in the worker's environment (acceptance.sh): a test-only message with
# one attachment (ARGV: the file, the recipient), through the transport every
# sender uses (StagingMailTransport) inside Kitchen's demo scope, so its bytes
# and SHA-256 land in mail/attachments/<message_id>/. No application mail path
# attaches a file to a demo company's recipient today.
path, recipient = ARGV
TenantScope.as_system(reason: "Send the local mirror's attachment capture test") do
  kitchen = Company.find_by!("test_workspace_manifest ->> 'demo_fixture_key' = ?", "harbor-finch-kitchen")
  response = LocalDeployment::MailEvents.message(channel: "local_prod_attachment_probe", company: kitchen, upstream: [ recipient ]) do
    DemoOutbound.scoped(kitchen) do
      StagingMailTransport.deliver({ from: ENV.fetch("MAILER_FROM_EMAIL"), to: [ recipient ], subject: "Payroll register (attachment capture test)",
        text: "The payroll register is attached.", attachments: [ { filename: File.basename(path), content: File.binread(path).bytes } ] })
    end
  end
  puts "ATTACHMENT_MAIL #{JSON.generate(response)}"
end
