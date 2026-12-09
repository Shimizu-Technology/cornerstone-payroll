# frozen_string_literal: true

# Tax staff grant writes need the actor's own fresh second factor whatever
# REQUIRE_MFA says (#970). Request specs that stub auth_disabled? and
# current_user have no Clerk claims, so this supplies a freshly verified
# second factor to every controller that has none.
module TaxStaffStepUpHelpers
  def fresh_second_factor_claims
    { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
  end

  def supply_fresh_second_factor!
    claims = fresh_second_factor_claims
    allow_any_instance_of(ApplicationController).to receive(:set_current_context).and_wrap_original do |original, *args|
      controller = original.receiver
      controller.instance_variable_set(:@clerk_token_payload, claims) if controller.instance_variable_get(:@clerk_token_payload).nil?
      original.call(*args)
    end
  end
end
