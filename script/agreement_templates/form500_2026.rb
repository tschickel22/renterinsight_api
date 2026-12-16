# frozen_string_literal: true

# Builds the 2026 Form 500 purchase agreement (Jenkins EV500, Rev 11/26) for one
# state as a PLATFORM template, offered to every company whose forms resolve to
# that state (Company Settings, states of operation). One script, three forms:
# Mississippi, New Hampshire and Maine share one layout and differ only where
# noted below (tax line, remarks rows, the documents Maine lists).
#
#   bin/rails runner script/agreement_templates/form500_2026.rb ME RI-00014 --expect "DealerTide"
#   bin/rails runner script/agreement_templates/form500_2026.rb ME RI-00014 --expect "DealerTide" --apply
#
# Preview is the default and changes nothing. --apply uploads the PDF and
# creates the template, or rebuilds it in place on a re-run so agreements made
# from it keep their link. The account is the platform tenant that owns the
# PDF's storage folder; --expect guards against the wrong one, because account
# numbers come from company ids and differ per environment.
#
# This is a NEW template beside the older Mississippi Form 500 (form500_ms.rb,
# FORM500_MS). It does not change or retire that one; whether to is Tom's call.
#
# Pages: 1 the agreement, 2 additional terms, 3 Continuation Sheet 1A (option
# lines 16 to 33, its total carried back to page 1).
#
# The PDFs beside this file are the purchased fillable forms with every empty
# field removed and the state title and form number baked into the page, so
# they render exactly as the originals. Each box below sits on the rectangle
# the form's own field used (points from the top left, converted to percent of
# a 612 x 792 page). See README.md in this folder before changing anything.

STATES = {
  'MS' => { name: 'Mississippi', pdf: 'form500_ms_2026.pdf',
            tax_label: 'Sales tax (taxable items only)', tax_from: 'deal.tax_amount',
            remarks: [458.6, 36.7] },
  'NH' => { name: 'New Hampshire', pdf: 'form500_nh_2026.pdf',
            # New Hampshire has no sales tax. The line is the buyer's share of real
            # estate transfer tax, which we don't hold, so the dealer types it.
            tax_label: 'Applicable transfer tax (Buyer\'s share)', tax_from: nil,
            remarks: [474.3, 18.1] },
  'ME' => { name: 'Maine', pdf: 'form500_me_2026.pdf',
            tax_label: 'Sales tax (taxable items only)', tax_from: 'deal.tax_amount',
            # Maine's tax notice fills the space the other states leave for remarks;
            # remarks go on Sheet 1A.
            remarks: nil }
}.freeze

state   = ARGV[0].to_s.upcase
account = ARGV[1]
abort "usage: bin/rails runner #{__FILE__} <#{STATES.keys.join('|')}> <account_number> --expect \"<name>\" [--apply]" unless STATES.key?(state) && account
expect  = ARGV[ARGV.index('--expect') + 1] if ARGV.include?('--expect')
apply   = ARGV.include?('--apply')
abort 'Pass --expect "<part of the company name>" so the template cannot land on the wrong tenant.' if expect.blank?

company = Company.find_by(account_number: account) or abort "No company with account number #{account}."
unless company.name.downcase.include?(expect.downcase)
  abort "#{account} is \"#{company.name}\" (id #{company.id}), which does not match \"#{expect}\". Nothing changed."
end

ST          = STATES[state]
PDF_PATH    = File.expand_path(ST[:pdf], __dir__)
FORM_NUMBER = "FORM500_#{state}_2026"
NAME        = "Form 500 Purchase Agreement - #{state} (Rev 11/26)"
PREFIX      = "#{state.downcase}500_26"

BUYER_1 = 0
BUYER_2 = 1
DEALER  = 2
DEFAULT_SIGNERS = [
  { role: 'signer', order_index: 0, label: 'Buyer 1' },
  { role: 'signer', order_index: 1, label: 'Buyer 2' },
  { role: 'signer', order_index: 2, label: 'Dealer (Approved By)' }
].freeze

PAGE_W = 612.0
PAGE_H = 792.0
PAGE1_OPTION_ROWS = 15 # rows 0..14 on page 1, the rest on Sheet 1A

@definitions = {}
@placements  = []

