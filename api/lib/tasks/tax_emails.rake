# frozen_string_literal: true

namespace :tax_emails do
  desc "Write every Tax client status email, with made-up data, to tmp/tax_email_previews (or DIR)"
  task preview: :environment do
    dir = ENV["DIR"].presence || Rails.root.join("tmp/tax_email_previews").to_s
    TaxReturns::StageNoticeEmailPreview.write!(dir).each { |path| puts path }
  end
end
