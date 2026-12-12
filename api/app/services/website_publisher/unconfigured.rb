# frozen_string_literal: true

module WebsitePublisher
  # Stands in when no static host is configured: every call refuses with
  # NotConfigured, so publish, rollback, domain, and teardown work fails
  # closed instead of pretending to succeed.
  class Unconfigured
    attr_reader :reason

    def initialize(reason)
      @reason = reason
    end

    %i[deploy restore unpublish attach_domain domain_ssl_status detach_domain].each do |name|
      define_method(name) { |**| raise NotConfigured, reason }
    end
  end
end
