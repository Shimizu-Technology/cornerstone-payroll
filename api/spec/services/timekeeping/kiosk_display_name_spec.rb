# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::Kiosk, "worker greeting name" do
  def greeting_name(first, last)
    person = Struct.new(:first_name, :last_name).new(first, last)
    described_class.allocate.send(:worker_display_name, person)
  end

  it "shortens a human last name to its initial" do
    expect(greeting_name("Luis", "Rivera")).to eq("Luis R.")
    expect(greeting_name("Ana", " Cruz ")).to eq("Ana C.")
  end

  it "keeps a numbered last name whole instead of cutting it to its first digit" do
    expect(greeting_name("Employee", "02")).to eq("Employee 02")
    expect(greeting_name("Employee", "10")).to eq("Employee 10")
  end

  it "falls back gracefully when a name part is missing" do
    expect(greeting_name("Luis", "")).to eq("Luis")
    expect(greeting_name("", "Rivera")).to eq("Worker")
  end
end
