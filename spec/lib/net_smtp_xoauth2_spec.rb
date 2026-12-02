# frozen_string_literal: true

require 'rails_helper'

RSpec.describe NetSmtpXoauth2TwoStep do
  # Records the lines net-smtp would send and answers like the server.
  let(:server) do
    Class.new do
      attr_reader :lines

      def initialize = @lines = []

      def get_response(line)
        @lines << line
        code = line == 'AUTH XOAUTH2' ? '334 ' : '235 2.7.0 Accepted'
        Net::SMTP::Response.parse(code)
      end
    end.new
  end

  let(:authenticator) { Net::SMTP::AuthXoauth2.new(server) }

  it 'keeps a short (Google) token on the AUTH line' do
    authenticator.auth('dealer@gmail.com', 'ya29.short')

    expect(server.lines.size).to eq(1)
    expect(server.lines.first).to start_with('AUTH XOAUTH2 ')
  end

  it 'sends a long (Microsoft) token on its own line after the 334' do
    token = "eyJ#{'a' * 2400}"
    authenticator.auth('dealer@coastal.com', token)

    expect(server.lines.first).to eq('AUTH XOAUTH2')
    expect(server.lines.size).to eq(2)
    expect(server.lines.last.unpack1('m0')).to eq("user=dealer@coastal.com\1auth=Bearer #{token}\1\1")
  end

  it 'raises when the server refuses the token' do
    refusing = server
    def refusing.get_response(line)
      @lines << line
      Net::SMTP::Response.parse(line == 'AUTH XOAUTH2' ? '334 ' : '535 5.7.3 Authentication unsuccessful')
    end

    expect { authenticator.auth('dealer@coastal.com', 'x' * 2400) }.to raise_error(Net::SMTPAuthenticationError)
  end
end