def place(page, key, label, type, x, y, w, h, extra = {})
  @placements << {
    'id' => "#{PREFIX}_#{@placements.size + 1}",
    'fieldKey' => key, 'fieldLabel' => label, 'fieldType' => type,
    'page' => page - 1,
    'x' => (x / PAGE_W * 100).round(2), 'y' => (y / PAGE_H * 100).round(2),
    'width' => (w / PAGE_W * 100).round(2), 'height' => (h / PAGE_H * 100).round(2)
  }.merge(extra)
end

# A box the preparer fills (or that starts from the deal and stays editable).
def field(page, key, label, x, y, w, h = 12.6, type: 'text', group: 'general', merge_from: nil, formula: nil)
  @definitions[key] ||= {
    'key' => key, 'label' => label, 'type' => type, 'group' => group, 'page' => page,
    'required' => false, 'position' => @definitions.size + 1, 'filled_by' => 'preparer'
  }.tap do |d|
    d['merge_from'] = merge_from if merge_from
    d['formula'] = formula if formula
    d['format_as'] = 'currency' if type == 'currency'
  end
  place(page, "custom.#{key}", label, type, x, y, w, h, 'isCustomField' => true, 'isSignerField' => false)
end

# A value we already hold, placed as the merge field itself.
def merge(page, key, label, x, y, w, h = 12.6, type: 'text')
  place(page, key, label, type, x, y, w, h, 'isCustomField' => false, 'isSignerField' => false)
end

def signer(page, who, x, y, w, h, label)
  place(page, 'signer.signature', label, 'signature', x, y, w, h, 'isCustomField' => false, 'isSignerField' => true, 'signerIndex' => who)
end

def checkbox(page, key, label, x, y, group:, merge_from: nil)
  field page, key, label, x - 1, y - 1, 10.2, 9.4, type: 'checkbox', group: group, merge_from: merge_from
end

# Dealer header (pages 1 and 3): logo in the open space on the left (Location
# branding, else Company), name, address, phone and website in the form's
# centred block, and the dealer license number box on the right.
def dealer_header(page, dy)
  merge page, 'company.logo', 'Dealer logo', 24, 24 + dy, 115, 70, type: 'image'
  merge page, 'company.name', 'Dealer name', 144.2, 28.3 + dy, 323.6, 15
  merge page, 'company.address', 'Dealer address', 144.2, 43.5 + dy, 323.6, 11.5
  merge page, 'company.phone', 'Dealer phone', 144.2, 55.5 + dy, 323.6, 11.5
  merge page, 'company.website', 'Dealer website', 144.2, 67.5 + dy, 323.6, 11.5
  # The license for this form's state, from Company Settings > States of Operation.
  merge page, 'company.license_number', 'Dealer license #', 513.7, 84.9 + dy, 77.6
end

