# frozen_string_literal: true

module Public
  # Serves a tenant's website on the tenant's own hostname.
  #
  # Rails answers here rather than the SPA host because Cloudflare for SaaS forwards the
  # visitor's original Host header, and because search engines need the title, description,
  # canonical and Open Graph tags present in the first response. A single-page app cannot
  # set those early enough to be reliable.
  #
  # The page body still comes from the existing React renderer. There is deliberately no
  # server-side reimplementation of its 28 block types: several are interactive and the rest
  # would drift from the editor preview the first time either side changed. When prerendered
  # HTML exists for a page it is used instead, which is the upgrade path to fully static
  # pages without changing anything here.
  class SitesController < ActionController::Base
    skip_before_action :verify_authenticity_token

    # Dealer site traffic is public visitor traffic, and at scale it will dwarf API
    # traffic. Without these headers every page view reaches Rails, and the origin has to
    # be scaled to handle a load that is almost entirely identical repeated responses.
    #
    # Browsers hold a page briefly; Cloudflare holds it longer and, once stale, serves the
    # stale copy while fetching a fresh one behind it. So a dealer publishing a change is
    # visible within minutes, no visitor ever waits on our origin, and the origin sees a
    # trickle rather than the full firehose.
    BROWSER_MAX_AGE = 1.minute.to_i
    EDGE_MAX_AGE = 5.minutes.to_i
    # Was a day. The page references content-hashed asset filenames, so serving a stale copy
    # after a frontend deploy points visitors at assets that no longer exist and the page
    # renders blank. A day of that is not a trade worth making for origin protection, and
    # revalidating every couple of minutes still absorbs almost all traffic.
    STALE_WHILE_REVALIDATE = 2.minutes.to_i
    # Dealer sites are served by this same Rails process, so an API deploy or restart is
    # also a dealer site restart. Without this, a cached page that happened to expire during
    # that window has no permission to be reused and the visitor gets a 502 from a site that
    # has not changed in days.
    #
    # Long, deliberately. During an outage the choice is a stale dealer page or an error
    # page, and a day-old page is the better answer for both the visitor and the crawler
    # deciding whether the site is healthy. This is not the same trade as the short
    # stale-while-revalidate above: that one governs the normal path, where a stale copy
    # pointing at a deployed-away bundle would blank a working site.
    STALE_IF_ERROR = 1.day.to_i
    CRAWLER_FILE_EDGE_MAX_AGE = 1.hour.to_i

    before_action :resolve_site
    before_action :enforce_canonical_host
    after_action :strip_session_cookie

    def show
      html = prerendered_body || spa_shell
      return render_unavailable if html.nil?
      return render_page_not_found(html) if unknown_path?

      # Conditional GET. Cloudflare and browsers revalidate with the ETag once the cached
      # copy goes stale, so an unchanged page costs a 304 instead of a full render.
      return if stale_check_passes?

      cache_publicly(EDGE_MAX_AGE)
      render html: inject_head(html).html_safe, content_type: 'text/html' # rubocop:disable Rails/OutputSafety
    end

    # Crawlers a dealer gains nothing from.
    #
    # Competitor platforms and the listing aggregators that scrape a dealer's
    # inventory to resell it back to them. None of these send buyers; they read
    # the site to pitch against it or to repackage its stock.
    #
    # Two things this is NOT. It is not a blocklist for search engines or the AI
    # assistants buyers actually ask: Google, Bing, GPTBot and friends are
    # deliberately absent, because being read by them is the entire point of
    # everything else here. And it is not enforcement. robots.txt is a request,
    # honoured by well-behaved crawlers and ignored by anyone determined, so
    # this raises the cost rather than closing the door. Real blocking is a
    # Cloudflare rule on the zone, which is a deliberate decision with its own
    # risk of catching something legitimate.
    # Welcomed by name in robots.txt. The wildcard already allows them; naming
    # them states the choice, and is what an audit of the site looks for.
    AI_CRAWLERS = %w[
      GPTBot OAI-SearchBot ChatGPT-User ClaudeBot Claude-SearchBot Claude-User
      PerplexityBot Perplexity-User Google-Extended Applebot-Extended
      Bingbot CCBot
    ].freeze

    UNWELCOME_CRAWLERS = %w[
      TroveBot Trove
      ManufacturedHomesBot MHVillageBot
      SemrushBot AhrefsBot MJ12bot DotBot BLEXBot DataForSeoBot
      Screaming\ Frog\ SEO\ Spider SEOkicks SerpstatBot
    ].freeze

    # GET /robots.txt on a tenant hostname.
    #
    # Served per site rather than from a static file: an unpublished or noindex site must
    # not invite crawlers, and the sitemap line has to point at the dealer's own host.
    def robots
      # Never stored in the shared cache in front of the API. Every dealer's Worker
      # asks that origin for the same /robots.txt, and the cache there can't see
      # X-Tenant-Host, so one dealer's sitemap line was served for all of them.
      # The Worker still caches per visitor hostname, so this costs little.
      response.headers['Cache-Control'] = 'no-store'

      # Crawlable on purpose. A demo that was already indexed only drops out of
      # Google if Google can fetch a page and read its noindex tag.
      if @website.company&.is_demo?
        return render plain: "User-agent: *\nAllow: /\n", content_type: 'text/plain'
      end

      if @metadata[:robots].to_s.start_with?('noindex')
        return render plain: "User-agent: *\nDisallow: /\n", content_type: 'text/plain'
      end

      body = <<~ROBOTS
        #{UNWELCOME_CRAWLERS.map { |ua| "User-agent: #{ua}\nDisallow: /" }.join("\n\n")}

        # AI assistants and answer engines, named so the welcome is explicit
        # rather than implied by the wildcard. See /llms.txt for a summary.
        #{AI_CRAWLERS.map { |ua| "User-agent: #{ua}\nAllow: /" }.join("\n\n")}

        User-agent: *
        Allow: /

        Sitemap: https://#{@canonical_host}/sitemap.xml
      ROBOTS

      render plain: body, content_type: 'text/plain'
    end

    # A plain-text summary of the site for AI assistants (llmstxt.org): who the
    # dealer is, where, how to reach them, and links to the pages, homes and
    # posts worth reading. Built from the same records the pages are, so it
    # cannot claim anything the site does not.
    def llms
      cache_publicly(CRAWLER_FILE_EDGE_MAX_AGE)
      return head(:not_found) if @metadata[:robots].to_s.start_with?('noindex')

      render plain: Websites::LlmsTxt.new(website: @website, canonical_host: @canonical_host).call,
             content_type: 'text/plain'
    end

    def sitemap
      return head(:not_found) if @website.company&.is_demo?

      cache_publicly(CRAWLER_FILE_EDGE_MAX_AGE)
      pages = visible_pages.reject { |p| p.robots.to_s.include?('noindex') }

      xml = +%(<?xml version="1.0" encoding="UTF-8"?>\n)
      xml << %(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n)
      pages.each do |page|
        xml << "  <url>\n"
        xml << "    <loc>#{ERB::Util.html_escape(page_url(page))}</loc>\n"
        xml << "    <lastmod>#{(page.updated_at || @website.updated_at).to_date.iso8601}</lastmod>\n"
        xml << "  </url>\n"
      end
      # Homes, which are the pages a buyer actually searches for. Without these
      # the sitemap described the brochure and left the inventory undiscoverable
      # except by crawling the listing grid, which is JavaScript.
      servable_homes.each do |home|
        xml << "  <url>\n"
        xml << "    <loc>#{ERB::Util.html_escape(Websites::HomeUrl.url_for(home, @canonical_host))}</loc>\n"
        xml << "    <lastmod>#{(home.updated_at || @website.updated_at).to_date.iso8601}</lastmod>\n"
        xml << "  </url>\n"
      end
      # Blog posts, which are client routes with no page row and so were in
      # no sitemap at all.
      blog_base = Websites::BlogPostUrl.blog_page_path(@website)
      sitemap_blog_posts(blog_base).each do |post|
        xml << "  <url>\n"
        xml << "    <loc>#{ERB::Util.html_escape("https://#{@canonical_host}#{Websites::BlogPostUrl.path_for(@website, post, base: blog_base)}")}</loc>\n"
        xml << "    <lastmod>#{(post.updated_at || post.published_at).to_date.iso8601}</lastmod>\n"
        xml << "  </url>\n"
      end
      xml << "</urlset>\n"

      render xml: xml, content_type: 'application/xml'
    end

    private

    # Capped: a sitemap is allowed 50,000 URLs, but a dealer with a huge feed
    # should not turn one crawler request into an unbounded query.
    SITEMAP_HOME_LIMIT = 5_000
    SITEMAP_BLOG_LIMIT = 1_000

    def sitemap_blog_posts(blog_base)
      return [] if blog_base.blank?

      @website.blog_posts.active.published_posts.order(published_at: :desc).limit(SITEMAP_BLOG_LIMIT)
    rescue StandardError => e
      Rails.logger.warn("[Public::Sites] sitemap blog posts failed for #{@website&.id}: #{e.message}")
      []
    end

    def servable_homes
      return [] if @website.company.nil?

      @website.company.vehicles
              .where(is_deleted: [false, nil], status: Websites::HomeUrl::SERVABLE_STATUSES)
              .order(updated_at: :desc)
              .limit(SITEMAP_HOME_LIMIT)
    rescue StandardError => e
      Rails.logger.warn("[Public::Sites] sitemap homes failed for #{@website&.id}: #{e.message}")
      []
    end

    def cache_publicly(edge_max_age)
      response.headers['Cache-Control'] =
        "public, max-age=#{BROWSER_MAX_AGE}, s-maxage=#{edge_max_age}, " \
        "stale-while-revalidate=#{STALE_WHILE_REVALIDATE}, stale-if-error=#{STALE_IF_ERROR}"
    end

    # Rails sets a session cookie on any response that touches the session, and a response
    # carrying Set-Cookie is treated as private: Cloudflare will not cache it. These pages
    # are wholly public and stateless, so the cookie has no purpose and its presence would
    # silently disable edge caching entirely.
    def strip_session_cookie
      response.headers.delete('Set-Cookie')
    end

    # Changes whenever the site, the page, or the frontend bundle changes, so a publish is
    # picked up on the next revalidation rather than waiting for the TTL to lapse.
    #
    # The records go in whole rather than their updated_at values: a bare Time renders at
    # second precision inside a cache key, so two edits in the same second produced an
    # identical ETag and the stale copy stayed served. Rails builds a record's cache key at
    # microsecond precision.
    def cache_subject
      [@website, @page, @blog_post, pages_version, Websites::SpaShell.version].compact
    end

    # Every page's timestamp, not just the one being served.
    #
    # The embedded payload carries the whole site: the header nav and footer links are built
    # from every page's title and flags. So renaming a page, or toggling it out of the nav,
    # changes what /about renders while touching only that other page's row. Without this
    # the ETag for /about was unchanged, it answered 304, and the old nav stayed on every
    # page except the one that was edited.
    #
    # website_pages does not touch: true its parent, so @website.updated_at cannot stand in
    # for this. A publish does bump the website, which is why the stale nav corrected itself
    # on the next publish and looked intermittent rather than broken.
    #
    # Microseconds, for the same reason the records above go in whole: a bare Time renders
    # at second precision in a cache key, so two edits in the same second produced an
    # identical ETag and the stale copy stayed served.
    def pages_version
      @website.website_pages.maximum(:updated_at)&.utc&.iso8601(6)
    end

    # A strong ETag, and deliberately no Last-Modified.
    #
    # This pairing is what took dealer sites down, so both halves matter:
    #
    # `etag:` produces a WEAK validator (W/"..."), and Cloudflare strips weak ETags on every
    # plan below Enterprise. The response reached the browser carrying only Last-Modified.
    #
    # Last-Modified can only describe the site record, and a frontend deploy changes the
    # page without touching it. So a browser holding a copy from before a deploy revalidated
    # with If-Modified-Since, got a 304, and kept reusing HTML that pointed at a bundle which
    # no longer existed. Permanently: every subsequent revalidation 304'd too. That is a
    # blank dealer site that no amount of reloading fixes.
    #
    # The ETag covers the shell version, so it does change on a frontend deploy. Making it
    # strong is what lets it survive Cloudflare and actually be used.
    def stale_check_passes?
      !stale?(strong_etag: cache_subject, public: true)
    end

    def resolve_site
      # Not request.host: dealer traffic arrives through a Worker that rewrites Host so
      # Render will accept it, carrying the real hostname in a verified header.
      @resolution = Websites::HostResolver.call(Websites::RequestHost.for(request))
      return render_not_found if @resolution.nil?

      @website = @resolution.website
      @canonical_host = @resolution.canonical_host
      @page = find_page
      # A nil page normally means "let the client route it": blog posts and home
      # detail pages are SPA routes with no website_pages row, so the shell is
      # the right answer. A path that names a real but unpublished landing page
      # is not that. Falling through would answer a draft's URL with the site,
      # which is the same as serving it as far as anyone linking it is concerned.
      return render_not_found if unpublished_landing_page?
      @vehicle = find_home
      # A /homes/ path whose id resolves to nothing is a dead listing, not a
      # dealer page. Saying so beats rendering the site shell under a URL that
      # will never have content.
      return render_not_found if @vehicle.nil? && Websites::HomeUrl.matches?(normalized_path)
      # Same for a blog post: a /blog/post/<slug> that names no published post.
      if @page.nil? && (slug = Websites::BlogPostUrl.slug_from(@website, normalized_path))
        @blog_post = @website.blog_posts.active.published_posts.find_by(slug: slug)
        return render_not_found if @blog_post.nil?
      end
      return if redirect_legacy_blog_post

      @metadata = Websites::PageMetadata.new(
        website: @website, page: @page, canonical_host: @canonical_host, vehicle: @vehicle,
        blog_post: @blog_post, blog_post_path: @blog_post && normalized_path
      ).to_h
    end

    # Applies the domain's force_ssl / force_www / redirect_type settings.
    #
    # These were stored and shown in Company Settings but read by nothing, so the toggles
    # saved a value and changed no behaviour. Now that Rails serves tenant sites it can
    # honour them directly, which is also better for the dealer than leaving both spellings
    # of their domain live: duplicate content splits search ranking between them.
    #
    # 301 rather than 302 so search engines consolidate on the canonical host.
    def enforce_canonical_host
      target = canonical_redirect_target
      return if target.nil?

      redirect_to target, status: :moved_permanently, allow_other_host: true
    end

    # An old /blog/<slug> link to a post we hold moves to the post's real address.
    # Absolute on the canonical host: dealer traffic reaches us through a Worker
    # that rewrites Host, so a relative redirect would send the visitor to Render.
    def redirect_legacy_blog_post
      return false unless @page.nil? && @blog_post.nil? && @vehicle.nil?

      slug = Websites::BlogPostUrl.legacy_slug_from(@website, normalized_path)
      return false if slug.blank?

      post = @website.blog_posts.active.published_posts.find_by(slug: slug)
      return false if post.nil?

      query = request.query_string.presence
      target = "https://#{@canonical_host}#{Websites::BlogPostUrl.path_for(@website, post)}#{"?#{query}" if query}"
      redirect_to target, status: :moved_permanently, allow_other_host: true
      true
    end

    # Host only. force_ssl is deliberately NOT enforced here: Cloudflare terminates TLS and
    # forwards to the origin over http, so a scheme redirect in Rails would fire on every
    # request that Cloudflare already served over HTTPS, producing an infinite loop. HTTPS
    # is Cloudflare's job and it already does it.
    def canonical_redirect_target
      domain = @resolution&.company_domain
      return own_domain_redirect_target if domain.nil?

      host = Websites::RequestHost.for(request)
      wanted_host = canonical_host_for(domain, host)
      return nil if wanted_host == host

      "#{request.scheme}://#{wanted_host}#{request.fullpath}"
    end

    # A site on its own domain also still answers on its platform address. Left
    # serving, that is a second complete copy of the site in Google, with each
    # copy calling itself the original, so the platform address sends people on.
    def own_domain_redirect_target
      status = @website&.domain_status
      return nil unless status && status[:state] == 'live' && status[:hostname].present?
      return nil if status[:hostname] == Websites::RequestHost.for(request)

      "https://#{status[:hostname]}#{request.fullpath}"
    end

    def canonical_host_for(domain, host)
      # force_www predates redirect_type and means the same thing as non_www_to_www. The
      # explicit selector wins; the older flag only applies when no selector is set.
      rule = domain.redirect_type.presence
      rule = domain.force_www ? 'non_www_to_www' : 'none' if rule.blank? || rule == 'none'

      case rule
      when 'non_www_to_www' then host.start_with?('www.') ? host : "www.#{host}"
      when 'www_to_non_www' then host.delete_prefix('www.')
      else host
      end
    end

    def find_page
      path = normalized_path
      # publicly_servable, not just undeleted: an unpublished landing page must
      # 404 rather than serve, which is what its publish toggle has always said.
      pages = @website.website_pages.publicly_servable

      pages.find_by(path: path) ||
        pages.find_by(path: path.delete_prefix('/')) ||
        (path == '/' ? pages.order(:order).first : nil)
    end

    # A landing page exists at this path and publicly_servable refused it.
    def unpublished_landing_page?
      return false if @page

      path = normalized_path
      @website.website_pages
              .landing_pages
              .where(is_deleted: [false, nil])
              .exists?(path: [path, path.delete_prefix('/')])
    end

    def normalized_path
      path = request.path.presence || '/'
      path = path.chomp('/') if path.length > 1
      path.presence || '/'
    end

    # Every page that exists, because every page that exists is reachable: find_page routes
    # by path and only excludes deleted pages, so a page left out of here was live and simply
    # undiscoverable.
    #
    # is_visible used to filter this. It was set by templates, written by no UI, and also
    # read as a nav veto, so pages ended up orphaned from the header, the footer and the
    # sitemap at once with no way for a dealer to change any of it. Placement is now
    # show_in_nav / show_in_footer, and listing is simply existence. Keeping a specific page
    # out of search is a per-page robots concern, which is a separate thing this never was.
    def visible_pages
      @website.website_pages
              .publicly_servable
              .order(:order)
    end

    def page_url(page)
      path = page.path.to_s
      path = "/#{path}" unless path.start_with?('/')
      path = '' if path == '/'
      "https://#{@canonical_host}#{path}"
    end

    # Seam for prerendered static HTML. Nothing writes this yet; when a publish-time
    # prerender step exists it stores HTML here and these pages become fully static with no
    # change to routing, resolution or metadata.
    def prerendered_body
      return nil if @page.nil?
      return nil unless @page.respond_to?(:prerendered_html)

      @page.prerendered_html.presence
    end

    def spa_shell
      Websites::SpaShell.fetch
    rescue Websites::SpaShell::ShellUnavailable => e
      Rails.logger.error("[Public::Sites] #{request.host}: #{e.message}")
      nil
    end

    # Replaces the shell's own title and injects the tags a crawler reads. Existing title
    # and description tags are removed first so the document does not end up with two.
    def inject_head(html)
      doc = html.sub(%r{<title>.*?</title>}im, '')
                .sub(%r{<meta\s+name=["']description["'][^>]*>}i, '')

      # The recovery script goes first, ahead of every asset tag in the document. A module
      # script that 404s can fire its error event while the parser is still working through
      # the head, so a listener registered at the end of the head would miss it and fall
      # back to the slow timeout.
      doc = doc.sub(%r{<head([^>]*)>}i) do
        "<head#{Regexp.last_match(1)}>\n#{stale_shell_recovery_tag}\n#{head_tags}"
      end

      # Before the app's own scripts, so the payload exists by the time it boots and it
      # never has to render an empty frame first.
      doc = doc.sub(%r{</head>}i) { "#{site_payload_tag}\n</head>" }

      doc = inject_tracking(doc)

      inject_prerendered_body(doc)
    end

    # Analytics and pixels, from the site's tracking_config merged with the
    # page's.
    #
    # Server side rather than in SiteRenderer, which is where the custom
    # head/body fields have been injected until now. A pixel that only fires
    # once React has mounted misses whoever leaves before that, and on an ad
    # landing page those are precisely the visitors being measured. Meta's own
    # install check also reads the delivered HTML, so a client-injected pixel
    # reports itself as not installed.
    #
    # Failure here costs measurement, not the page: a dealer's site must not go
    # dark because a snippet field holds something unexpected.
    def inject_tracking(doc)
      tags = Websites::TrackingTags.new(website: @website, page: @page).call
      doc = doc.sub(%r{</head>}i) { "#{tags.head}\n</head>" } if tags.head.present?
      doc = doc.sub(%r{<body([^>]*)>}i) { "<body#{Regexp.last_match(1)}>\n#{tags.body}" } if tags.body.present?
      doc
    rescue StandardError => e
      Rails.logger.warn("[Public::Sites] tracking injection failed for #{@website&.id}: #{e.message}")
      doc
    end

    # The crawlable copy of the page, in its own container BEFORE #root.
    #
    # Not inside #root, and that matters: the shell's recovery script decides
    # whether the app mounted by checking root.childElementCount, so filling
    # #root server side would make a failed mount look successful and disable
    # the recovery that keeps a stale bundle from leaving a blank site.
    #
    # The app removes this container when it mounts, so a visitor sees it only
    # for the moment before hydration, and a crawler that runs no JavaScript
    # keeps it.
    def inject_prerendered_body(doc)
      html = Websites::BodyRenderer.new(
        website: @website, page: @page, canonical_host: @canonical_host, vehicle: @vehicle,
        blog_post: @blog_post
      ).call
      return doc if html.blank?

      doc.sub(%r{<div id="root">}i) { "#{html}\n<div id=\"root\">" }
    rescue StandardError => e
      # A crawlable body is an enhancement. Losing it costs SEO; raising here
      # would cost the dealer their site.
      Rails.logger.warn("[Public::Sites] prerender failed for #{@website&.id}: #{e.message}")
      doc
    end

    # Recovers a page whose cached copy points at a bundle that no longer exists.
    #
    # The shell references content-hashed asset filenames. A frontend deploy makes the
    # previous ones 404, the host serves index.html in their place, and the browser refuses
    # an HTML response for a module script — leaving a dealer with a blank page. Short TTLs
    # narrow that window but cannot close it: the response was cached before the deploy.
    #
    # location.reload() is not enough on its own, and that is why the first version of this
    # did not work. A reload revalidates at best and is usually served straight from the
    # browser's own copy, so it returns the same dead HTML, the guard below then marks the
    # attempt as spent, and the visitor is left on the blank page for good. Recovery has to
    # request a URL neither the browser nor Cloudflare has seen, which is what the
    # cache-busting parameter is for.
    #
    # Two triggers: an asset that fails to load fires immediately, and a four second check
    # catches the case where the scripts loaded but nothing mounted. One attempt only,
    # tracked in sessionStorage, so a genuinely broken deploy renders nothing rather than
    # reloading forever.
    #
    # The parameter is stripped once the app mounts, so it never reaches a shared link or a
    # crawler's canonical URL.
    RECOVERY_PARAM = '__dt_reload'

    def stale_shell_recovery_tag
      <<~SCRIPT.html_safe # rubocop:disable Rails/OutputSafety
        <script>
        (function () {
          var KEY = 'dt-shell-retry';
          var PARAM = '#{RECOVERY_PARAM}';

          function mounted() {
            var root = document.getElementById('root');
            return !!root && root.childElementCount > 0;
          }

          function recover() {
            if (sessionStorage.getItem(KEY)) return;
            sessionStorage.setItem(KEY, '1');
            var url = new URL(window.location.href);
            url.searchParams.set(PARAM, Date.now().toString(36));
            window.location.replace(url.toString());
          }

          // An asset 404 comes back as index.html, which the browser rejects as a module
          // script. That error does not bubble, so the listener has to capture.
          //
          // Restricted to the app's own bundle. A dealer's tracking pixel or an ad blocker
          // killing a third-party script is not a stale shell, and reloading the page over
          // it would be a self-inflicted outage on a site that was rendering fine.
          window.addEventListener('error', function (e) {
            var el = e.target;
            if (!el || (el.tagName !== 'SCRIPT' && el.tagName !== 'LINK')) return;
            var src = el.src || el.href || '';
            if (src.indexOf('/assets/') === -1) return;
            if (mounted()) return;
            recover();
          }, true);

          window.addEventListener('load', function () {
            setTimeout(function () {
              if (mounted()) {
                sessionStorage.removeItem(KEY);
                var url = new URL(window.location.href);
                if (url.searchParams.has(PARAM)) {
                  url.searchParams.delete(PARAM);
                  window.history.replaceState({}, '', url.pathname + url.search + url.hash);
                }
                return;
              }
              recover();
            }, 4000);
          });
        })();
        </script>
      SCRIPT
    end

    # The site's content, embedded so the app can render it without a second round trip and
    # without needing to know how to resolve a hostname. Rails has already done that
    # resolution; repeating it client-side would be a second code path to keep in step.
    #
    # JSON inside a script tag, so "</script>" appearing in any dealer's copy cannot end the
    # tag early and inject markup. The forward slash escape is what prevents that.
    def site_payload_tag
      json = Websites::PublicPayload.for(@website).to_json
      # Cannot close the script tag early, whatever a dealer wrote in their copy.
      json = json.gsub('</', '<\\/')
      # Valid inside JSON strings, but a literal line break in JavaScript source.
      json = json.gsub("\u2028", '\\u2028').gsub("\u2029", '\\u2029')

      %(<script id="dealertide-site" type="application/json">#{json}</script>)
    rescue StandardError => e
      # A missing payload costs the rendered body, not the page: the head tags a crawler
      # reads are already correct.
      Rails.logger.error("[Public::Sites] payload build failed for #{@website&.id}: #{e.message}")
      ''
    end

    def head_tags
      tags = []
      tags << tag(:title, @metadata[:title])
      tags << meta_tag('description', @metadata[:description])
      tags << meta_tag('robots', @metadata[:robots])
      tags << link_tag('canonical', @metadata[:canonical_url])
      tags << link_tag('icon', @metadata[:favicon_url])
      tags << property_tag('og:title', @metadata[:title])
      tags << property_tag('og:description', @metadata[:description])
      tags << property_tag('og:url', @metadata[:canonical_url])
      tags << property_tag('og:type', @metadata[:og_type])
      tags << property_tag('og:site_name', @metadata[:site_name])
      tags << property_tag('og:image', @metadata[:og_image])
      tags << meta_tag('twitter:card', @metadata[:og_image].present? ? 'summary_large_image' : 'summary')
      tags << structured_data_tag
      tags.compact.join("\n")
    end

    # schema.org markup, which is what a search engine reads to know this is a
    # dealership at an address selling a home at a price, and what an AI
    # assistant reads when deciding what to quote.
    #
    # Never fatal. Bad markup costs rich results; a raised exception costs the
    # dealer their whole site.
    def structured_data_tag
      Websites::StructuredData.new(
        website: @website, page: @page, canonical_host: @canonical_host,
        vehicle: @vehicle, blog_post: @blog_post, blog_post_path: @blog_post && normalized_path
      ).to_tag
    rescue StandardError => e
      Rails.logger.warn("[Public::Sites] structured data failed for #{@website&.id}: #{e.message}")
      nil
    end

    # The home this request is for, by its own URL or by the older ?vehicle=
    # parameter, which stays supported so links already in the wild keep working.
    #
    # Scoped to the site's own company and to the statuses the public inventory
    # endpoint will actually serve. An id arriving from a URL must not be able to
    # pull another tenant's home, or a sold one, onto a dealer's page.
    def find_home
      id = Websites::HomeUrl.vehicle_id_from(normalized_path) || params[:vehicle].presence
      return nil if id.blank?

      @website.company.vehicles
              .where(is_deleted: [false, nil], status: Websites::HomeUrl::SERVABLE_STATUSES)
              .find_by(id: id)
    rescue StandardError
      nil
    end

    def tag(name, value)
      return nil if value.blank?

      "<#{name}>#{ERB::Util.html_escape(value)}</#{name}>"
    end

    def meta_tag(name, value)
      return nil if value.blank?

      %(<meta name="#{name}" content="#{ERB::Util.html_escape(value)}">)
    end

    def property_tag(property, value)
      return nil if value.blank?

      %(<meta property="#{property}" content="#{ERB::Util.html_escape(value)}">)
    end

    def link_tag(rel, href)
      return nil if href.blank?

      %(<link rel="#{rel}" href="#{ERB::Util.html_escape(href)}">)
    end

    # Errors are never cached. A site that is briefly unreachable, or one whose domain was
    # just wired up, must not have that failure pinned at the edge for minutes afterwards.
    def render_not_found
      response.headers['Cache-Control'] = 'no-store'
      render plain: 'Site not found', status: :not_found
    end

    # A path on a real site that names nothing: not a page, a home or a post.
    # These used to answer 200 with the site shell and a canonical pointing at
    # the home page, which a search engine reads as a duplicate of the home page
    # and an assistant reads as a page that exists. /homes itself stays, since
    # breadcrumbs link to it and the app renders the inventory there.
    def unknown_path?
      return false if @page || @vehicle || @blog_post

      path = normalized_path
      # Built into every site we host, so they answer even with no page there:
      # /sms-terms (E96 phase 4), which carriers check before approving texting,
      # and /accessibility, the statement every site footer links to.
      path != '/' && path != Websites::HomeUrl::PREFIX && !BUILT_IN_PATHS.include?(path)
    end

    SMS_TERMS_PATH = '/sms-terms'
    ACCESSIBILITY_PATH = '/accessibility'
    BUILT_IN_PATHS = [SMS_TERMS_PATH, ACCESSIBILITY_PATH].freeze

    # Still the site, so a visitor who mistyped gets its header and nav rather
    # than a bare error, but a 404 and noindex to everything else.
    def render_page_not_found(html)
      response.headers['Cache-Control'] = 'no-store'
      @metadata = @metadata.merge(robots: 'noindex, nofollow', canonical_url: nil)
      render html: inject_head(html).html_safe, status: :not_found, content_type: 'text/html' # rubocop:disable Rails/OutputSafety
    end

    def render_unavailable
      response.headers['Cache-Control'] = 'no-store'
      render plain: 'Site temporarily unavailable', status: :service_unavailable
    end
  end
end
