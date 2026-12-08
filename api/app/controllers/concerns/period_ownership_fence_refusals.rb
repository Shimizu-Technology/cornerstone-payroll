# frozen_string_literal: true

# Renders the dated period ownership fence's refusal (p3.16, #889) as a 409
# with its stable code, whichever external intake or calendar action raised it.
module PeriodOwnershipFenceRefusals
  extend ActiveSupport::Concern

  included do
    rescue_from Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative do |error|
      render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
    end
  end
end