# Buyer, delivery and home rows (pages 1 and 3; page 3 sits 3.5 points higher).
def buyer_and_home(page, dy)
  field page, 'buyer_names', 'Buyer(s)', 22.1, 106.2 + dy, 323.4, group: 'buyer', merge_from: 'deal.buyer_names'
  merge page, 'contact.phone', 'Home phone', 352.2, 106.2 + dy, 78.4
  merge page, 'contact.mobile_phone', 'Cell phone', 434.6, 106.2 + dy, 78.8
  merge page, 'date.today', 'Date', 516.4, 106.2 + dy, 75.2, type: 'date'
  merge page, 'contact.street', 'Address', 22.1, 127.1 + dy, 249.3
  merge page, 'contact.city', 'City', 273.1, 127.1 + dy, 95.6
  merge page, 'contact.state', 'State', 370.6, 127.1 + dy, 28.9
  merge page, 'contact.zip', 'ZIP', 400.5, 127.1 + dy, 33.7
  merge page, 'contact.email', 'Email', 435.8, 127.1 + dy, 155.5
  merge page, 'deal.delivery_street', 'Delivery address', 22.1, 148.3 + dy, 270.1
  merge page, 'deal.delivery_city', 'Delivery city', 293.8, 148.3 + dy, 94.7
  merge page, 'deal.delivery_state', 'Delivery state', 389.8, 148.3 + dy, 28.9
  merge page, 'deal.delivery_zip', 'Delivery ZIP', 419.8, 148.3 + dy, 33.7
  merge page, 'deal.owner_name', 'Sales person', 455.1, 148.3 + dy, 136.1

  checkbox page, 'unit_single_section', 'Single section', 66.9, 163.6 + dy, group: 'unit', merge_from: 'vehicle.is_single_section'
  checkbox page, 'unit_multi_section', 'Multi-section', 144.7, 163.6 + dy, group: 'unit', merge_from: 'vehicle.is_multi_section'
  checkbox page, 'unit_new', 'New', 66.9, 174.6 + dy, group: 'unit', merge_from: 'vehicle.is_new'
  checkbox page, 'unit_used', 'Used', 144.7, 174.6 + dy, group: 'unit', merge_from: 'vehicle.is_used'
  merge page, 'vehicle.make', 'Manufacturer', 215.3, 172.1 + dy, 119.8
  merge page, 'vehicle.model', 'Model', 337.6, 172.1 + dy, 113.1
  merge page, 'vehicle.serial_number', 'Serial number', 452.5, 172.1 + dy, 138.8
  # HUD label numbers are known only once the home is built; the dealer types them.
  field page, 'hud_label', 'HUD label / certification #', 22.1, 193.5 + dy, 106.3, group: 'unit'
  merge page, 'vehicle.year', 'Year', 130.2, 193.5 + dy, 35.2
  merge page, 'vehicle.bedrooms', 'Bedrooms', 166.5, 193.5 + dy, 46.2
  merge page, 'vehicle.bathrooms', 'Baths', 214.4, 193.5 + dy, 39.6
  merge page, 'vehicle.length', 'Floor size L', 266, 193.5 + dy, 41.6
  merge page, 'vehicle.width', 'Floor size W', 322, 193.5 + dy, 40
  merge page, 'vehicle.exterior_color', 'Color', 363.3, 193.5 + dy, 133.8
  field page, 'estimated_delivery_date', 'Estimated delivery date', 498.6, 193.5 + dy, 92.6, type: 'date', group: 'unit', merge_from: 'deal.delivery_date'
end

# Option rows: a narrow "*" box (not taxable) before the description, as dealers
# mark it by hand, then the amount.
def option_row(page, i, y, h, desc_x, desc_w, amount_x, amount_w)
  merge page, "deal.line_items_options[#{i}].tax_mark", "Optional equipment #{i + 1} non-taxable (*)", desc_x, y, 10.0, h
  merge page, "deal.line_items_options[#{i}].description", "Optional equipment #{i + 1}", desc_x + 10, y, desc_w - 10, h
  merge page, "deal.line_items_options[#{i}].line_total", "Optional equipment #{i + 1} amount", amount_x, y, amount_w, h, type: 'currency'
end

# ── Page 1: Purchase Agreement ────────────────────────────────────────────
dealer_header 1, 0
buyer_and_home 1, 0

checkbox 1, 'payment_cash', 'Payment method: cash', 152.3, 209.9, group: 'pricing', merge_from: 'deal.is_cash'
checkbox 1, 'payment_financed', 'Payment method: financed', 200.0, 209.9, group: 'pricing', merge_from: 'deal.is_financed'
field 1, 'lender', 'Lender, if known', 346.4, 208.4, 245.5, 10, group: 'pricing', merge_from: 'deal.lender_name'

# Insulation disclosure (FTC 16 CFR 460.16)
[['ceiling', 'C', 267.9, 'vehicle.insulation_r_roof'], ['exterior_walls', 'E', 280.0, 'vehicle.insulation_r_wall'],
 ['floors', 'F', 291.9, 'vehicle.insulation_r_floor']].each do |loc, _, y, r_from|
  name = loc.tr('_', ' ').capitalize
  field 1, "insulation_#{loc}_r_value", "#{name} R-value", 86.7, y, 41.1, 9.9, group: 'insulation', merge_from: r_from
  field 1, "insulation_#{loc}_thickness", "#{name} thickness", 129.8, y, 50.9, 9.9, group: 'insulation'
  field 1, "insulation_#{loc}_type", "#{name} insulation type", 182.8, y, 155.6, 9.9, group: 'insulation', merge_from: 'vehicle.insulation_type'
end

# Price column. Lines fill from the deal and stay editable; the sub-total, cash
# price, credits and unpaid balance are formulas so the column adds up. The 2026
# form has no "non-taxable items" line: every option goes in Optional Equipment
# and sales tax is figured on the taxable ones only (the "*" shows which).
def price(key, label, y, x: 532.0, w: 59.2, **opts)
  field 1, key, label, x, y, w, 10.9, type: 'currency', group: 'pricing', **opts
