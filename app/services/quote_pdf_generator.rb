# frozen_string_literal: true

require 'prawn'
require 'prawn/table'
require 'net/http'

class QuotePdfGenerator
  def initialize(quote)
    @quote = quote
    @company = quote.company
    @account = quote.account
    @contact = quote.contact
    @location = quote.location
  end

  def generate
    brand = resolve_branding
    accent = brand[:accent]

    pdf = Prawn::Document.new(page_size: 'LETTER', margin: [50, 50, 80, 50])

    add_header(pdf, brand)
    pdf.move_down 20
    add_quote_info(pdf, accent)
    add_acceptance_stamp(pdf)
    pdf.move_down 20
    add_line_items(pdf, accent)
    pdf.move_down 20
    add_totals(pdf, accent)

    if @quote.notes.present?
      pdf.move_down 25
      add_notes(pdf, accent)
    end

    # Terms & Conditions (from dedicated column or custom_fields fallback)
    terms_text = @quote.terms.presence || @quote.custom_fields&.dig('termsConditions').presence
    if terms_text.present?
      pdf.move_down 20
      add_terms(pdf, accent, terms_text)
    end

    # The home on its own page after the quote (backlog E73).
    add_home_page(pdf, accent) if @quote.show_home

    add_footer(pdf)

    pdf.render
  end

  private

  # ── BRANDING RESOLUTION (same pattern as invoices) ──
  def resolve_branding
    loan_settings = @company.loan_settings || {}
    source_pref = loan_settings['invoice_branding_source'] || 'location'
    location = @location

    # Resolve branding settings (location → company fallback)
    branding = {}
    if source_pref == 'location' && location.present?
      branding = Setting.get('Location', location.id, 'branding') rescue {} || {}
    end
    if branding.blank?
      branding = Setting.get('Company', @company.id, 'branding') rescue {} || {}
    end
    branding ||= {}

    # Logo URL
    logo_url = branding['logo'].presence

    # Address from location or first active location
    addr_source = location || @company.locations.where(active: true).first
    address = {
      name: source_pref == 'company' ? @company.name : (location&.name || @company.name),
      phone: addr_source&.phone,
      email: addr_source&.email,
      line1: addr_source&.respond_to?(:address_line1) ? addr_source.address_line1 : nil,
      city: addr_source&.city,
      state: addr_source&.state,
      zip: addr_source&.respond_to?(:zip_code) ? addr_source.zip_code : nil
    }

    # Accent color (strip # for Prawn)
    accent = (branding['primaryColor'] || branding['primary_color'] || '#2563EB').to_s.delete('#')

    { logo_url: logo_url, address: address, accent: accent, company_name: @company.name }
  end

  # ── LOGO LOADING ──
  def load_logo(url)
    return nil unless url.present?

    # Try local file first (for /uploads/ paths)
    if url.include?('/uploads/')
      relative_path = url.sub(%r{^https?://[^/]+}, '')
      upload_base = ENV['UPLOAD_PATH'] || Rails.root.join('public', 'uploads')
      local_path = File.join(upload_base.to_s.sub(/\/uploads$/, ''), relative_path.sub(/^\//, ''))
      alt_path = File.join(upload_base.to_s, relative_path.sub(%r{^/uploads/}, ''))

      return File.binread(local_path) if File.exist?(local_path)
      return File.binread(alt_path) if File.exist?(alt_path)
    end

    # HTTP download with redirect following
    return nil unless url.start_with?('http://', 'https://')
    uri = URI.parse(url)
    redirects = 0
    loop do
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == 'https')
      http.open_timeout = 5
      http.read_timeout = 10
      response = http.request(Net::HTTP::Get.new(uri.request_uri))
      case response
      when Net::HTTPSuccess then return response.body
      when Net::HTTPRedirection
        redirects += 1
        return nil if redirects > 3
        uri = URI.parse(response['location'])
      else return nil
      end
    end
  rescue => e
    Rails.logger.warn "[QuotePDF] Failed to load logo: #{e.message}"
    nil
  end

  # ── THE HOME (backlog E73) ──
  # Its own page after the quote, when the rep chose to show the home: the
  # facts, a lead photo, two more side by side, the floor plan and the
  # features. A picture that will not load or is not JPEG or PNG is left out.
  def add_home_page(pdf, accent)
    home = QuoteHomeShowcase.for(@quote)
    return unless home

    photos = Array(home['photos']).lazy.filter_map { |u| printable_image(u) }.first(3)
    plan = printable_image(Array(home['floor_plans']).first)
    return if photos.empty? && plan.nil? && home['features'].blank?

    pdf.start_new_page
    pdf.text 'The home', size: 16, style: :bold, color: accent
    pdf.move_down 4
    pdf.text home['title'].to_s, size: 12, style: :bold
    facts = [home['bedrooms'] && "#{home['bedrooms']} bed", home['bathrooms'] && "#{home['bathrooms'].to_s.sub(/\.0\z/, '')} bath",
             home['square_feet'] && "#{home['square_feet']} sq ft", home['size'], home['model_number'] && "Model #{home['model_number']}"].compact
    pdf.text facts.join('   ·   '), size: 9, color: '555555' if facts.any?
    pdf.move_down 10

    if photos.first
      pdf.image StringIO.new(photos.first), fit: [pdf.bounds.width, 230], position: :center
      pdf.move_down 8
    end
    if photos.size > 1
      gap = 10
      width = (pdf.bounds.width - gap) / 2
      top = pdf.cursor
      photos.drop(1).each_with_index do |img, i|
        pdf.bounding_box([i * (width + gap), top], width: width, height: 120) do
          pdf.image StringIO.new(img), fit: [width, 120], position: :center
        end
      end
      pdf.move_down 10
    end
    if plan
      pdf.text 'Floor plan', size: 9, style: :bold, color: '555555'
      pdf.move_down 3
      pdf.image StringIO.new(plan), fit: [pdf.bounds.width, 190], position: :center
      pdf.move_down 8
    end
    pdf.text home['features'].join('  ·  '), size: 9 if home['features'].present?
  end

  def printable_image(url)
    return nil if url.blank?

    # Champion's image service sends WebP unless asked for JPEG.
    url = "#{url}#{url.include?('?') ? '&' : '?'}fmt=jpg&wid=1400" if url.include?('scene7.com') && !url.include?('fmt=')
    data = load_logo(url)
    return nil unless data

    jpeg = data.byteslice(0, 3)&.bytes == [0xFF, 0xD8, 0xFF]
    png = data.byteslice(0, 8) == "\x89PNG\r\n\x1A\n".b
    jpeg || png ? data : nil
  end

  # ── HEADER ──
  def add_header(pdf, brand)
    header_top = pdf.cursor
    accent = brand[:accent]
    addr = brand[:address]

    # Logo or company name (left)
    logo_loaded = false
    if brand[:logo_url].present?
      begin
        logo_data = load_logo(brand[:logo_url])
        if logo_data
          pdf.image StringIO.new(logo_data), fit: [150, 60], position: :left
          logo_loaded = true
        end
      rescue => e
        Rails.logger.warn "[QuotePDF] Logo render error: #{e.message}"
      end
    end
    pdf.text brand[:company_name], size: 18, style: :bold unless logo_loaded

    logo_bottom = pdf.cursor

    # Address block (right-aligned)
    pdf.bounding_box([pdf.bounds.right - 200, header_top], width: 200) do
      pdf.text addr[:name], size: 11, style: :bold, align: :right
      pdf.text addr[:phone], size: 9, align: :right if addr[:phone].present?
      pdf.text addr[:line1], size: 9, align: :right if addr[:line1].present?
      city_state = [addr[:city], addr[:state], addr[:zip]].compact.join(', ')
      pdf.text city_state, size: 9, align: :right if city_state.present?
      pdf.text addr[:email], size: 9, align: :right if addr[:email].present?
    end

    pdf.move_cursor_to [logo_bottom, pdf.cursor].min - 5
    pdf.stroke_color accent
    pdf.line_width = 1.5
    pdf.stroke_horizontal_rule
    pdf.stroke_color '000000'
  end

  # ── QUOTE INFO (4 columns, no overlap) ──
  def add_quote_info(pdf, accent)
    meta_top = pdf.cursor
    w = pdf.bounds.width

    # Column 1: Billed To (35%)
    pdf.bounding_box([0, meta_top], width: w * 0.35) do
      pdf.text 'Billed To', size: 8, color: accent
      if @contact
        pdf.text "#{@contact.first_name} #{@contact.last_name}".strip, size: 11, style: :bold
        pdf.text @contact.email, size: 9 if @contact.email.present?
        pdf.text @contact.phone, size: 9 if @contact.phone.present?

        # Address waterfall: contact delivery → contact main → account billing
        addr = resolve_billed_to_address
        if addr[:street].present?
          pdf.text addr[:street], size: 9
          city_line = [addr[:city], addr[:state]].compact.reject(&:blank?).join(', ')
          city_line += " #{addr[:zip]}" if addr[:zip].present?
          pdf.text city_line, size: 9 if city_line.present?
        end
      elsif @account
        pdf.text @account.name, size: 11, style: :bold
        # Account billing address
        if @account.billing_street.present?
          pdf.text @account.billing_street, size: 9
          city_line = [@account.billing_city, @account.billing_state].compact.reject(&:blank?).join(', ')
          city_line += " #{@account.billing_postal_code}" if @account.billing_postal_code.present?
          pdf.text city_line, size: 9 if city_line.present?
        end
      end
    end

    # Column 2: Dates (20%)
    pdf.bounding_box([w * 0.35, meta_top], width: w * 0.20) do
      pdf.text 'Quote Date', size: 8, color: accent
      pdf.text @quote.created_at.strftime('%m/%d/%Y'), size: 10
      if @quote.valid_until.present?
        pdf.move_down 8
        pdf.text 'Valid Until', size: 8, color: accent
        pdf.text @quote.valid_until.strftime('%m/%d/%Y'), size: 10
      end
    end

    # Column 3: Quote Number (20%)
    pdf.bounding_box([w * 0.55, meta_top], width: w * 0.20) do
      pdf.text 'Quote Number', size: 8, color: accent
      pdf.text (@quote.quote_number || "##{@quote.id}"), size: 10, style: :bold
    end

    # Column 4: Total (25%, right-aligned)
    pdf.bounding_box([w * 0.75, meta_top], width: w * 0.25) do
      pdf.text 'Quote Total', size: 8, color: accent, align: :right
      pdf.text format_currency(@quote.total || 0), size: 20, style: :bold, align: :right
    end

    pdf.move_cursor_to meta_top - 100
  end

  # The green badge saying who accepted this quote, when, and from which address.
  def add_acceptance_stamp(pdf)
    return unless @quote.status == 'accepted'

    lines = [@quote.acceptance_summary(@company.time_zone)]
    pdf.move_down 10
    pdf.table([[{ content: 'ACCEPTED', font_style: :bold, text_color: 'FFFFFF', background_color: '15803D', align: :center, valign: :center },
                { content: lines.join("\n"), text_color: '14532D', background_color: 'F0FDF4', valign: :center }]],
              width: pdf.bounds.width, column_widths: { 0 => 80 },
              cell_style: { size: 9, borders: [], padding: [7, 10] })
  end

  # ── LINE ITEMS ──
  # Totals only (pricing_display 'bundled'): the buyer sees what is included,
  # not what each line costs; credits are summed as Savings in the totals.
  def totals_only? = @quote.pricing_display == 'bundled'

  def line_total(item) = (item['total'] || item['line_total'] || item['lineTotal'] || 0).to_f

  def add_line_items(pdf, accent)
    items = @quote.items || []
    return pdf.text('No line items', size: 10, color: '999999', style: :italic) if items.empty?
    return add_included_items(pdf, accent, items) if totals_only?

    # Check if ANY item has a non-zero discount
    has_discounts = items.any? do |item|
      d = (item['discount'] || item['Discount'] || 0).to_f
      d > 0
    end

    # Build header row based on whether discounts exist
    if has_discounts
      table_data = [['Description', 'Qty', 'Unit Price', 'Discount', 'Total']]
    else
      table_data = [['Description', 'Qty', 'Unit Price', 'Total']]
    end

    items.each do |item|
      desc = item['description'] || item['name'] || ''
      qty = item['quantity'] || item['qty'] || 1
      price = item['unit_price'] || item['unitPrice'] || item['rate'] || 0
      discount = (item['discount'] || 0).to_f
      total = item['total'] || item['line_total'] || item['lineTotal'] || 0

      # Add taxable indicator (a credit lowers the taxed amount; it is not a taxed charge)
      taxable = item['taxable'] == true || item['taxable'] == 'true'
      # A $0 line is a choice that comes with the home (a color, a standard
      # finish): it says so rather than reading as a missing price.
      no_charge = price.to_f.zero? && total.to_f.zero?
      desc += ' +Tax' if taxable && total.to_f.positive?

      row = [desc, qty.to_s, no_charge ? '' : format_currency(price)]
      row << (no_charge ? '' : format_currency(discount)) if has_discounts
      row << (no_charge ? 'No charge' : format_currency(total))
      table_data << row

      # Add item notes as a sub-row if present
      item_notes = item['notes'] || item['Notes'] || ''
      if item_notes.present?
        col_span = has_discounts ? 5 : 4
        table_data << [{ content: item_notes, colspan: col_span, text_color: '666666', font_style: :italic, size: 8 }]
      end
    end

    num_cols = has_discounts ? 5 : 4
    right_cols = has_discounts ? (1..4) : (1..3)

    pdf.table(table_data, header: true, width: pdf.bounds.width,
              cell_style: { padding: [8, 6], size: 10, border_width: 0.5, border_color: 'DDDDDD' }) do |t|
      t.row(0).font_style = :bold
      t.row(0).text_color = 'FFFFFF'
      t.row(0).background_color = accent
      t.row(0).border_color = accent
      t.columns(right_cols).align = :right
    end
  end

  def add_included_items(pdf, accent, items)
    table_data = [['Included', 'Qty']]
    items.reject { |item| line_total(item).negative? }.each do |item|
      table_data << [item['description'] || item['name'] || '', (item['quantity'] || item['qty'] || 1).to_s]
    end
    pdf.table(table_data, header: true, width: pdf.bounds.width,
              cell_style: { padding: [8, 6], size: 10, border_width: 0.5, border_color: 'DDDDDD' }) do |t|
      t.row(0).font_style = :bold
      t.row(0).text_color = 'FFFFFF'
      t.row(0).background_color = accent
      t.row(0).border_color = accent
      t.columns(1).align = :right
    end
  end

  # ── TOTALS ──
  def add_totals(pdf, accent)
    cf = @quote.custom_fields || {}
    overall_discount = (cf['overallDiscount'] || cf['overall_discount'] || 0).to_f
    shipping_cost = (cf['shippingCost'] || cf['shipping_cost'] || 0).to_f
    deposit_required = cf['depositRequired'] || cf['deposit_required']
    deposit_amount = (cf['depositAmount'] || cf['deposit_amount'] || 0).to_f

    totals_data = []

    # Items subtotal (before overall discount)
    items_subtotal = (@quote.subtotal || 0).to_f + overall_discount - shipping_cost
    if overall_discount > 0 || shipping_cost > 0
      totals_data << ['Items Subtotal', format_currency(items_subtotal)]
    end

    # Overall discount
    if overall_discount > 0
      discount_label = 'Overall Discount'
      dv = cf['discountValue'] || cf['discount_value']
      dt = cf['discountType'] || cf['discount_type']
      if dt == 'percentage' && dv.present?
        discount_label = "Discount (#{dv}%)"
      end
      totals_data << [discount_label, "-#{format_currency(overall_discount)}"]
    end

    # Shipping
    if shipping_cost > 0
      totals_data << ['Shipping/Delivery', format_currency(shipping_cost)]
    end

    if totals_only?
      credits = (@quote.items || []).sum { |item| [line_total(item), 0].min }
      if credits.negative?
        totals_data << ['Price', format_currency((@quote.items || []).sum { |item| [line_total(item), 0].max })]
        totals_data << ['Savings', format_currency(credits)]
      end
    end
    totals_data << ['Subtotal', format_currency(@quote.subtotal || 0)]
    tax_rows.each { |row| totals_data << row }
    totals_data << ['Total', format_currency(@quote.total || 0)]

    # Deposit
    if deposit_required && deposit_amount > 0
      totals_data << ['Deposit Required', format_currency(deposit_amount)]
    end

    pdf.table(totals_data, position: :right, width: 250,
              cell_style: { borders: [], padding: [6, 8], size: 10 }) do |t|
      t.columns(0).font_style = :bold
      t.columns(1).align = :right
      # Style the Total row (second to last, or last if no deposit)
      total_row_idx = deposit_required && deposit_amount > 0 ? -2 : -1
      t.row(total_row_idx).font_style = :bold
      t.row(total_row_idx).size = 14
      t.row(total_row_idx).borders = [:top]
      t.row(total_row_idx).border_width = 2
      t.row(total_row_idx).border_color = accent
    end
  end

  # A home sale taxed by the state's rules shows its state and county lines
  # (Florida's county surtax on the first $5,000, E119); anything else one Tax line.
  def tax_rows
    detail = @quote.try(:tax_detail).to_h
    county = detail['county'].to_h
    return [['Tax', format_currency(@quote.tax || 0)]] if detail.blank? || county['amount'].to_f.zero?

    rates = detail['rates'].to_h
    state_part = detail['slots'].to_h.values_at('state', 'city').sum(&:to_f)
    cap = county['cap'].present? ? " of first #{format_currency(county['cap'])}" : ''
    [["Sales tax (#{detail['state']} #{pct(rates['state'].to_f + rates['city'].to_f)})", format_currency(state_part)],
     ["#{county['name'].to_s.sub(/\s+county\z/i, '')} County tax (#{pct(county['rate'])}#{cap})", format_currency(county['amount'])]]
  end

  def pct(value)
    d = value.to_d
    "#{d.frac.zero? ? d.to_i : d.round(3).to_s('F')}%"
  end

  # ── NOTES ──
  def add_notes(pdf, accent)
    pdf.text 'Notes', size: 11, style: :bold, color: accent
    pdf.move_down 5
    pdf.text @quote.notes, size: 10
  end

  # ── TERMS & CONDITIONS ──
  def add_terms(pdf, accent, terms_text)
    pdf.text 'Terms & Conditions', size: 11, style: :bold, color: accent
    pdf.move_down 5
    pdf.text terms_text, size: 8, color: '444444'
  end

  # ── FOOTER ──
  def add_footer(pdf)
    pdf.repeat(:all) do
      pdf.bounding_box([0, -25], width: pdf.bounds.width, height: 20) do
        pdf.font_size(8) { pdf.text 'Thank you for your business!', align: :center, style: :italic, color: '999999' }
      end
    end
    pdf.number_pages 'Page <page> of <total>', at: [pdf.bounds.right - 150, -45], align: :right, size: 8, color: '999999'
  end

  # Resolve billed-to address: contact delivery → contact main → account billing
  def resolve_billed_to_address
    # 1. Contact delivery address (ship-to)
    if @contact&.respond_to?(:delivery_street) && @contact.delivery_street.present?
      return {
        street: @contact.delivery_street,
        city: @contact.delivery_city,
        state: @contact.delivery_state,
        zip: @contact.delivery_zip
      }
    end

    # 2. Contact main address
    if @contact&.respond_to?(:street) && @contact.street.present?
      return {
        street: @contact.street,
        city: @contact.city,
        state: @contact.state,
        zip: @contact.zip
      }
    end

    # 3. Account billing address
    if @account&.respond_to?(:billing_street) && @account.billing_street.present?
      return {
        street: @account.billing_street,
        city: @account.billing_city,
        state: @account.billing_state,
        zip: @account.billing_postal_code
      }
    end

    { street: nil, city: nil, state: nil, zip: nil }
  end

  # -1918.44 prints as -$1,918.44 (the sign used to be dropped, so credits read as charges).
  def format_currency(amount)
    number = amount.to_f
    whole, decimal = sprintf('%.2f', number.abs).split('.')
    whole_with_commas = whole.reverse.scan(/\d{1,3}/).join(',').reverse
    "#{'-' if number.round(2).negative?}$#{whole_with_commas}.#{decimal}"
  end
end
