require "rails_helper"

RSpec.describe "Cable request log filtering" do
  it "redacts the native ticket without changing the request used for authentication" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/cable?ticket=synthetic-cable-ticket&client_hint=2")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("ticket=[FILTERED]", "client_hint=2")
    expect(request.filtered_path).not_to include("synthetic-cable-ticket")
    expect(request.query_parameters["ticket"]).to eq("synthetic-cable-ticket")
  end
end

RSpec.describe "HR checklist request log filtering" do
  it "redacts note text in request parameters and URLs without changing the request" do
    environment = Rails.application.env_config.merge(
      Rack::MockRequest.env_for("/api/v1/admin/employees/1/hr_tasks/2?note=synthetic-checklist-note&lock_version=0")
    )
    request = ActionDispatch::Request.new(environment)

    expect(request.filtered_path).to include("note=[FILTERED]", "lock_version=0")
    expect(request.filtered_parameters).to include("note" => "[FILTERED]", "lock_version" => "0")
    expect(request.query_parameters.fetch("note")).to eq("synthetic-checklist-note")
  end
end
