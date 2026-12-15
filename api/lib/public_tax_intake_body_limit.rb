# frozen_string_literal: true

require "json"
require "stringio"

# Caps an anonymous Public Personal Tax Intake questionnaire (#987) before
# Rails parses it, whatever its Content-Type (multipart included): a declared
# Content-Length over MAX_BODY_BYTES is refused, and a body without one
# (chunked) is read at most MAX_BODY_BYTES + 1 bytes, refused if it passes the
# cap, and otherwise handed on as a rewound buffer. It runs before
# MultipartUploadBodyLimit, so a multipart questionnaire is never buffered up
# to an upload's budget. Only the submissions path is capped here; document
# uploads are capped by MultipartUploadBodyLimit.
class PublicTaxIntakeBodyLimit
  PATH = %r{\A/api/v1/public/tax_intake/submissions/?\z}
  MAX_BODY_BYTES = 64 * 1024
  CHUNK_BYTES = 16 * 1024
  TOO_LARGE = { error: "The questionnaire is too large", code: "tax_intake_too_large" }.freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless env["REQUEST_METHOD"] == "POST" && guarded_path?(env)

    length = env["CONTENT_LENGTH"].presence
    return reject(env, chunked: false) if length && (!length.match?(/\A[0-9]+\z/) || length.to_i > MAX_BODY_BYTES)

    input = env["rack.input"]
    return @app.call(env) if !input || (length && env["HTTP_TRANSFER_ENCODING"].blank?)

    body = +""
    while (chunk = input.read([ CHUNK_BYTES, MAX_BODY_BYTES - body.bytesize + 1 ].min)) && !chunk.empty?
      body << chunk
      return reject(env, chunked: true) if body.bytesize > MAX_BODY_BYTES
    end
    env["rack.input"] = StringIO.new(body)
    env["CONTENT_LENGTH"] = body.bytesize.to_s
    env.delete("HTTP_TRANSFER_ENCODING")
    @app.call(env)
  end

  private

  def guarded_path?(env)
    PATH.match?(ActionDispatch::Journey::Router::Utils.normalize_path(env["PATH_INFO"].to_s))
  end

  # The refusal never reaches the controller, so it is recorded in
  # structured telemetry (no body, no taxpayer data) rather than
  # tax_audit_logs.
  def reject(env, chunked:)
    PayrollTelemetry.log(:warn, "tax_intake_body_too_large", chunked: chunked,
      declared_length: env["CONTENT_LENGTH"].to_s[/\A[0-9]{1,12}\z/]&.to_i, request_id: env["action_dispatch.request_id"])
    [ 413, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(TOO_LARGE) ] ]
  end
end
