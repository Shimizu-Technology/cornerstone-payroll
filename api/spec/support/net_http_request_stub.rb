# frozen_string_literal: true

# Stubs Net::HTTP#request on each new connection instead of with
# allow_any_instance_of, which RSpec refuses once a module that defines
# #request is prepended to Net::HTTP. The retirement verifiers prepend their
# network fences the first time one runs, so in a random order any later spec
# that used allow_any_instance_of(Net::HTTP) for #request failed.
module NetHttpRequestStub
  # The block gets (original, http, request, *args, &block), where original
  # is the connection's real #request.
  def stub_net_http_request(&handler)
    allow(Net::HTTP).to receive(:new).and_wrap_original do |new_connection, *args, &init|
      new_connection.call(*args, &init).tap do |http|
        allow(http).to receive(:request).and_wrap_original do |original, request, *rest, &block|
          handler.call(original, http, request, *rest, &block)
        end
      end
    end
  end
end

RSpec.configure { |config| config.include NetHttpRequestStub }
