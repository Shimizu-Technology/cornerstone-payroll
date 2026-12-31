# frozen_string_literal: true

module TaxReturns
  # Renders every client status email with a made-up office and return, for
  # design review (bin/rails tax_emails:preview). Nothing here reads the
  # database or a real client.
  module StageNoticeEmailPreview
    SampleReturn = Data.define(:tax_year, :return_type, :balance_due_cents, :documents_enabled)

    module_function

    def offices
      {
        portal: StageNoticeEmail::Office.new(name: "Harbor Example Tax Office", phone: "671-555-0100",
          hours: "Mon–Fri, 8am to 5pm", email: "office@harbor-tax.example.test", portal_url: "https://harbor-tax.example.test"),
        phone: StageNoticeEmail::Office.new(name: "Harbor Example Tax Office", phone: "671-555-0100",
          hours: "Mon–Fri, 8am to 5pm", email: "office@harbor-tax.example.test", portal_url: nil)
      }
    end

    def messages
      tax_return = SampleReturn.new(tax_year: 2026, return_type: "individual", balance_due_cents: 0, documents_enabled: true)
      owing = tax_return.with(balance_due_cents: 15_000)
      samples = {
        "intake_received" => [ tax_return, :portal ], "documents_pending" => [ tax_return, :portal ],
        "documents_pending_no_portal" => [ tax_return, :phone ], "documents_requested" => [ tax_return, :portal ],
        "documents_requested_no_portal" => [ tax_return, :phone ], "ready_to_sign" => [ tax_return, :portal ],
        "ready_to_sign_no_portal" => [ tax_return, :phone ], "filing" => [ tax_return, :portal ],
        "ready_for_pickup" => [ tax_return, :phone ], "ready_for_pickup_balance_due" => [ owing, :phone ],
        "update" => [ tax_return, :portal ]
      }
      samples.to_h do |name, (sample, office_key)|
        office = offices.fetch(office_key)
        template = name.sub(/_(no_portal|balance_due)\z/, "")
        content = StageNoticeEmail.content(template, tax_return: sample, stage_name: "Waiting on the IRS", office: office)
        [ name, StageNoticeEmail.message(content, office: office) ]
      end
    end

    # Writes <name>.html and <name>.txt for each email; returns the paths.
    def write!(dir)
      FileUtils.mkdir_p(dir)
      messages.flat_map do |name, message|
        html = File.join(dir, "#{name}.html")
        text = File.join(dir, "#{name}.txt")
        payload = message.payload(to: "client@example.test")
        headers = { "From" => EmployeeEmails::Message.from_header(message.brand.name, "Payroll <noreply@example.test>"),
                    "Reply-To" => payload[:reply_to], "Subject" => payload[:subject] }.compact
        File.write(html, message.html(preview: true))
        File.write(text, "#{headers.map { |key, value| "#{key}: #{value}" }.join("\n")}\n\n#{payload[:text]}")
        [ html, text ]
      end
    end
  end
end