end

def charge_line(n, y)
  field 1, "other_charge_#{n}_label", "Other charge #{n} (description)", 344.6, y, 179.3, 10.9, group: 'pricing'
  price "other_charge_#{n}", "Other charge #{n}", y
end

price 'base_price', 'Base price of unit', 220.1, merge_from: 'deal.selling_price'
price 'optional_equipment', 'Optional equipment', 232.0, formula: '=balance_carried'
charge_line 1, 243.8
price 'sub_total', 'Sub-total', 255.8, formula: '=base_price + optional_equipment + other_charge_1'
charge_line 2, 267.6
charge_line 3, 279.9
charge_line 4, 292.0
price 'insurance', 'Insurance (if elected by Buyer)', 304.0
price 'government_fees', 'Title / registration / government fees', 315.8, merge_from: 'deal.fee_total'
price 'sales_tax', ST[:tax_label], 327.9, **(ST[:tax_from] ? { merge_from: ST[:tax_from] } : {})
price 'cash_purchase_price', 'Cash purchase price', 339.9,
      formula: '=sub_total + other_charge_2 + other_charge_3 + other_charge_4 + insurance + government_fees + sales_tax'
price 'trade_in_allowance', 'Trade-in allowance', 351.5, x: 466.0, merge_from: 'deal.trade_allowance'
price 'less_balance_due', 'Less balance due on trade', 363.3, x: 466.0, merge_from: 'deal.trade_payoff'
price 'net_allowance', 'Net allowance', 375.4, x: 466.0, formula: '=trade_in_allowance - less_balance_due'
price 'cash_down_payment', 'Cash down payment', 387.5, x: 466.0, merge_from: 'deal.contract_down_payment'
price 'cash_as_agreed', 'Cash as agreed', 399.6, x: 466.0, merge_from: 'deal.additional_payment'
price 'less_total_credits', 'Less total credits', 411.9, formula: '=net_allowance + cash_down_payment + cash_as_agreed'
price 'unpaid_cash_sale_balance', 'Unpaid cash sale balance', 423.8, formula: '=cash_purchase_price - less_total_credits'

if (remarks = ST[:remarks])
  field 1, 'remarks', 'Remarks', 341.3, remarks[0], 251.1, remarks[1], group: 'remarks'
end

# Optional equipment, accessories and installation services: 15 rows here,
# filled from every deal line except the home (base price) and fees (government
# fees). Rows 16 and on print on Sheet 1A, whose total comes back on the row
# beside the "continuation sheet" box. The balance carried is every row.
OPTION_ROWS_P1 = [352.3, 364.2, 376.0, 387.9, 400.0, 412.2, 424.3, 436.1, 448.3,
                  460.3, 472.1, 483.6, 495.7, 507.9, 520.0].freeze
OPTION_ROWS_P1.each_with_index { |y, i| option_row(1, i, y, 10.6, 20.9, 256.1, 285.7, 53.1) }
checkbox 1, 'continuation_sheet', 'There is a continuation sheet 1A', 22.7, 532.8, group: 'optional_equipment',
         merge_from: 'deal.line_items_options_continued'
field 1, 'continued_from_1a', 'Total from continuation sheet 1A', 285.6, 531.5, 53.1, 10.9,
      type: 'currency', group: 'optional_equipment', formula: '=continuation_total'
merge 1, 'deal.tax_mark_key', 'Key for the * on non-taxable lines', 21.0, 543.3, 100.0, 10.9
field 1, 'balance_carried', 'Balance carried to optional equipment', 285.1, 543.3, 53.1, 10.9,
      type: 'currency', group: 'optional_equipment', formula: '=sum(deal.line_items_options.line_total)'

# Financing
field 1, 'financing_deadline', 'Financing deadline, if financed', 163.8, 555.4, 74.0, 10, type: 'date', group: 'pricing'
field 1, 'financing_terms_1', 'Agreed financing terms', 383.2, 555.4, 204.3, 10, group: 'pricing'
field 1, 'financing_terms_2', 'Agreed financing terms (line 2)', 22.0, 566.1, 365.0, 9, group: 'pricing'

