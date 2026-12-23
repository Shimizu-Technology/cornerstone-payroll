# frozen_string_literal: true

# The Solid Queue queue for Tax document work (config/queue.yml): malware
# scans, the daily Tax backup, the stuck-scan sweep and quarantine cleanup.
# It has its own worker, so ProductionReadiness and /health/dependencies both
# ask the same question: is a live worker polling it, and does that matter yet?
#
# It matters once a live (non-demo) organization has Tax Practice on. Before
# that a stopped Tax worker holds up nothing. A failed lookup counts as live,
# so an error never hides a stopped worker.
module TaxDocumentsQueue
  NAME = "tax_documents"
  HEARTBEAT_WINDOW = 5.minutes

  module_function

  # True when a Solid Queue worker with a recent heartbeat lists this queue,
  # by name, by a matching prefix wildcard ("tax_*") or by "*".
  def polled?(queue_process: SolidQueue::Process, now: Time.current)
    queue_process.where(kind: "Worker", last_heartbeat_at: (now - HEARTBEAT_WINDOW)..).pluck(:metadata).any? do |metadata|
      queues = metadata.is_a?(Hash) ? metadata.with_indifferent_access[:queues] : nil
      queues.to_s.split(",").map(&:strip).any? { |queue| matches?(queue) }
    end
  end

  def matches?(queue)
    queue == "*" || queue == NAME || (queue.end_with?("*") && NAME.start_with?(queue.delete_suffix("*")))
  end

  # [live, error]: whether any live organization has a Tax Practice switch
  # open, and the error if the lookup failed (then live is true).
  def live_tax_practice_state(lookup: method(:live_tax_practice_active?))
    [ lookup.call == true, nil ]
  rescue StandardError => error
    [ true, error ]
  end

  def live_tax_practice_active?
    TenantScope.as_system(reason: "Check whether any live organization has Tax Practice active") do
      OrganizationModuleSwitch.open.joins(:organization)
        .where(key: OrganizationModuleSwitch::TAX_PRACTICE_KEYS, organizations: { demo: false }).exists?
    end
  end
end
