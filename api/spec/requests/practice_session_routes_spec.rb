# frozen_string_literal: true

require "rails_helper"

# Walks every route in the app with a live practice pass. Outside the two
# places a pass opens (the client site and the employee app), a pass is a 401,
# or, where no sign-in is read, worth exactly as much as a made-up token. A new
# route, or a controller that verifies tokens its own way, is covered without
# editing this spec.
RSpec.describe "A practice pass on every route", type: :request do
  include PracticeSessionHelpers

  # What a client's pass may call outside api/v1/client, pinned here so that
  # adding to it is a decision.
  CLIENT_EXTRAS = %w[
    api/v1/auth#me api/v1/companies#index api/v1/notification_settings#show api/v1/notification_settings#update
    api/v1/release_notes#index api/v1/release_notes#mark_read api/v1/release_notes#screenshot api/v1/release_notes#unread_count
    api/v1/activity_heartbeats#create api/v1/practice_sessions#show api/v1/practice_sessions#destroy
  ].freeze
  EMPLOYEE_EXTRAS = %w[api/v1/practice_sessions#show api/v1/practice_sessions#destroy].freeze
  # For path parts that only accept some shapes.
  FILLERS = [ "1", "a" * 43, "invite", "2026-01-01_2026-01-15", "2026-01-01", "2026", "terms", "apple-touch-180", "logo", "w2", "1.webmanifest" ].freeze

  EXPLICIT = {
    "api/v1/public/employee_terms#document" => "/api/v1/public/employee_terms/terms/1",
    "api/v1/public/tenant_branding#logo" => "/api/v1/public/tenant_branding/logo/practice-finch/#{'0' * 16}.png",
    "api/v1/public/tenant_branding#icon" => "/api/v1/public/tenant_branding/icons/practice-finch/v1-#{'0' * 16}-icon-192.png",
    "api/v1/public/tax_intake#upload" => "/api/v1/public/tax_intake/submissions/#{SecureRandom.uuid}/documents"
  }.freeze

  def api_routes
    @api_routes ||= Rails.application.routes.routes.flat_map do |route|
      controller, action = route.defaults.values_at(:controller, :action)
      next [] unless controller && action && controller.start_with?("api/")

      spec = route.path.spec.to_s.delete_suffix("(.:format)")
      route.verb.to_s.split("|").map(&:strip).reject(&:empty?).map { |verb| [ verb, spec, "#{controller}##{action}" ] }
    end.uniq
  end

  def path_for(verb, spec, name)
    candidates = FILLERS.map { |filler| spec.gsub(/\(.*?\)/, "").gsub(/[:*]\w+/, filler) }
    [ EXPLICIT[name], *candidates ].compact.each do |path|
      found = Rails.application.routes.recognize_path(path, method: verb)
      return path if "#{found[:controller]}##{found[:action]}" == name
    rescue ActionController::RoutingError
      next
    end
    nil
  end

  def status(verb, path, headers)
    integration_session.reset!
    process(verb.downcase.to_sym, path, headers: headers)
    response.status
  end

  def sweep(pass, origin:, opened:)
    unfilled = []
    better_than_nothing = []
    checked = 0
    api_routes.each do |verb, spec, name|
      next if opened.call(name)
      next unfilled << "#{verb} #{spec}" unless (path = path_for(verb, spec, name))

      checked += 1
      headers = { "Origin" => origin, "X-Company-Id" => demo.id.to_s, "X-Employee-Link-Id" => link.id.to_s }
      with_pass = status(verb, path, headers.merge("Authorization" => "Bearer #{pass}"))
      next if with_pass == 401

      made_up = status(verb, path, headers.merge("Authorization" => "Bearer made-up-token"))
      better_than_nothing << "#{verb} #{spec} (#{name}) answered #{with_pass} to a pass and #{made_up} to a made-up token" if with_pass != made_up
    end
    expect(unfilled).to be_empty, "Add a FILLERS value that reaches:\n#{unfilled.join("\n")}"
    expect(better_than_nothing).to be_empty, better_than_nothing.join("\n")
    checked
  end

  it "is worth nothing outside the client site" do
    checked = sweep(practice_pass(manager), origin: PracticeSessionHelpers::STAFF_ORIGIN,
      opened: ->(name) { name.start_with?("api/v1/client/") || CLIENT_EXTRAS.include?(name) })
    expect(checked).to be > 1_500
  end

  it "is worth nothing outside the employee app" do
    checked = sweep(practice_pass(employee), origin: employee_site,
      opened: ->(name) { (name.start_with?("api/v1/employee_portal/") && !name.include?("/reactivations#")) || EMPLOYEE_EXTRAS.include?(name) })
    expect(checked).to be > 1_500
  end

  it "is only read where a pass is meant to sign someone in" do
    Rails.application.eager_load!
    readers = ObjectSpace.each_object(Class).select { |klass| klass < ActionController::Metal && klass.include?(PracticePassSignIn) }
    roots = readers.reject { |klass| readers.include?(klass.superclass) }.map(&:name)
    expect(roots).to contain_exactly("ApplicationController", "Api::V1::EmployeePortal::BaseController")
  end
end
