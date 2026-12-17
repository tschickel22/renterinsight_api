# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Ops::WorkerRecycle do
  before do
    described_class.instance_variable_set(:@first_check, nil)
    described_class.instance_variable_set(:@recycling, nil)
    allow(described_class).to receive(:enabled?).and_return(true)
    allow(Process).to receive(:kill)
  end

  def memory(used_mb)
    allow(Ops::Watch).to receive(:memory).and_return(used: used_mb.megabytes, max: 2048.megabytes)
  end

  it 'stops its own worker process once memory passes 70%' do
    memory(1500)
    travel_to(Time.current) { described_class.check! }
    travel_to(3.minutes.from_now) { described_class.check! }

    expect(Process).to have_received(:kill).with('TERM', Process.pid).once
    expect(OpsMark.find_by(key: "recycle:#{Ops::Watch.service}").note).to include('73%')
  end

  it 'leaves a fresh worker process alone for its first two minutes' do
    memory(1500)
    described_class.check!
    described_class.check!

    expect(Process).not_to have_received(:kill)
  end

  # Production 2026-12-17: one drawing alone took the worker to 86% and the
  # restart that followed would have cut off three drawings only waiting on
  # Gemini or Claude, each then drawn and paid for again.
  it 'waits while other drawings are under way, unless memory passes 90%' do
    allow(Truebuild::Trueview::ImageWork).to receive(:under_way).and_return(3)
    memory(1760) # 86%
    travel_to(Time.current) { described_class.check! }
    travel_to(3.minutes.from_now) { described_class.check! }
    expect(Process).not_to have_received(:kill)

    memory(1900) # 93%
    travel_to(4.minutes.from_now) { described_class.check! }
    expect(Process).to have_received(:kill).with('TERM', Process.pid).once
  end

  it 'does nothing below 70%' do
    memory(1200)
    travel_to(Time.current) { described_class.check! }
    travel_to(3.minutes.from_now) { described_class.check! }

    expect(Process).not_to have_received(:kill)
  end

  describe '.enabled?' do
    before { allow(described_class).to receive(:enabled?).and_call_original }

    it 'is off where jobs run inside the web server' do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('SOLID_QUEUE_IN_PUMA').and_return('1')

      expect(described_class.enabled?).to be(false)
    end

    it 'is off outside a Solid Queue worker process' do
      expect(described_class.enabled?).to be(false) # rspec's own process
    end
  end
end

RSpec.describe TruebuildBatchDrawingJob do
  it 'checks the worker memory after each drawing, even one that fails' do
    allow(Ops::WorkerRecycle).to receive(:check!)
    described_class.perform_now(0)

    expect(Ops::WorkerRecycle).to have_received(:check!)
  end
end
