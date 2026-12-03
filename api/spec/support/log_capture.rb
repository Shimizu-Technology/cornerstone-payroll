# frozen_string_literal: true

module LogCapture
  def capture_rails_log
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    logger.level = :debug
    Rails.logger.broadcast_to(logger)
    yield
    output.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end
end
