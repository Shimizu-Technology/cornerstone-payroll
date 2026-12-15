# frozen_string_literal: true

require "rails_helper"

RSpec.describe UserDailyActivity, type: :model do
  let(:org_one) { create(:organization, name: "Harbor Services") }
  let(:org_two) { create(:organization, name: "Coral Group") }
  let(:company_one) { create(:company, organization: org_one, name: "Acme Bakery") }
  let(:company_two) { create(:company, organization: org_two, name: "Coral Hardware") }
  let(:super_admin) { create(:user, company: company_one, organization: org_one, role: :super_admin) }
  let(:org_admin) { create(:user, company: company_one, organization: org_one, role: :org_admin) }
  let(:user_one) { create(:user, company: company_one, organization: org_one, role: :manager) }
  let(:user_two) { create(:user, company: company_two, organization: org_two, role: :manager) }

  before do
    described_class.record_hit!(user: user_one, area: "employees", occurred_at: Time.current)
    described_class.record_hit!(user: user_two, area: "pay_runs", occurred_at: Time.current)
  end

  describe "write validation" do
    it "rejects records whose organization does not match the user's organization" do
      invalid = described_class.new(
        user: user_one,
        organization: org_two,
        activity_date: Date.current,
        role_group: "staff",
        area: "dashboard",
        hit_count: 1,
        last_seen_at: Time.current
      )

      expect(invalid).not_to be_valid
      expect(invalid.errors[:organization]).to include("must match the user's organization")
    end

    it "rejects mismatched organization_id in record_hit!" do
      expect do
        described_class.record_hit!(user: user_one, area: "dashboard", organization_id: org_two.id)
      end.to raise_error(ArgumentError, /must match the user's organization/)
    end
  end

  describe "explicit query entry points" do
    it "scopes .for_organization to a single organization from an Organization or positive integer ID" do
      expect { described_class.for_organization(nil) }.to raise_error(ArgumentError)
      expect { described_class.for_organization(0) }.to raise_error(ArgumentError)
      expect { described_class.for_organization(-5) }.to raise_error(ArgumentError)
      expect { described_class.for_organization(Organization.new) }.to raise_error(ArgumentError)

      expect(described_class.for_organization(org_one).pluck(:user_id)).to eq([ user_one.id ])
      expect(described_class.for_organization(org_one.id).pluck(:user_id)).to eq([ user_one.id ])
      expect(described_class.for_organization(org_two).pluck(:user_id)).to eq([ user_two.id ])
    end

    it "restricts .for_platform to super_admin callers" do
      expect { described_class.for_platform(viewer: org_admin) }.to raise_error(described_class::UnauthorizedScopeError)
      expect { described_class.for_platform(viewer: user_one) }.to raise_error(described_class::UnauthorizedScopeError)
      expect { described_class.for_platform(viewer: nil) }.to raise_error(described_class::UnauthorizedScopeError)
      expect { described_class.for_platform }.to raise_error(described_class::UnauthorizedScopeError)

      platform_rows = described_class.for_platform(viewer: super_admin).to_a
      expect(platform_rows.map(&:user_id)).to contain_exactly(user_one.id, user_two.id)
    end
  end

  describe "standard ActiveRecord behavior" do
    it "supports association .count and .find on user.user_daily_activities" do
      row = described_class.for_organization(org_one).first!

      expect(user_one.user_daily_activities.count).to eq(1)
      expect(user_one.user_daily_activities.find(row.id)).to eq(row)
      expect(user_one.user_daily_activities.find_by(area: "employees")).to eq(row)
    end

    it "supports scoped finders, scoping blocks, and reload" do
      row = described_class.for_organization(org_one).first!

      expect(described_class.for_organization(org_one).find(row.id)).to eq(row)
      expect(described_class.for_organization(org_one).find_by!(area: "employees")).to eq(row)
      expect(described_class.for_organization(org_one).scoping { described_class.find(row.id) }).to eq(row)
      expect(row.reload).to eq(row)

      expect do
        described_class.for_organization(org_two).find(row.id)
      end.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "supports user dependent: :delete_all deletion without raising" do
      disposable_user = create(:user, company: company_one, organization: org_one, role: :manager)
      described_class.record_hit!(user: disposable_user, area: "reports", occurred_at: Time.current)

      expect(disposable_user.user_daily_activities.count).to eq(1)
      expect { disposable_user.destroy! }.to change { described_class.for_organization(org_one).count }.by(-1)
      expect(described_class.for_organization(org_one).where(user_id: disposable_user.id)).to be_empty
      expect(described_class.for_organization(org_one).pluck(:user_id)).to eq([ user_one.id ])
    end
  end

  describe "static caller guard" do
    # Matches `UserDailyActivity.count`, `UserDailyActivity .count`,
    # `UserDailyActivity&.count` and a call chained onto the next line.
    def direct_calls(source)
      source.to_enum(:scan, /\bUserDailyActivity\s*&?\.\s*([a-zA-Z0-9_]+[!?]?)/m).map do
        match = Regexp.last_match
        [ match[1], source[0...match.begin(0)].count("\n") + 1 ]
      end
    end

    it "finds calls however the dot is spaced or wrapped" do
      source = "UserDailyActivity.count\nUserDailyActivity .where(x: 1)\nUserDailyActivity&.first\nUserDailyActivity\n  .pluck(:id)\n"

      expect(direct_calls(source)).to eq([ [ "count", 1 ], [ "where", 2 ], [ "first", 3 ], [ "pluck", 4 ] ])
    end

    it "forbids direct UserDailyActivity reads in app/ and lib/ outside the model and ActivityOverview::Builder" do
      non_read_methods = %w[record_hit! role_group_for move_current_day!]
      builder_allowed_methods = %w[for_organization for_platform]

      offenders = []

      Dir.glob(Rails.root.join("{app,lib}/**/*.rb")).sort.each do |file|
        rel_path = Pathname.new(file).relative_path_from(Rails.root).to_s
        next if rel_path == "app/models/user_daily_activity.rb"

        source = File.read(file).gsub(/^\s*#.*$/) { |comment| comment.gsub(/[^\n]/, " ") }
        allowed = rel_path == "app/services/activity_overview/builder.rb" ? builder_allowed_methods : non_read_methods

        direct_calls(source).each do |method, line|
          offenders << "#{rel_path}:#{line}: UserDailyActivity.#{method}" unless allowed.include?(method)
        end
      end

      expect(offenders).to be_empty,
        "Found direct UserDailyActivity reads outside the model and ActivityOverview::Builder:\n#{offenders.join("\n")}"
    end
  end
end
