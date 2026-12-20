# frozen_string_literal: true

namespace :phone_sign_in do
  desc "Try a phone sign-up on a throwaway Clerk account (docs/runbooks/PHONE_SIGN_IN_TURN_ON.md)"
  task check: :environment do
    result = PhoneSignInReadiness.check
    abort "NOT READY: #{result.problem}" unless result.ready?

    puts "READY: a phone-only account can sign up, and its password can't be reset by text."
  end
end
