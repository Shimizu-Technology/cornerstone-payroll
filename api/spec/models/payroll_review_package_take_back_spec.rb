# frozen_string_literal: true

require "rails_helper"

# Piece 2a: who took a change request back and when is written once, beside
# the request, and never changes; the database holds the same shape.
RSpec.describe PayrollReviewPackage, "taken-back change requests" do
  let!(:company) { create(:company, client_payroll_approval_required: true) }
  let!(:client) { create(:user, company: company, role: "client") }
  let!(:other_client) { create(:user, company: company, role: "client") }
  let!(:period) { create(:pay_period, :calculated, company: company) }
  let!(:item) { create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period) }
  let!(:package) { ensure_verified_test_tax_years(2024); PayrollReview::RevisionService.new(pay_period: period).issue! }

  before { ensure_verified_test_tax_years(2024) }

  def ask!
    package.reload.update!(changes_requested_at: 1.minute.ago, changes_requested_by: client, change_request_note: "Add two hours")
  end

  def take_back_attributes(at: Time.current, by: client)
    { status: "superseded", superseded_at: at, supersession_reason: described_class::TAKE_BACK_SUPERSESSION_REASON,
      change_request_withdrawn_at: at, change_request_withdrawn_by: by }
  end

  it "has one answer to whether a request is open" do
    expect(package.change_request_open?).to be(false)
    ask!
    expect(package.change_request_open?).to be(true)
    package.update!(take_back_attributes)
    expect(package.change_request_open?).to be(false)
    expect(package.change_request_note).to eq("Add two hours")
    open_ids = described_class.where(described_class.open_change_request_sql).pluck(:id)
    expect(open_ids).not_to include(package.id)
  end

  it "is not open once the firm retired the row, and the request stays on it" do
    ask!
    expect(described_class.where(described_class.open_change_request_sql).pluck(:id)).to include(package.id)
    package.update!(status: "superseded", superseded_at: Time.current, supersession_reason: "Payroll recalculated")
    expect(package.reload.change_request_open?).to be(false)
    expect(package).to have_attributes(change_request_note: "Add two hours", changes_requested_by: client, change_request_withdrawn_at: nil)
    expect(described_class.where(described_class.open_change_request_sql).pluck(:id)).not_to include(package.id)
    expect(PayrollReview::PackagePresenter.call(package)).to include(status: "superseded", change_request_open: false,
      change_request_note: "Add two hours")
  end

  it "needs a request, who and when, and a retired row" do
    expect { package.update!(take_back_attributes) }.to raise_error(ActiveRecord::RecordInvalid, /Only a change request can be taken back/)
    ask!
    expect { package.reload.update!(change_request_withdrawn_at: Time.current, change_request_withdrawn_by: client) }
      .to raise_error(ActiveRecord::RecordInvalid, /must be retired/)
    expect { package.reload.update!(take_back_attributes.merge(change_request_withdrawn_by: nil)) }
      .to raise_error(ActiveRecord::RecordInvalid, /who took it back and when/)
    expect { package.reload.update!(take_back_attributes(at: 1.hour.ago)) }
      .to raise_error(ActiveRecord::RecordInvalid, /before it was made/)
  end

  it "never changes a take-back once saved, or the request beside it" do
    ask!
    package.update!(take_back_attributes)
    expect { package.reload.update!(change_request_withdrawn_by: other_client) }
      .to raise_error(ActiveRecord::RecordInvalid, /taken-back request cannot be changed/)
    expect { package.reload.update!(change_request_withdrawn_at: nil, change_request_withdrawn_by: nil) }
      .to raise_error(ActiveRecord::RecordInvalid, /taken-back request cannot be changed/)
    expect { package.reload.update!(change_request_note: "Different") }
      .to raise_error(ActiveRecord::RecordInvalid, /Change request evidence cannot be changed/)
  end

  def raw!(attributes)
    described_class.transaction(requires_new: true) { package.update_columns(attributes) }
  end

  it "is held by the database even when validations are skipped" do
    expect { raw!(change_request_withdrawn_at: Time.current, change_request_withdrawn_by_id: client.id) }
      .to raise_error(ActiveRecord::StatementInvalid, /payroll_review_change_request_take_back_shape/)
    ask!
    expect { raw!(change_request_withdrawn_at: Time.current, change_request_withdrawn_by_id: client.id) }
      .to raise_error(ActiveRecord::StatementInvalid, /payroll_review_change_request_take_back_shape/)
    expect { raw!(take_back_attributes.except(:change_request_withdrawn_by).merge(change_request_withdrawn_by_id: nil)) }
      .to raise_error(ActiveRecord::StatementInvalid, /payroll_review_change_request_take_back_shape/)
  end
end
