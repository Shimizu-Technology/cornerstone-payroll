# frozen_string_literal: true

module OnboardingForms
  # How a W-4 invite reaches a worker (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §3).
  # The tracker, W4Invite and the batch all ask here, so they never disagree.
  #
  # - An active employee app user whose company has online W-4 signing open
  #   gets the W-4 in the app, as before.
  # - Anyone else gets an emailed W-4 link when the company's link choice is
  #   on and the link gates pass.
  # - Otherwise the app route as before: an app user gets the request email,
  #   anyone else an app invite (or nothing, when the app is off).
  module W4Delivery
    module_function

    # The company sends links to workers who don't use the app.
    def link_enabled?(company, setting: OnboardingFormSetting.for(company))
      setting.w4_link_delivery? && W4LinkService.link_open_for?(company)
    end

    # The worker signs W-4s in the employee app.
    def app_user?(employee, link: :lookup, online_open: nil)
      link = EmployeeAppRollout.new(employee.company).latest_access(employee) if link == :lookup
      return false unless link&.active?

      online_open.nil? ? W4Request.online_open?(employee.company) : online_open
    end

    # :link or :app for one worker.
    def route_for(employee, link: :lookup, link_enabled: nil, online_open: nil)
      company = employee.company
      link_enabled = link_enabled?(company) if link_enabled.nil?
      return :app unless link_enabled

      app_user?(employee, link: link, online_open: online_open) ? :app : :link
    end
  end
end
