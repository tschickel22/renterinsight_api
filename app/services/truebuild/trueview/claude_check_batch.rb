# frozen_string_literal: true

require 'net/http'
require 'tempfile'

module Truebuild
  module Trueview
    # A batch factory run's first checks, through Anthropic's Message Batches
    # at half price. Claude checks were about $180 of TrueView's $515 in the
    # 30 days to 2026-12-07; nobody watches a batch run live, so an answer an
    # hour later costs nothing but time.
    #
    #   Batch.check!  cuts a drawing Google returned, saves the photo, the
    #                 drawing on it and the sample as the check sees them
    #                 (LayerCheck.jpeg), and marks it waiting (await!)
    #   submit!       sends every waiting drawing's first check as one batch
    #   poll!         reads a finished batch: each verdict is kept on the
    #                 drawing and it goes back to TruebuildBatchDrawingJob,
    #                 where Batch.check! finishes it with that verdict (the
    #                 second look at a 4, the touch-up) as before
    #
    # The question asked is LayerCheck.request, the same as an immediate check,
    # so the scores mean the same. A check the batch could not answer is made
    # immediately instead.
    #
    # On for a run whose progress says checks: 'batch', or for every batch run
    # once the platform setting is on.
    module ClaudeCheckBatch
      module_function

      SETTING = 'trueview_batch_checks'
      API = 'https://api.anthropic.com/v1/messages/batches'
      SIZE = 200 # checks per batch: links, not images, so a batch stays small
      # Anthropic answers a batch within 24 hours, most within an hour; past
      # this a check is made immediately.
      GIVE_UP_AFTER = 26.hours

      def on?(render)
        return false if render.usage['check_by'] == 'api'

        run = TruebuildFactoryRun.find_by(id: render.usage['factory_run_id']) or return false
        return false unless run.batch?

        checks = run.progress['checks']
        checks == 'batch' || (checks.blank? && ActiveModel::Type::Boolean.new.cast(Setting.get('platform', nil, SETTING, false)))
      end

      def waiting(run)
        run.renders.where(status: 'running').where("usage->'awaiting_check'->>'via' = 'claude_batch'")
      end

      # Saves the check's three pictures where Anthropic can fetch them and
      # marks the drawing waiting. Still "running", so the run does not finish.
      def await!(render, source_bytes, layer, sample: nil, hex: nil, **) # photo_url: params reads it from the render
        photo, composite = LayerCheck.composed(source_bytes, layer[:bytes])
        pictures = { 'photo' => put("photo-#{Digest::SHA256.hexdigest(render.source_url)[0, 24]}", LayerCheck.jpeg(photo)),
                     'composite' => put("r#{render.id}-#{render.usage['tries'].to_i}", LayerCheck.jpeg(composite)) }
        pictures['sample'] = put("sample-#{Digest::SHA256.hexdigest(sample)[0, 24]}", LayerCheck.jpeg(Surfaces.rgb(Vips::Image.new_from_buffer(sample, '')))) if sample
        render.update!(usage: render.usage.merge('awaiting_check' => pictures.merge('via' => 'claude_batch', 'kind' => 'batch', 'hex' => hex,
                                                                                    'at' => Time.current.iso8601).compact))
      end

      # One check's request: LayerCheck.request with the saved pictures as
      # links. The photo is cached an hour, since a batch's checks do not run
      # in order and one photo's finishes may be minutes apart.
      def params(render)
        a = render.usage['awaiting_check']
        photo = link(a['photo']).merge(cache_control: { type: 'ephemeral', ttl: '1h' })
        req = LayerCheck.request(photo, link(a['composite']), a['sample'] && link(a['sample']),
                                 surface: render.selection.first&.dig('surface'), value: render.selection.first&.dig('value'),
                                 pulls: Trueview.pulls_of(render.selection), hex: a['hex'], photo_url: render.source_url)
        Catalog::PriceBooks::ClaudeClient.params(**req)
      end

      # Sends what is waiting. Returns the number sent.
      def submit!(run)
        return 0 if Credits.out?

        rows = waiting(run).where.not("usage ? 'check_batch'").order(:id).limit(SIZE).to_a
        return 0 if rows.empty?

        body = { requests: rows.map { |r| { custom_id: "r#{r.id}", params: params(r) } } }.to_json
        response = http(:post, API, body)
        raise "Anthropic batch #{response.code}: #{response.body.to_s.first(300)}" unless response.code.to_i == 200

        id = JSON.parse(response.body)['id']
        rows.each { |r| r.update_columns(usage: r.usage.merge('check_batch' => id), updated_at: Time.current) }
        rows.size
      rescue StandardError => e
        Rails.logger.warn("TrueView check batch submit for run #{run.id}: #{e.message}")
        0
      end

      # Reads every finished batch of the run. Returns the checks answered.
      def poll!(run)
        late = waiting(run).where("(usage->'awaiting_check'->>'at')::timestamptz < ?", GIVE_UP_AFTER.ago).to_a
        late.each { |r| immediately!(r, 'no answer within a day') }

        ids = waiting(run).where("usage ? 'check_batch'").distinct.pluck(Arel.sql("usage->>'check_batch'"))
        ids.sum do |id|
          state = JSON.parse(http(:get, "#{API}/#{id}").body)
          next 0 unless state['processing_status'] == 'ended' && state['results_url']

          collect(run, id, state['results_url'])
        rescue StandardError => e
          Rails.logger.warn("TrueView check batch poll #{id}: #{e.message}")
          0
        end
      end

      # Results arrive in any order and are read a line at a time from disk.
      def collect(run, id, results_url)
        rows = waiting(run).where("usage->>'check_batch' = ?", id).index_by { |r| "r#{r.id}" }
        count = rows.size
        each_result(results_url) do |line|
          render = rows.delete(line['custom_id']) or next
          answered(render, line['result'])
        end
        rows.each_value { |r| immediately!(r, 'not in the batch results') }
        count
      end

      def answered(render, result)
        unless result&.dig('type') == 'succeeded'
          return immediately!(render, result&.dig('error', 'error', 'message') || result&.dig('type') || 'no result')
        end

        message = result['message']
        tool_use = Array(message['content']).find { |c| c['type'] == 'tool_use' }
        return immediately!(render, 'no verdict in the answer') unless tool_use

        reply = { input: tool_use['input'] || {} }.merge(Catalog::PriceBooks::ClaudeClient.usage_of(message['usage']))
        verdict = LayerCheck.first_verdict(reply, discount: DISCOUNT).merge('by' => 'batch')
        render.update_columns(usage: render.usage.except('awaiting_check', 'check_batch').merge('first_check' => verdict),
                              updated_at: Time.current)
        TruebuildBatchDrawingJob.set(queue: :low).perform_later(render.id)
      end

      DISCOUNT = 0.5

      # Checked through the API as before, by TruebuildBatchDrawingJob.
      def immediately!(render, why)
        Rails.logger.info("TrueView check batch: render #{render.id} checked immediately (#{why})")
        render.update_columns(usage: render.usage.except('awaiting_check', 'check_batch').merge('check_by' => 'api'),
                              updated_at: Time.current)
        TruebuildBatchDrawingJob.set(queue: :low).perform_later(render.id)
      end

      def link(url)
        { type: 'image', source: { type: 'url', url: url } }
      end

      # The pictures sit beside the drawings in the TrueView folder: catalog
      # photos, nothing confidential.
      def put(name, bytes)
        s3 = S3UploadService.new
        key = "truebuild/trueview/checks/#{name}.jpg"
        s3.s3_client.put_object(bucket: s3.bucket_name, key: key, body: bytes, content_type: 'image/jpeg')
        "https://#{s3.bucket_name}.s3.#{s3.region}.amazonaws.com/#{key}"
      end

      def each_result(url)
        file = Tempfile.new(['check-batch', '.jsonl'], binmode: true)
        uri = URI(url)
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 300) do |h|
          h.request(Net::HTTP::Get.new(uri, headers)) do |res|
            raise "Anthropic batch results #{res.code}" unless res.code.to_i == 200

            res.read_body { |chunk| file.write(chunk) }
          end
        end
        file.rewind
        file.each_line { |line| yield JSON.parse(line) if line.strip.present? }
      ensure
        file&.close!
      end

      def http(verb, url, body = nil)
        uri = URI(url)
        req = (verb == :post ? Net::HTTP::Post : Net::HTTP::Get).new(uri, headers.merge('content-type' => 'application/json'))
        req.body = body if body
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120, open_timeout: 30) { |h| h.request(req) }
      end

      def headers
        key = Catalog::PriceBooks::ClaudeClient.api_key or raise 'Anthropic API key not configured'
        { 'x-api-key' => key, 'anthropic-version' => '2023-06-01' }
      end
    end
  end
end
