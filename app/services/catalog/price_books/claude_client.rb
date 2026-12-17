# frozen_string_literal: true

module Catalog
  module PriceBooks
    # One forced tool call to Claude. Extraction always answers through a tool
    # schema, never free text, so every value lands in a known field.
    class ClaudeClient
      class Error < StandardError; end
      # The account's credits or its spend limit ran out: every call fails
      # until someone adds more, so callers that run unattended stop.
      class OutOfCredits < Error; end
      OUT_OF_CREDITS = /credit balance|usage limits/i

      API_URL = 'https://api.anthropic.com/v1/messages'
      # Dollars per million tokens for the extraction model (Sonnet 4.6).
      INPUT_USD_PER_MTOK = 3.0
      OUTPUT_USD_PER_MTOK = 15.0

      def self.cost_usd(input_tokens, output_tokens)
        ((input_tokens.to_i * INPUT_USD_PER_MTOK) + (output_tokens.to_i * OUTPUT_USD_PER_MTOK)) / 1_000_000.0
      end

      # Prompt caching: input_tokens counts only what was not cached. A cache
      # write is billed at 1.25x input (2x when kept an hour), a read at 0.1x.
      CACHE_WRITE_5M = 1.25
      CACHE_WRITE_1H = 2.0
      CACHE_READ = 0.1

      # Dollars for one call's result (call's return, or a batch's usage read
      # the same way by usage_of), cached tokens priced as billed.
      def self.cost_of(result)
        write_1h = result[:cache_write_1h_tokens].to_i
        write_5m = [result[:cache_write_tokens].to_i - write_1h, 0].max
        cached = (write_5m * CACHE_WRITE_5M) + (write_1h * CACHE_WRITE_1H) + (result[:cache_read_tokens].to_i * CACHE_READ)
        cost_usd(result[:input_tokens], result[:output_tokens]) + (cached * INPUT_USD_PER_MTOK / 1_000_000.0)
      end

      # The token counts of a response's "usage", as call returns them.
      def self.usage_of(usage)
        usage ||= {}
        { input_tokens: usage['input_tokens'].to_i, output_tokens: usage['output_tokens'].to_i,
          cache_write_tokens: usage['cache_creation_input_tokens'].to_i,
          cache_write_1h_tokens: usage.dig('cache_creation', 'ephemeral_1h_input_tokens').to_i,
          cache_read_tokens: usage['cache_read_input_tokens'].to_i }
      end

      # The request body call sends, without the model's answer.
      def self.params(content:, tool:, system:, max_tokens:, temperature: nil, model: nil)
        { model: model || AiModel.for(:vision), max_tokens: max_tokens, system: system,
          tools: [tool], tool_choice: { type: 'tool', name: tool[:name] },
          messages: [{ role: 'user', content: content }] }.merge(temperature ? { temperature: temperature } : {})
      end

      def self.api_key
        ENV['ANTHROPIC_API_KEY'].presence || Rails.application.credentials.dig(:anthropic, :api_key)
      end
      RETRYABLE = [429, 500, 502, 503, 529].freeze

      # @return [Hash] { input:, stop_reason:, input_tokens:, output_tokens:, cache_write_tokens:, cache_write_1h_tokens:, cache_read_tokens: }
      # model: defaults to the extraction model; other callers (the help
      # drafter) pass their own AiModel role's model.
      def self.call(content:, tool:, system:, max_tokens: 32_000, temperature: nil, model: nil)
        new.call(content: content, tool: tool, system: system, max_tokens: max_tokens, temperature: temperature, model: model)
      end

      # temperature: 0 for readings that should come out the same every time.
      def call(content:, tool:, system:, max_tokens:, temperature: nil, model: nil)
        api_key = self.class.api_key
        raise Error, 'Anthropic API key not configured' if api_key.blank?

        body = self.class.params(content: content, tool: tool, system: system, max_tokens: max_tokens,
                                 temperature: temperature, model: model).to_json

        5.times do |attempt|
          # A TrueView drawing gives up its image slot while Claude answers
          # (Truebuild::Trueview::ImageWork); elsewhere this only runs the call.
          response = Truebuild::Trueview::ImageWork.waiting { post(api_key, body) }
          code = response.code.to_i
          if code == 200
            json = JSON.parse(response.body)
            tool_use = Array(json['content']).find { |c| c['type'] == 'tool_use' }
            return { input: tool_use&.dig('input') || {}, stop_reason: json['stop_reason'] }.merge(self.class.usage_of(json['usage']))
          end
          unless RETRYABLE.include?(code)
            message = readable_error(code, response.body)
            raise(response.body.to_s.match?(OUT_OF_CREDITS) ? OutOfCredits : Error, message)
          end

          Truebuild::Trueview::ImageWork.waiting { sleep(backoff(attempt)) }
        end
        raise Error, 'Claude API kept failing after retries'
      end

      private

      def post(api_key, body)
        uri = URI(API_URL)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        # Non-streaming: a dense order form chunk can take a few minutes to write.
        http.read_timeout = 600
        http.open_timeout = 30
        request = Net::HTTP::Post.new(uri, 'content-type' => 'application/json', 'x-api-key' => api_key,
                                           'anthropic-version' => '2023-06-01')
        request.body = body
        http.request(request)
      end

      # The admin sees this on the file, so say what to do rather than show JSON.
      def readable_error(code, body)
        message = JSON.parse(body.to_s).dig('error', 'message') rescue nil
        if message.to_s.match?(/credit balance/i)
          'The Anthropic account is out of credits. Add credits, then choose Read again.'
        else
          "The AI service refused the request (#{code}): #{(message.presence || body.to_s)[0, 200]}"
        end
      end

      def backoff(attempt)
        Rails.env.test? ? 0 : 15 * (attempt + 1)
      end
    end
  end
end
