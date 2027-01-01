# frozen_string_literal: true

module TaxReturns
  # The words of a client status email (TaxReturns::StageNotice): what
  # happened and what the client should do next. It never carries an SSN,
  # a document name, a refund or tax amount, or anything from the return
  # beyond its tax year; the one amount is the firm's own balance due on the
  # "ready" email (IRC §7216: say what to do, not tax details).
  #
  # With portal access the email has one button to the client portal.
  # Without it, it gives the office phone and hours and has no link.
  module StageNoticeEmail
    # What each standard stage tells the client. What a stage has the client
    # do in the portal decides the email first, so the two always agree. With
    # nothing to do there, a standard stage that only gives news keeps its own
    # email, and any other stage sends the plain "update" one.
    TEMPLATE_KEYS = %w[intake_received documents_pending ready_to_sign filing ready_for_pickup update].freeze
    # Emails that aren't about a stage: staff asked for a document.
    OTHER_TEMPLATE_KEYS = %w[documents_requested bill_ready].freeze
    PORTAL_ACTION_TEMPLATES = {
      "documents_needed" => "documents_pending", "ready_to_sign" => "ready_to_sign", "ready_for_pickup" => "ready_for_pickup"
    }.freeze

    Content = Data.define(:template, :subject, :heading, :paragraphs, :action, :note)
    Office = Data.define(:name, :phone, :hours, :email, :portal_url)

    module_function

    def template_for(stage)
      by_action = PORTAL_ACTION_TEMPLATES[stage&.portal_action_kind.to_s]
      return by_action if by_action

      key = stage&.platform_default_key
      TEMPLATE_KEYS.include?(key) && !PORTAL_ACTION_TEMPLATES.value?(key) ? key : "update"
    end

    # The subject staff see before the move, without building the whole email.
    def subject_for(stage, tax_return)
      content(template_for(stage), tax_return: tax_return, stage_name: stage&.name, office: nil).subject
    end

    def content(template, tax_return:, stage_name:, office:)
      what = return_label(tax_return)
      case template
      when BillDelivery::TEMPLATE
        paragraphs = office&.portal_url.present? ? [ "Your bill is ready." ] : [ "Your bill is attached as a PDF." ]
        build(template, BillDelivery::SUBJECT, BillDelivery::SUBJECT, paragraphs,
          office: office, portal_line: "Sign in to see your bill.")
      when "intake_received"
        build(template, "We received your documents", "We have your documents",
          [ "Thanks for sending what we need for #{what}. We'll get in touch if we need anything else." ],
          office: office, portal_line: "You can check on it any time in your client portal.")
      when "documents_pending"
        build(template, "We need more information for your tax return", "We need a little more from you",
          [ "To keep working on #{what}, we need more information or documents from you." ],
          office: office, portal_line: "Sign in to your client portal to see what's needed and send it.",
          office_line: "Please call us and we'll tell you what's needed.")
      when "documents_requested"
        uploads_off = tax_return.respond_to?(:documents_enabled) && !tax_return.documents_enabled
        build(template, "Please send us something for #{what}", "We need something from you",
          [ "To keep working on #{what}, we need something from you." ],
          office: office, office_line: "Please call us and we'll tell you what's needed.",
          portal_line: uploads_off ? "Sign in to your client portal to see what's needed, then call us about how to get it to us." :
            "Sign in to your client portal to see what's needed and send it.")
      when "ready_to_sign"
        build(template, "Your tax return is ready for your review and signature", "Ready for your signature",
          [ "#{what.capitalize} is ready for you to review and sign. This is your e-file authorization " \
            "(Form 8879). We can file once it's signed." ],
          office: office, portal_line: "Sign in to your client portal to look it over. Then come by our office to sign, or call us to set a time.",
          office_line: "Please call us to set up a time to review and sign.")
      when "filing"
        build(template, "Your tax return has been sent for filing", "Your return is being filed",
          [ "#{what.capitalize} has been sent for filing. We'll let you know if anything else is needed." ],
          office: office, portal_line: "You can check on it any time in your client portal.")
      when "ready_for_pickup"
        balance = owed_cents(tax_return)
        due = balance.positive? ? "A balance of #{dollars(balance)} is due for our services. You can pay when you pick it up." : nil
        build(template, balance.positive? ? "Your tax return is ready: balance due" : "Your tax return is ready for pickup",
          "Your return is ready", [ "#{what.capitalize} is done and ready for you to pick up.", due ].compact,
          office: office, portal_line: "Your copy is also in your client portal.")
      else
        step = stage_name.to_s.squish.first(80).presence || "a new step"
        build("update", "An update on your tax return", "An update on your return",
          [ "#{what.capitalize} has moved to a new step: #{step}." ],
          office: office, portal_line: "You can check on it any time in your client portal.")
      end
    end

    # What the portal's "Your bill" and staff see as owed: a linked invoice's
    # own balance when it is the bill (TaxReturns::Bill). The staff preview's
    # sample return carries its own.
    def owed_cents(tax_return)
      tax_return.is_a?(TaxReturn) ? Bill.for(tax_return).balance_cents : tax_return&.balance_due_cents.to_i
    end

    def message(content, office:)
      brand = EmployeeEmails::Brand.new(name: office.name, app_name: nil, logo_url: nil, primary_color: nil,
        help_email: office.email)
      EmployeeEmails::Message.new(
        brand: brand, subject: content.subject, heading: content.heading, paragraphs: content.paragraphs,
        action: content.action, note: content.note, preheader: content.subject, header_subtitle: "Tax return update",
        footer_lines: [
          "You're getting this because you're a client of #{office.name}. To stop these emails, ask #{office.name}.",
          "Sent by #{EmployeeEmails::Message::PRODUCT} on behalf of #{office.name}"
        ]
      )
    end

    def build(template, subject, heading, paragraphs, office:, portal_line:, office_line: nil)
      if office&.portal_url.present?
        return Content.new(template: template, subject: subject, heading: heading, paragraphs: [ *paragraphs, portal_line ],
          action: { label: "Open my client portal", url: office.portal_url }, note: nil)
      end

      # No button, so the contact line is a paragraph (the layout shows a note only beside a button).
      Content.new(template: template, subject: subject, heading: heading,
        paragraphs: [ *paragraphs, office_line, office && contact_note(office) ].compact, action: nil, note: nil)
    end

    # "Questions? Call 671-555-0100 (Mon–Fri, 8 to 5)." Without a phone, the
    # firm's email; without either, just the firm's name.
    def contact_note(office)
      if office.phone.present?
        hours = office.hours.present? ? " (#{office.hours})" : ""
        "Questions? Call #{office.name} at #{office.phone}#{hours}."
      elsif office.email.present?
        "Questions? Reply to this email."
      else
        "Questions? Contact #{office.name}."
      end
    end

    def return_label(tax_return)
      return "your tax notice response" if tax_return&.return_type == "notice"

      year = tax_return&.tax_year
      year ? "your #{year} tax return" : "your tax return"
    end

    def dollars(cents)
      whole, part = cents.divmod(100)
      "$#{whole.to_s.reverse.scan(/\d{1,3}/).join(',').reverse}.#{part.to_s.rjust(2, '0')}"
    end
  end
end
