# frozen_string_literal: true

# How many clients a firm has against its plan's client limit, in the words
# the New client form shows before anything is typed and the server's
# refusal repeats when the limit is reached.
#
# The count is Organization#save_company_within_client_limit!'s: active live
# payroll clients (PlatformEntitlements::Capacity), against
# organizations.client_limit, which the entitlement updater keeps in step with
# the firm's package. Only a platform administrator (super admin, Shimizu
# Technology) raises a firm's limit (Organization package, or Organizations).
module NewClientCapacity
  module_function

  def call(organization, viewer:)
    count = PlatformEntitlements::Capacity.active_live_payroll_client_count(organization)
    limit = organization.client_limit
    at_limit = !limit.nil? && count >= limit
    can_raise = StaffRolePolicy.allowed?(viewer, :manage_platform)
    {
      count: count,
      limit: limit,
      unlimited: limit.nil?,
      remaining: limit && [ limit - count, 0 ].max,
      at_limit: at_limit,
      can_raise_limit: can_raise,
      message: message(count: count, limit: limit, at_limit: at_limit),
      next_step: (next_step(can_raise) if at_limit)
    }
  end

  def message(count:, limit:, at_limit:)
    clients = "#{count} #{count == 1 ? 'client' : 'clients'}"
    return "Your firm has #{clients}. Your plan has no client limit." if limit.nil?
    return "Client limit reached: your firm has #{count} of #{limit} clients, the most its plan allows." if at_limit

    left = limit - count
    "Your firm has #{count} of #{limit} clients. You can add #{left} more."
  end

  def next_step(can_raise)
    counted = "Demos, practice copies and inactive clients don't count."
    if can_raise
      "You can raise the limit in Organizations, or mark a client you no longer run payroll for as inactive. #{counted}"
    else
      "Shimizu Technology, your platform administrator, sets your firm's client limit: ask them to raise it. " \
        "Or mark a client you no longer run payroll for as inactive. #{counted}"
    end
  end

  # The refusal's one-line error: the same words as the form.
  def refusal(organization, viewer:)
    capacity = call(organization, viewer: viewer)
    [ capacity, [ capacity[:message], capacity[:next_step] ].compact.join(" ") ]
  end
end