# Trade-in
field 1, 'trade_description', 'Trade-in description', 22.6, 586.2, 202.3, 10, group: 'trade_in'
field 1, 'trade_manufacturer', 'Trade-in manufacturer', 226.6, 586.2, 157.3, 10, group: 'trade_in'
field 1, 'trade_model', 'Trade-in model', 386.0, 586.2, 171.9, 10, group: 'trade_in'
field 1, 'trade_year', 'Trade-in year', 560.1, 586.2, 31.8, 10, group: 'trade_in'
field 1, 'trade_color', 'Trade-in color', 22.6, 603.5, 93.5, 10, group: 'trade_in'
field 1, 'trade_bedrooms', 'Trade-in bedrooms', 118.6, 603.5, 60.1, 10, group: 'trade_in'
field 1, 'trade_size_l', 'Trade-in size L', 181.6, 603.5, 27.2, 10, group: 'trade_in'
field 1, 'trade_size_w', 'Trade-in size W', 211.7, 603.5, 26.4, 10, group: 'trade_in'
field 1, 'trade_title_no', 'Trade-in title #', 240.1, 603.5, 177.4, 10, group: 'trade_in'
field 1, 'trade_serial_no', 'Trade-in serial #', 419.9, 603.5, 172.0, 10, group: 'trade_in'
field 1, 'trade_amount_owing', 'Amount owing on trade', 49.4, 617.2, 52.1, 10.9, type: 'currency', group: 'trade_in', merge_from: 'deal.trade_payoff'
field 1, 'trade_owed_to', 'Trade debt owed to whom', 126.7, 618.5, 157.5, 10, group: 'trade_in'
checkbox 1, 'trade_debt_paid_by_dealer', 'Trade debt paid by Dealer', 497.4, 617.5, group: 'trade_in'
checkbox 1, 'trade_debt_paid_by_buyer', 'Trade debt paid by Buyer', 548.7, 617.5, group: 'trade_in'

# Attachments and documents (checked ones become part of the agreement)
checkbox 1, 'attach_sheet_1a', 'Attachment: Continuation Sheet 1A', (state == 'ME' ? 148.7 : 164.5), 666.3,
         group: 'remarks', merge_from: 'deal.line_items_options_continued'
if state == 'ME'
  checkbox 1, 'doc_me_new_home_warranty', 'Received: Maine New Home Warranty', 270.8, 666.0, group: 'remarks'
  checkbox 1, 'doc_me_installation_warranty', 'Received: Maine Installation Warranty Disclosure', 406.5, 666.0, group: 'remarks'
  checkbox 1, 'doc_hud_presale_installation', 'Received: HUD pre-sale installation disclosure', 148.9, 681.7, group: 'remarks'
  checkbox 1, 'doc_hud_dispute_resolution', 'Received: HUD Retailer dispute-resolution', 328.6, 681.7, group: 'remarks'
else
  checkbox 1, 'attach_other', 'Attachment: other incorporated attachment', 281.0, 666.5, group: 'remarks'
  field 1, 'attach_other_title', 'Other attachment, title and date', 140.1, 679.7, 442.9, 10, group: 'remarks'
  field 1, 'other_documents_delivered', 'Other documents delivered to Buyer', 230.4, 695.0, 351.1, 10, group: 'remarks'
end

# Signatures: dealer name on the dealer line, the approving officer signs below.
merge 1, 'company.name', 'Dealer name (signature line)', 24.6, 716.4, 250.2, 14
signer 1, BUYER_1, 356, 716, 205, 15, 'Buyer 1 signature'
signer 1, BUYER_2, 356, 749, 205, 15, 'Buyer 2 signature'
signer 1, DEALER, 77, 750, 205, 15, 'Dealer approval signature'

# ── Page 2: Additional Terms and Conditions ───────────────────────────────
field 2, 'buyer_names', 'Buyer(s)', 214.5, 14.1, 323.6, group: 'buyer', merge_from: 'deal.buyer_names'
sig_line = { 'MS' => 730, 'NH' => 742, 'ME' => 736 }.fetch(state)
signer 2, BUYER_1, 340, sig_line, 117, 15, 'Buyer 1 signature (terms)'
signer 2, BUYER_2, 467, sig_line, 117, 15, 'Buyer 2 signature (terms)'

