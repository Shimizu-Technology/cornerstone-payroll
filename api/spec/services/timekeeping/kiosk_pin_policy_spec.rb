# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskPinPolicy do
  describe ".simple?" do
    it "flags one digit repeated, straight runs either way (wrapping), and common PINs" do
      %w[0000 1111 99999999 1234 4567 7890 8901 4321 0987 123456 654321 2580 1212 121212].each do |pin|
        expect(described_class.simple?(pin)).to be(true), pin
      end
    end

    it "passes ordinary PINs" do
      %w[5821 2468 1357 8642 4826 3176 902451].each do |pin|
        expect(described_class.simple?(pin)).to be(false), pin
      end
    end
  end

  describe ".validate_chosen_pin!" do
    it "needs 4 to 8 digits and a matching confirmation" do
      expect(described_class.validate_chosen_pin!("5821", confirmation: "5821")).to eq("5821")
      [ [ "582", "582" ], [ "582112345", "582112345" ], [ "58a1", "58a1" ], [ 5821, "5821" ], [ nil, nil ] ].each do |pin, confirmation|
        expect { described_class.validate_chosen_pin!(pin, confirmation: confirmation) }
          .to raise_error(Timekeeping::Kiosk::ValidationError) { |error| expect(error.code).to eq("invalid_pin") }
      end
      expect { described_class.validate_chosen_pin!("5821", confirmation: nil) }
        .to raise_error(Timekeeping::Kiosk::ValidationError) { |error| expect(error.code).to eq("pin_confirmation_mismatch") }
      expect { described_class.validate_chosen_pin!("5821", confirmation: "58210") }
        .to raise_error(Timekeeping::Kiosk::ValidationError) { |error| expect(error.code).to eq("pin_confirmation_mismatch") }
    end

    it "accepts simple PINs a worker chooses; the wrong-PIN lockout limits guessing" do
      %w[1234 0000 987654 2580].each do |pin|
        expect(described_class.validate_chosen_pin!(pin, confirmation: pin)).to eq(pin)
      end
    end
  end

  describe ".assert_not_worker_number!" do
    it "refuses a PIN that is the worker number" do
      expect { described_class.assert_not_worker_number!("1101", "1101") }
        .to raise_error(Timekeeping::Kiosk::ValidationError) { |error| expect(error.code).to eq("pin_matches_worker_number") }
      expect { described_class.assert_not_worker_number!("5821", "1101") }.not_to raise_error
    end
  end

  describe ".generate_reset_pin" do
    it "draws 6 random digits that are never simple" do
      pins = Array.new(200) { described_class.generate_reset_pin }
      expect(pins).to all(match(/\A\d{6}\z/))
      expect(pins.none? { |pin| described_class.simple?(pin) }).to be(true)
      expect(pins.uniq.size).to be > 150
    end

    it "redraws a simple draw" do
      allow(SecureRandom).to receive(:random_number).and_return(111_111, 123_456, 902_451)
      expect(described_class.generate_reset_pin).to eq("902451")
    end
  end
end
