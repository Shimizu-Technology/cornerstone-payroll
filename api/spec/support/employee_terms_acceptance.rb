# frozen_string_literal: true

# The employee API refuses a link that hasn't accepted the Terms version in
# effect (EmployeePortal::BaseController#require_current_terms_acceptance!).
# Most specs create links directly, without the sign-up audit row that records
# acceptance, so by default a link with no recorded acceptance counts as having
# accepted the version in effect. A recorded acceptance is always used as is,
# so publishing a newer version still makes the app ask.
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
