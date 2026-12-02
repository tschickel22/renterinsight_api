# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('app/services/quickbooks/client').to_s

# From 2026-12-15 QuickBooks ends any Accounting API request that runs past
# 45 seconds with a 503 or 504. Dealers see the error's message, so it must
# say what happened and what to do, and never claim a write did not happen.
RSpec.describe QuickbooksServerError do
  describe '.from_status' do
    it 'explains a 504 on a read as a timeout where nothing changed' do
      error = described_class.from_status(504, write: false, intuit_tid: 'tid-1')
      expect(error.timed_out).to be(true)
      expect(error.status_code).to eq(504)
      expect(error.message).to include('took too long', 'Nothing was changed', 'error 504', 'QuickBooks reference: tid-1')
    end

    it 'warns that a timed out write may have been saved' do
      error = described_class.from_status(503, write: true)
      expect(error.message).to include('may still have saved the change', 'entering it twice')
      expect(error.message).not_to include('Nothing was changed')
    end

    it 'explains other server errors as a temporary QuickBooks problem' do
      error = described_class.from_status(500, write: false)
      expect(error.timed_out).to be(false)
      expect(error.message).to include('problem on its side', 'error 500')
    end

    it 'never uses em or en dashes' do
      [described_class.from_status(504, write: true), described_class.from_status(502, write: false),
       described_class.read_timeout(write: false), described_class.unreachable].each do |e|
        expect(e.message).not_to match(/[–—]/)
      end
    end
  end

  describe 'QuickbooksApiService' do
    let(:company) { Company.create!(name: "C-#{SecureRandom.hex(4)}") }
    let(:api) do
      allow_any_instance_of(QuickbooksApiService).to receive(:initialize) do |instance, _entity|
        instance.instance_variable_set(:@access_token, 'test-token')
        instance.instance_variable_set(:@realm_id, 'test-realm')
        instance.instance_variable_set(:@entity, company)
      end
      QuickbooksApiService.new(company)
    end

    it 'raises an explained error on a 504' do
      allow(HTTParty).to receive(:get).and_return(
        double(code: 504, body: '', headers: { 'intuit_tid' => 'abc' }, parsed_response: {})
      )
      expect { api.get('query') }.to raise_error(QuickbooksServerError, /took too long.*Nothing was changed/)
    end

    it 'treats a 504 on a create as a possible save' do
      allow(HTTParty).to receive(:post).and_return(
        double(code: 504, body: '', headers: {}, parsed_response: {})
      )
      expect { api.post('invoice', {}) }.to raise_error(QuickbooksServerError, /may still have saved/)
    end

    it 'turns our own read timeout into an explained error' do
      allow(HTTParty).to receive(:post).and_raise(Net::ReadTimeout)
      expect { api.post('invoice', {}) }.to raise_error(QuickbooksServerError, /may still have saved/)
    end

    it 'says nothing was sent when QuickBooks cannot be reached' do
      allow(HTTParty).to receive(:get).and_raise(Net::OpenTimeout)
      expect { api.get('query') }.to raise_error(QuickbooksServerError, /could not reach QuickBooks/)
    end
  end

  describe 'Quickbooks::Client' do
    let(:connection) { double('connection', token_expired?: false, access_token: 'tok', realm_id: 'r1') }
    let(:client) { Quickbooks::Client.new(connection) }
    let(:http) { instance_double(Net::HTTP, :use_ssl= => true, :read_timeout= => 30) }

    before do
      allow(Net::HTTP).to receive(:new).and_return(http)
      allow(Quickbooks::Client).to receive(:sandbox?).and_return(true)
    end

    it 'raises an explained error on a 504' do
      response = Net::HTTPGatewayTimeout.new('1.1', '504', 'Gateway Timeout')
      allow(response).to receive(:body).and_return('')
      allow(http).to receive(:request).and_return(response)
      expect { client.send(:get, '/query') }.to raise_error(QuickbooksServerError, /took too long/)
    end

    it 'turns a read timeout into an explained error' do
      allow(http).to receive(:request).and_raise(Net::ReadTimeout)
      expect { client.send(:post, '/invoice', {}) }.to raise_error(QuickbooksServerError, /may still have saved/)
    end
  end
end
