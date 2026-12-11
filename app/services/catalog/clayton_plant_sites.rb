# frozen_string_literal: true

module Catalog
  # Finds a Clayton plant's own website and the model lines on it, so a factory
  # can be added as a catalog source by its town ("Lewistown") instead of
  # through a retailer. Clayton publishes no list of plant sites, but they share
  # one name pattern (claytonbuilt<town>.com) and one theme, which the
  # tru_model_line adapter reads: one source per model line, base_url the
  # line's page (https://claytonbuiltlewistown.com/model-lines/gem/).
  #
  # Northern Mobile Homes, 2026-12-11: their Clayton listing is under their
  # legal name, so the dealer search could not find them by "Northern"; the
  # plant was the way in.
  module ClaytonPlantSites
    HOST_RE = /\Aclaytonbuilt[a-z0-9-]+\.com\z/
    LINE_RE = %r{href="(https?://(?:www\.)?(claytonbuilt[a-z0-9-]+\.com)/model-lines/([a-z0-9-]+)/?)"[^>]*>(.*?)</a>}im

    class NotFound < StandardError; end

    module_function

    # query: a town ("Lewistown"), a host, or any URL on the plant's site.
    # Only claytonbuilt*.com hosts are ever fetched.
    def host_for(query)
      q = query.to_s.strip.downcase
      raise NotFound, 'Type the plant town or its website' if q.empty?

      host = q.sub(%r{\Ahttps?://}, '').split('/').first.to_s.sub(/\Awww\./, '')
      host = "claytonbuilt#{q.gsub(/[^a-z0-9]/, '')}.com" unless host.include?('.')
      raise NotFound, 'Only Clayton plant sites (claytonbuilt...com) can be looked up here' unless host.match?(HOST_RE)

      host
    end

    def lookup(query, fetcher: method(:fetch))
      host = host_for(query)
      html = fetcher.call("https://#{host}/")
      raise NotFound, "No Clayton plant site found at #{host}" if html.blank?

      lines = html.scan(LINE_RE).filter_map do |url, link_host, slug, text|
        next unless link_host.sub(/\Awww\./, '') == host

        label = CGI.unescapeHTML(text.gsub(/<[^>]+>/, ' ')).squish
        { 'slug' => slug, 'name' => label.presence || slug.titleize, 'url' => "https://#{host}/model-lines/#{slug}/" }
      end.uniq { |l| l['slug'] }
      raise NotFound, "#{host} lists no model lines" if lines.empty?

      { 'host' => host, 'plant' => plant_name(html, host), 'lines' => lines }
    end

    # "Independence Archives - Clayton Lewistown" -> "Clayton Lewistown"
    def plant_name(html, host)
      title = CGI.unescapeHTML(html[%r{<title[^>]*>(.*?)</title>}im, 1].to_s).squish
      title.split(/\s+[-|]\s+/).last.presence || "Clayton #{host.delete_prefix('claytonbuilt').delete_suffix('.com').titleize}"
    end

    def fetch(url)
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 8
      http.read_timeout = 15
      res = http.request(Net::HTTP::Get.new(uri.request_uri, 'User-Agent' => 'Mozilla/5.0 (compatible; DealerTide catalog)'))
      res.is_a?(Net::HTTPSuccess) ? res.body.to_s : nil
    rescue SocketError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError, Errno::ECONNREFUSED
      nil
    end
  end
end
