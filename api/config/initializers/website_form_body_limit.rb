# frozen_string_literal: true

# Public Website form posts (#988) come from anonymous visitors, so their body
# is capped before Rails reads or parses it (ActionController parses params for
# its log line before any controller callback runs). A declared Content-Length
# over the cap is refused unread. Otherwise at most one byte past the cap is
# read, which also covers chunked bodies that declare no length, and the body
# Rails sees is replaced with exactly what was read.
class WebsiteFormBodyLimit
  MAX_BODY_BYTES = 16_384
  TOO_LARGE = {
    error: "This message is too long. Shorten it and try again.",
    code: "website_form_too_large"
  }.to_json.freeze

  def self.form_path?(env)
    WebsiteHostRegistry::PUBLIC_FORMS_PATH.match?(TenantSubdomainRegistry.cors_path(env["PATH_INFO"].to_s).to_s)
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless self.class.form_path?(env)
    return too_large if env["CONTENT_LENGTH"].to_i > MAX_BODY_BYTES

    body = env["rack.input"]&.read(MAX_BODY_BYTES + 1).to_s
    return too_large if body.bytesize > MAX_BODY_BYTES

    env["rack.input"] = StringIO.new(body)
    env["CONTENT_LENGTH"] = body.bytesize.to_s
    env.delete("HTTP_TRANSFER_ENCODING")
    @app.call(env)
  end

  private

  def too_large
    [ 413, { "content-type" => "application/json", "cache-control" => "no-store" }, [ TOO_LARGE ] ]
  end
end

Rails.application.config.middleware.insert_before Rails::Rack::Logger, WebsiteFormBodyLimit
