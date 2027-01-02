# frozen_string_literal: true

# Nothing answered to a practice pass (PracticeSession) is kept by a browser or
# a proxy, whichever controller answered and however it went.
class PracticePassNoStore
  def initialize(app)
    @app = app
  end

  def call(env)
    response = @app.call(env)
    response[1]["cache-control"] = "private, no-store" if env["HTTP_AUTHORIZATION"].to_s.start_with?("Bearer practice_")
    response
  end
end
