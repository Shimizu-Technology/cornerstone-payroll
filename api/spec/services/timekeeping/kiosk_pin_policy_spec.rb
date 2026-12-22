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

  describe ".weak?" do
    it "flags one digit repeated, straight runs either way, and a short block repeated" do
      %w[0000 1111 99999999 1234 4321 8901 123456 654321 12345678 87654321 1212 121212 123123 12341234 909090].each do |pin|
        expect(described_class.weak?(pin)).to be(true), pin
      end
    end

    it "passes ordinary PINs, including common ones only the generators skip" do
      %w[5821 2580 1122 4826 58203 902451 1231 12312 58203917].each do |pin|
        expect(described_class.weak?(pin)).to be(false), pin
      end
    end
  end

  describe ".pin_only_problem" do
    it "takes the company minimum up to 8 digits, never below 4" do
      { 4 => %w[5821 58203 582039 5820391 58203917], 5 => %w[58203 58203917], 6 => %w[582039 58203917] }.each do |minimum, pins|
        pins.each { |pin| expect(described_class.pin_only_problem(pin, minimum: minimum)).to be_nil, "#{minimum}: #{pin}" }
      end
      { 4 => %w[582 582039175 58a1], 5 => %w[5821], 6 => %w[5821 58203], 2 => %w[582] }.each do |minimum, pins|
        pins.each do |pin|
          problem = described_class.pin_only_problem(pin, minimum: minimum)
          expect(problem&.code).to eq("invalid_pin"), "#{minimum}: #{pin}"
          expect(problem.message).to eq("PIN must be #{[ minimum, 4 ].max} to 8 digits.")
          expect(problem.message).not_to include(pin)
        end
      end
      expect(described_class.pin_only_problem(nil, minimum: 4)&.code).to eq("invalid_pin")
    end

    it "refuses a weak PIN with copy that says what is blocked" do
      problem = described_class.pin_only_problem("1234", minimum: 4)
      expect(problem.code).to eq("pin_too_simple")
      expect(problem.message).to include("one digit repeated (1111)", "a straight run (1234 or 4321)", "a short pattern repeated (1212 or 123123)")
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
