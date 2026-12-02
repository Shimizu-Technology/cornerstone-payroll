# frozen_string_literal: true

# Action Dispatch normally logs raw malformed JSON at debug level, before a
# controller can filter its parameters. Parse these requests once with that
# logging suppressed, then mask every parameter in downstream instrumentation.
class W9RequestPrivacy
  PATH = %r{\A/api/v1/(?:public/w9_invites|employee/w9|admin/w9_reviews)(?:/|\z)|\A/api/v1/(?:admin|client)/employees/[^/]+/w9(?:/|\z)}

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless PATH.match?(TenantSubdomainRegistry.cors_path(env["PATH_INFO"]).to_s)

    env["action_dispatch.parameter_filter"] = [ /\A/ ]
    request = ActionDispatch::Request.new(env)
    begin
      Rails.logger.silence { request.request_parameters } if request.media_type == "application/json"
    rescue ActionDispatch::Http::Parameters::ParseError
      return [ 400, { "content-type" => "application/json", "cache-control" => "no-store" }, [ '{"error":"Invalid W-9 request"}' ] ]
    end
    @app.call(env)
  end
end