# ── Page 3: Continuation Sheet 1A ─────────────────────────────────────────
dealer_header 3, -3.6
buyer_and_home 3, -3.6
OPTION_ROWS_P3 = [222.9, 242.0, 259.4, 278.0, 296.6, 313.7, 332.5, 350.0, 367.9,
                  386.2, 404.5, 422.0, 440.6, 458.2, 475.9, 494.6, 511.9, 529.7].freeze
OPTION_ROWS_P3.each_with_index { |y, i| option_row(3, PAGE1_OPTION_ROWS + i, y, 13.4, 21.7, 488.8, 524.9, 67.4) }
field 3, 'continuation_total', 'Balance transferred to page 1', 524.9, 548.8, 67.4, 13.4,
      type: 'currency', group: 'optional_equipment', formula: "=sum_from(deal.line_items_options.line_total, #{PAGE1_OPTION_ROWS})"
field 3, 'remarks_1a', 'Remarks (Sheet 1A)', 63.0, 564.2, 526.7, 46, group: 'remarks'
merge 3, 'company.name', 'Dealer name (signature line, 1A)', 24.6, 696.7, 251.7, 14
signer 3, BUYER_1, 356, 699, 205, 15, 'Buyer 1 signature (1A)'
signer 3, BUYER_2, 356, 732, 205, 15, 'Buyer 2 signature (1A)'
signer 3, DEALER, 77, 733, 205, 15, 'Dealer approval signature (1A)'

# ── Build ─────────────────────────────────────────────────────────────────
pages = @placements.group_by { |p| p['page'] + 1 }.transform_values(&:size).sort.map { |pg, n| "p#{pg}:#{n}" }.join(' ')
per_signer = @placements.select { |p| p['isSignerField'] }.group_by { |p| p['signerIndex'] }.transform_values(&:size)
existing = AgreementTemplate.find_by(form_number: FORM_NUMBER, is_platform_template: true, is_deleted: false)

engine = FormulaEngine.new
keys = @definitions.keys
bad = @definitions.values.select { |d| d['formula'] }.map { |d| [d['key'], engine.validate_formula(d['formula'], keys)] }.reject { |_, v| v[:valid] }
abort "Formula errors: #{bad.map { |k, v| "#{k}: #{v[:error]}" }.join('; ')}" if bad.any?

puts apply ? 'APPLYING' : 'PREVIEW: nothing will be changed (add --apply to create it)'
puts "Storage owner: #{company.name} (id #{company.id}, #{company.account_number})"
puts "#{existing ? "Rebuild platform template ##{existing.id}" : 'Create platform template'} \"#{NAME}\" (#{FORM_NUMBER}, state #{state}): " \
     "#{@placements.size} fields, #{@definitions.size} fillable, 3 pages"
puts "  by page: #{pages}"
puts '  signer fields: ' + DEFAULT_SIGNERS.map { |s| "#{s[:label]} #{per_signer[s[:order_index]].to_i}" }.join(', ')
# --dump <file> writes the placements as JSON, to draw them over the PDF and check by eye.
File.write(ARGV[ARGV.index('--dump') + 1], JSON.pretty_generate(@placements)) if ARGV.include?('--dump')
exit unless apply

key = "agreements/#{company.id}/documents/#{ST[:pdf]}"
document = PrivateFiles.put(File.binread(PDF_PATH), key: key, content_type: 'application/pdf')

template = existing || AgreementTemplate.new(company_id: company.id, form_number: FORM_NUMBER)
template.assign_attributes(
  name: NAME,
  description: "#{ST[:name]} Form 500 plain language purchase agreement (Jenkins EV500#{state}, Rev 11/26): unit, " \
               'payment method, insulation disclosure, price column, optional equipment with Continuation Sheet 1A, ' \
               'financing terms, trade-in and attachments, plus additional terms. Buyer, home and prices fill from ' \
               'the deal; sub-total, cash price, credits and unpaid balance calculate.',
  template_type: 'upload',
  status: 'active',
  form_type: 'purchase_agreement',
  state_code: state,
  page_count: 3,
  document_url: document,
  document_urls: [],
  custom_field_definitions: @definitions.values,
  merge_field_placements: @placements,
  field_placements: [],
  default_signers: DEFAULT_SIGNERS.map(&:stringify_keys),
  is_platform_template: true,
  is_system_template: true,
  is_deleted: false
)
template.save!
puts "Saved platform template ##{template.id} (status #{template.status}). PDF at #{document}"
