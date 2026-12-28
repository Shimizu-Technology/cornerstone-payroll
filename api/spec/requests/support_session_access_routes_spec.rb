# frozen_string_literal: true

require "rails_helper"

# Walks the app's real routes: every POST, PUT, PATCH and DELETE has to be
# named once in config/support_session_access.yml as refused under a support
# session, already refusing it in its own way, or allowed. A new route that
# isn't fails here with a sentence saying what to do.
RSpec.describe "Support session access list", type: :request do
  let(:list) { SupportSessionRefusal.list }
  let(:write_routes) do
    Rails.application.routes.routes.filter_map do |route|
      controller = route.defaults[:controller]
      action = route.defaults[:action]
      next unless controller && action && route.verb.to_s.match?(/\b(POST|PUT|PATCH|DELETE)\b/)

      { controller: controller, action: action.to_s, label: "#{route.verb} #{route.path.spec.to_s.delete_suffix('(.:format)')}" }
    end.uniq { |route| [ route[:controller], route[:action] ] }
  end

  def controller_class(path)
    "#{path.camelize}Controller".safe_constantize
  end

  def refused_actions
    list.fetch("refused").transform_values { |entry| entry.fetch("actions").map(&:to_s) }
  end

  def already_refusing_actions
    list.fetch("already_refuses").reject { |_, entry| entry.key?("base") }.transform_values { |entry| entry.fetch("actions").map(&:to_s) }
  end

  def already_refusing_bases
    list.fetch("already_refuses").values.select { |entry| entry.key?("base") }
  end

  def allowed_prefixes
    list.fetch("allowed").fetch("no staff sign-in")
  end

  def allowed_actions
    list.fetch("allowed").fetch("by action").transform_values { |actions| actions.map(&:to_s) }
  end

  def allowed_controllers
    list.fetch("allowed").except("no staff sign-in", "by action").values.flatten
  end

  def classifications(controller, action)
    found = []
    found << "refused" if refused_actions.fetch(controller, []).include?(action)
    found << "already_refuses" if already_refusing_actions.fetch(controller, []).include?(action)
    klass = controller_class(controller)
    already_refusing_bases.each do |entry|
      found << "already_refuses (#{entry.fetch('base')})" if klass && klass <= entry.fetch("base").constantize
    end
    found << "allowed (no staff sign-in)" if allowed_prefixes.any? { |prefix| prefix.end_with?("/") ? controller.start_with?(prefix) : controller == prefix }
    found << "allowed by action" if allowed_actions.fetch(controller, []).include?(action)
    found << "allowed" if allowed_controllers.include?(controller)
    found
  end

  it "names every write route exactly once" do
    expect(write_routes.size).to be > 1000

    problems = write_routes.filter_map do |route|
      found = classifications(route[:controller], route[:action])
      next if found.one?

      where = "#{route[:label]} (#{route[:controller]}##{route[:action]})"
      if found.empty?
        "#{where} isn't in config/support_session_access.yml. Add it under `refused` if it sends an invite, " \
          "creates or changes a login, resets sign-in, shows or changes a PIN or key, or gives or takes away access " \
          "or signing authority; under `already_refuses` if it refuses Sign in as on its own (say how); otherwise " \
          "under `allowed`, by action if its controller has refused actions."
      else
        "#{where} is listed more than once (#{found.join(', ')}). Keep only the one that's true."
      end
    end
    expect(problems).to be_empty, problems.join("\n")
  end

  it "names only routes that exist, and lists a whole controller as allowed only when none of it is refused" do
    routes = write_routes.map { |route| [ route[:controller], route[:action] ] }
    controllers = routes.map(&:first).uniq
    stale = []
    { "refused" => refused_actions, "already_refuses" => already_refusing_actions, "allowed by action" => allowed_actions }.each do |section, map|
      map.each do |controller, actions|
        actions.each { |action| stale << "#{section}: #{controller}##{action}" unless routes.include?([ controller, action ]) }
      end
    end
    allowed_controllers.each { |controller| stale << "allowed: #{controller}" unless controllers.include?(controller) }
    expect(stale).to be_empty, "No such write route; remove these from config/support_session_access.yml:\n#{stale.join("\n")}"

    mixed = allowed_controllers & (refused_actions.keys + already_refusing_actions.keys)
    expect(mixed).to be_empty, "List these controllers' allowed actions under `by action`: #{mixed.join(', ')}"
  end

  it "refuses each listed action in a controller that runs the refusal" do
    refused_actions.each_key do |controller|
      klass = controller_class(controller)
      expect(klass).to be_present, "#{controller} has no controller class"
      expect(klass.ancestors).to include(SupportSessionRefusal), "#{klass} doesn't include SupportSessionRefusal"
      expect(klass.private_method_defined?(:send_action) || klass.method_defined?(:send_action)).to be(true)
    end
    list.fetch("refused").each_value do |entry|
      expect(SupportSessionRefusal::MESSAGES).to have_key(entry.fetch("message"))
    end
  end

  it "keeps every already-refusing base's refusal on each controller under it" do
    controllers = write_routes.map { |route| route[:controller] }.uniq
    already_refusing_bases.each do |entry|
      base = entry.fetch("base").constantize
      filter = entry.fetch("filter").to_sym
      covered = controllers.filter_map { |path| controller_class(path) }.select { |klass| klass <= base }
      expect(covered).not_to be_empty, "No write route is under #{base}"
      covered.each do |klass|
        filters = klass._process_action_callbacks.select { |callback| callback.kind == :before }.map(&:filter)
        expect(filters).to include(filter), "#{klass} skips #{filter}, so it no longer refuses a support session: list its actions instead"
      end
    end
  end
end
