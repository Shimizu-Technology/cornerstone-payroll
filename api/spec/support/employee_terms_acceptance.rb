# frozen_string_literal: true

# Why this exists: the employee API refuses a link that hasn't accepted the
# Terms version in effect (EmployeePortal::BaseController#require_current_terms_acceptance!).
# Hundreds of employee specs create links directly, without the sign-up audit
# row that records acceptance, and are about something else entirely.
#
# What it does, and only this: a link with NO recorded acceptance at all counts
# as having accepted the version in effect. Any recorded acceptance is used as
# is, so a link that agreed to an earlier version is still asked, and the
# acceptance endpoint still writes its row (the isolation matrix records an
# earlier answer first to check exactly that).
#
# Specs about the gate itself tag `terms_gate: true` to read only what was
# actually recorded (spec/requests/employee_terms_acceptance_spec.rb).
RSpec.configure do |config|
  config.before do |example|
    next if example.metadata[:terms_gate]

    allow(EmployeeTermsAcceptance).to receive(:accepted_version).and_wrap_original do |original, link|
      original.call(link) || EmployeeTermsVersion.current&.version
    end
  end
end
