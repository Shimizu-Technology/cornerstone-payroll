# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::Geofence do
  let(:site) do
    TimekeepingSite.new(id: 7, name: "Harbor Yard", latitude: BigDecimal("13.4745"), longitude: BigDecimal("144.7505"),
      geofence_radius_meters: 150, location_set_at: Time.current, location_set_by_user_id: 1)
  end
  let(:unpinned) { TimekeepingSite.new(id: 8, name: "Annex") }

  def policy(enforcement, unavailable_action = "block")
    TimekeepingLocationPolicy.new(enforcement: enforcement, unavailable_action: unavailable_action)
  end

  def reading(**attrs)
    described_class.parse_reading!({ "status" => "captured", "latitude" => 13.4745, "longitude" => 144.7505, "accuracy_meters" => 10 }.merge(attrs.stringify_keys))
  end

  describe ".distance_meters" do
    it "matches a known haversine distance" do
      # One thousandth of a degree of latitude is about 111 m.
      expect(described_class.distance_meters(13.4745, 144.7505, 13.4755, 144.7505)).to be_within(1).of(111.2)
    end

    it "stays inside the haversine domain for antipodal and identical points" do
      half_circumference = Math::PI * described_class::EARTH_RADIUS_METERS
      [ [ 13.4745, 144.7505, -13.4745, -35.2495 ], [ 0.0, 0.0, 0.0, 180.0 ], [ 90.0, 0.0, -90.0, 0.0 ] ].each do |lat1, lon1, lat2, lon2|
        distance = nil
        expect { distance = described_class.distance_meters(lat1, lon1, lat2, lon2) }.not_to raise_error
        expect(distance).to be_within(1).of(half_circumference)
      end
      expect(described_class.distance_meters(13.4745, 144.7505, 13.4745, 144.7505)).to eq(0.0)
    end
  end

  describe ".evaluate" do
    it "allows inside the radius, widened by the phone's accuracy up to 100 m" do
      edge = reading("latitude" => 13.4745 + (200 / 111_195.0), "accuracy_meters" => 60)
      result = described_class.evaluate(policy: policy("require"), sites: [ site ], reading: edge)
      expect(result).to have_attributes(result: "inside", decision: "allowed", site: site)

      vague_edge = reading("latitude" => 13.4745 + (300 / 111_195.0), "accuracy_meters" => 400)
      expect(described_class.evaluate(policy: policy("require"), sites: [ site ], reading: vague_edge))
        .to have_attributes(result: "outside", decision: "blocked")
    end

    it "widens the radius by the company's accuracy allowance, from 0 up to 250 m" do
      # 150 m radius; the reading is 330 m away and claims 200 m accuracy.
      far_edge = reading("latitude" => 13.4745 + (330 / 111_195.0), "accuracy_meters" => 200)
      allowance = ->(meters) { TimekeepingLocationPolicy.new(enforcement: "require", unavailable_action: "block", accuracy_allowance_meters: meters) }

      expect(described_class.evaluate(policy: allowance.call(100), sites: [ site ], reading: far_edge))
        .to have_attributes(result: "outside", decision: "blocked")
      expect(described_class.evaluate(policy: allowance.call(200), sites: [ site ], reading: far_edge))
        .to have_attributes(result: "inside", decision: "allowed")
      # The reading's own accuracy still bounds the slack: 250 allowed, 200 claimed.
      expect(described_class.evaluate(policy: allowance.call(250), sites: [ site ], reading: reading("latitude" => 13.4745 + (360 / 111_195.0), "accuracy_meters" => 200)))
        .to have_attributes(result: "outside")
      # 0 checks the bare radius.
      edge = reading("latitude" => 13.4745 + (160 / 111_195.0), "accuracy_meters" => 50)
      expect(described_class.evaluate(policy: allowance.call(0), sites: [ site ], reading: edge)).to have_attributes(result: "outside")
      expect(described_class.evaluate(policy: allowance.call(100), sites: [ site ], reading: edge)).to have_attributes(result: "inside")
    end

    it "decides each outcome from the policy deterministically" do
      outside = reading("latitude" => 13.49)
      cases = {
        [ "require", "block", outside ] => %w[outside blocked],
        [ "flag", "block", outside ] => %w[outside allowed_flagged],
        [ "require", "block", described_class.parse_reading!("status" => "refused") ] => %w[refused blocked],
        [ "require", "flag", described_class.parse_reading!("status" => "refused") ] => %w[refused allowed_flagged],
        [ "require", "block", nil ] => %w[unavailable blocked],
        [ "flag", "block", nil ] => %w[unavailable allowed_flagged],
        [ "require", "flag", reading("accuracy_meters" => 800) ] => %w[unavailable allowed_flagged]
      }
      cases.each do |(enforcement, unavailable, input), (result, decision)|
        evaluation = described_class.evaluate(policy: policy(enforcement, unavailable), sites: [ site ], reading: input)
        expect([ evaluation.result, evaluation.decision ]).to eq([ result, decision ]), [ enforcement, unavailable, input ].inspect
      end
    end

    it "checks nothing when no candidate site has a pin" do
      evaluation = described_class.evaluate(policy: policy("require"), sites: [ unpinned ], reading: nil)
      expect(evaluation).to have_attributes(result: "no_site_pin", decision: "allowed")
    end

    it "keeps evidence without coordinates" do
      evidence = described_class.evaluate(policy: policy("require"), sites: [ site ], reading: reading("latitude" => 13.49))
        .evidence(evaluated_at: Time.utc(2026, 12, 6))
      expect(evidence.keys).to contain_exactly("result", "decision", "reason", "enforcement", "unavailable_action", "site_id",
        "site_name", "radius_meters", "distance_meters", "accuracy_meters", "evaluated_at")
      expect(evidence["distance_meters"]).to be_within(5).of(1724)
    end
  end

  describe ".parse_reading!" do
    it "accepts the three statuses and refuses anything malformed" do
      expect(described_class.parse_reading!(nil)).to be_nil
      # Cell-tower and IP readings claim tens or hundreds of kilometers: real, and useless for a site check.
      coarse = reading("accuracy_meters" => 150_000)
      expect(coarse.accuracy_meters).to eq(150_000.0)
      expect(described_class.evaluate(policy: policy("require", "block"), sites: [ site ], reading: coarse))
        .to have_attributes(result: "unavailable", reason: "low_accuracy", decision: "blocked")
      expect(described_class.evaluate(policy: policy("require", "flag"), sites: [ site ], reading: coarse))
        .to have_attributes(result: "unavailable", reason: "low_accuracy", decision: "allowed_flagged")
      expect(reading("accuracy_meters" => "20000000").accuracy_meters).to eq(20_000_000.0)
      expect { reading("accuracy_meters" => 20_050_001) }.to raise_error(described_class::InvalidReading)
      expect(described_class.parse_reading!("status" => "unavailable", "reason" => "bogus").reason).to eq("position_unavailable")
      expect(reading("latitude" => "13.47").latitude).to eq(13.47)

      [ "x", { "status" => "nope" }, { "status" => "captured", "latitude" => 91, "longitude" => 1, "accuracy_meters" => 1 },
        { "status" => "captured", "latitude" => "1e2", "longitude" => 1, "accuracy_meters" => 1 },
        { "status" => "captured", "latitude" => 1, "longitude" => 1 },
        { "status" => "captured", "latitude" => Float::NAN, "longitude" => 1, "accuracy_meters" => 1 } ].each do |raw|
        expect { described_class.parse_reading!(raw) }.to raise_error(described_class::InvalidReading), raw.inspect
      end
    end
  end
end
