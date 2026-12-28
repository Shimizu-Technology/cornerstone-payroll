# frozen_string_literal: true

# A support session (View As, or Clerk's Sign in as) acts with someone else's
# login, so an invite, a new login, a PIN or key, or a change to someone's
# sign-in or access would look like it came from them. Ordinary payroll work
# still runs under Sign in as; the actions named in
# config/support_session_access.yml do not.
#
# The refusal runs when the action is about to start, after every
# before_action (sign-in, role, record and switch checks), so whoever can't
# use the action anyway still gets that answer. Typed-PIN limits and step-up
# prompts (RecentVerification) stand aside for a listed action in a support
# session: it is refused, so it spends no PIN budget and asks for no
# verification it couldn't use.
module SupportSessionRefusal
  extend ActiveSupport::Concern

  ACCESS_MESSAGE = "Exit Sign in as first. Invites and changes to someone's sign-in or access go out under your own sign-in."
  KIOSK_MESSAGE = "Exit Sign in as first. Kiosk PINs, setup codes, kiosks and their settings are changed under your own sign-in."
  API_KEY_MESSAGE = "Exit Sign in as first. API keys and connection secrets are changed under your own sign-in."
  SIGNING_MESSAGE = "Exit Sign in as first. A sign-off carries your name, so give it under your own sign-in."

  MESSAGES = {
    "access" => ACCESS_MESSAGE,
    "employee_request" => OnboardingForms::Guard::IMPERSONATION_MESSAGE,
    "kiosk" => KIOSK_MESSAGE,
    "api_key" => API_KEY_MESSAGE,
    "signing" => SIGNING_MESSAGE
  }.freeze

  LIST_PATH = Rails.root.join("config/support_session_access.yml")

  # The checked-in list, read once.
  def self.list
    @list ||= YAML.safe_load_file(LIST_PATH).freeze
  end

  # { "controller_path" => { "action" => message } } for the refused section.
  def self.refused
    @refused ||= list.fetch("refused").each_with_object({}) do |(controller, entry), map|
      message = MESSAGES.fetch(entry.fetch("message"))
      actions = map[controller] ||= {}
      entry.fetch("actions").each { |action| actions[action.to_s] = message }
    end.transform_values(&:freeze).freeze
  end

  def self.refusal_message(controller_path, action_name)
    refused.dig(controller_path, action_name.to_s)
  end

  private

  def support_session_request?
    Current.impersonated_session? || @clerk_token_payload&.key?("act") == true
  end

  # True when this request is a support session calling a refused action.
  def support_session_refusal_pending?
    support_session_request? && SupportSessionRefusal.refusal_message(controller_path, action_name).present?
  end

  def send_action(method_name, *args)
    message = support_session_request? && SupportSessionRefusal.refusal_message(controller_path, action_name)
    return super unless message

    render json: { error: message, code: "impersonated" }, status: :forbidden
  end
end
