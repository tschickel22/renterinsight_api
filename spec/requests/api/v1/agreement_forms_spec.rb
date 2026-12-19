# frozen_string_literal: true

require 'rails_helper'
require 'pdf/reader'

# Several forms in one agreement (Tom, 2026-12-18): printed, sent and signed as one.
RSpec.describe 'Forms picked together', type: :request do
  let(:company) { Company.create!(name: "Forms Co #{SecureRandom.hex(3)}") }
  let(:user) { User.create!(email: "rep-#{SecureRandom.hex(4)}@example.com", first_name: 'Rita', last_name: 'Rep', password: 'Pass1234!', company_id: company.id, role: 'company_admin') }
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' } }
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: 'pat@example.com') }
  let(:deal) { company.deals.create!(name: 'Smith home', contact_id: buyer.id, owner_id: user.id) }

  def body = JSON.parse(response.body)

  def pdf(*pages)
    doc = Prawn::Document.new(page_size: 'LETTER')
    pages.each_with_index { |text, i| doc.start_new_page if i.positive?; doc.text text }
    "data:application/pdf;base64,#{Base64.strict_encode64(doc.render)}"
  end

  def box(id, key, page: 0, y: 20, signer: nil, **more)
    { 'id' => id, 'page' => page, 'x' => 10, 'y' => y, 'width' => 50, 'height' => 3, 'fieldKey' => key, 'fieldLabel' => key,
      'fieldType' => signer ? 'signature' : 'text', 'isSignerField' => !signer.nil?, 'signerIndex' => signer }.compact.merge(more.stringify_keys)
  end

  def template(name, **attrs)
    company.agreement_templates.create!({ name: name, status: 'active', template_type: 'upload' }.merge(attrs))
  end

  def combine(*templates)
    post '/api/v1/agreement_forms/combine', headers: headers, params: { template_ids: templates.map(&:id) }.to_json
    body
  end

  let!(:purchase) do
    template('Purchase Agreement', form_type: 'purchase_agreement', document_url: pdf('PURCHASE ONE', 'PURCHASE TWO'),
                                   default_signers: [{ label: 'Buyer 1', role: 'signer' }, { label: 'Buyer 2', role: 'signer' }, { label: 'Dealer (Approved By)', role: 'signer' }],
                                   custom_field_definitions: [{ key: 'serial', label: 'Serial', type: 'text', page: 1 }, { key: 'fee', label: 'Doc fee', type: 'currency' },
                                                              { key: 'total', label: 'Total', type: 'formula', formula: '=fee + deal.amount' }],
                                   merge_field_placements: [box('a', 'custom.serial'), box('b', 'signer.signature', page: 1, signer: 0), box('c', 'signer.signature', page: 1, y: 40, signer: 2)])
  end
  let!(:disclosure) do
    template('Disclosure', form_type: 'disclosure', document_url: pdf('DISCLOSURE ONE'),
                           default_signers: [{ label: 'Dealer Representative', role: 'signer' }, { label: 'Buyer', role: 'signer' }],
                           custom_field_definitions: [{ key: 'serial', label: 'Serial', type: 'text', page: 1 }, { key: 'fee', label: 'Setup fee', type: 'currency' },
                                                      { key: 'total', label: 'Total', type: 'formula', formula: '=fee + deal.amount' }],
                           merge_field_placements: [box('a', 'custom.serial'), box('b', 'custom.fee', y: 30), box('c', 'signer.signature', y: 50, signer: 0), box('d', 'signer.signature', y: 60, signer: 1)])
  end

  before do
    allow(PrivateFiles).to receive(:put) { |data, **_| "data:application/pdf;base64,#{Base64.strict_encode64(data)}" }
  end

  it 'puts the pages in order and moves each box to its own page and signer' do
    result = combine(disclosure, purchase)

    expect(response).to have_http_status(:ok)
    expect(result['id']).to eq(purchase.id) # the purchase agreement decides Deal Sheet locking
    expect(result['template_ids']).to eq([disclosure.id, purchase.id])
    expect(result['default_signers'].map { |s| s['label'] }).to eq(['Buyer', 'Buyer 2', 'Dealer Representative'])
    boxes = result['merge_field_placements']
    expect(boxes.map { |b| b['id'] }.uniq.length).to eq(boxes.length)
    signatures = boxes.select { |b| b['isSignerField'] }.map { |b| [b['page'], b['signerIndex']] }
    expect(signatures).to eq([[0, 2], [0, 0], [2, 0], [2, 2]])

    data = Base64.decode64(result['document_url'].split(',').last)
    expect(PDF::Reader.new(StringIO.new(data)).pages.map(&:text)).to match([/DISCLOSURE ONE/, /PURCHASE ONE/, /PURCHASE TWO/])
  end

  it 'asks once for a box two forms share, and keeps different boxes with one key apart' do
    result = combine(purchase, disclosure)

    definitions = result['custom_field_definitions'].index_by { |d| d['key'] }
    expect(definitions.keys).to eq(%w[serial fee total fee_form2 total_form2])
    expect(definitions['fee_form2']['label']).to eq('Setup fee')
    expect(definitions['total_form2']['formula']).to eq('=fee_form2 + deal.amount')
    expect(result['merge_field_placements'].map { |b| b['fieldKey'] }).to eq(%w[custom.serial signer.signature signer.signature custom.serial custom.fee_form2 signer.signature signer.signature])
  end

  it 'takes one form as it is, with or without signature boxes' do
    result = combine(purchase)
    expect(result['document_url']).to eq(purchase.document_url)
    expect(result['merge_field_placements']).to eq(purchase.merge_field_placements)
    expect(result['default_signers'].map { |s| s['label'] }).to eq(['Buyer 1', 'Buyer 2', 'Dealer (Approved By)'])

    receipt = template('Receipt', document_url: pdf('RECEIPT'), merge_field_placements: [box('a', 'contact.full_name')])
    expect(combine(receipt)).to include('default_signers' => [], 'template_ids' => [receipt.id])
    expect(combine(template('Letter', template_type: 'editor', content: '<p>Hi</p>'))).to include('content' => '<p>Hi</p>')
  end

  it 'keeps two copies of one template whole' do
    copy = disclosure.dup.tap { |t| t.update!(name: 'Disclosure copy') }
    result = combine(disclosure, copy)
    expect(result['merge_field_placements'].length).to eq(8)
    expect(result['merge_field_placements'].map { |b| b['id'] }.uniq.length).to eq(8)
  end

  it 'prints one agreement with every form filled, without the first template drawn twice' do
    purchase.update!(field_placements: purchase.merge_field_placements)
    forms = combine(disclosure, purchase)
    post '/api/v1/agreements', headers: headers, params: { agreement: {
      title: forms['name'], content_type: 'pdf_upload', deal_id: deal.id, contact_id: buyer.id, agreement_template_id: forms['id'],
      document_url: forms['document_url'], document_urls: forms['document_urls'], merge_field_placements: forms['merge_field_placements'],
      custom_field_definitions: forms['custom_field_definitions'], custom_field_values: { serial: 'SN-778899' },
      signers: [{ name: 'Pat Smith', email: 'pat@example.com', role: 'signer', contact_id: buyer.id }],
      metadata: { template_ids: forms['template_ids'] }
    } }.to_json
    expect(response).to have_http_status(:created)
    agreement = company.agreements.find(body['id'])
    expect(agreement.field_placements).to eq([])
    expect(Agreements::DealSheetLock.purchase?(agreement)).to be(true)

    get "/api/v1/agreements/#{agreement.id}/print_copy", headers: headers
    pages = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text)
    expect(pages.map { |t| t.scan('SN-778899').length }).to eq([1, 1, 0])

    get "/api/v1/agreement_forms?deal_id=#{deal.id}", headers: headers
    expect(body['drafts']).to match([a_hash_including('id' => agreement.id, 'template_ids' => [disclosure.id, purchase.id])])
  end

  it 'clears the first template\'s copied boxes when forms are added to a saved draft' do
    agreement = company.agreements.create!(title: 'Draft', status: 'draft', prepared_by: user, content_type: 'pdf_upload', agreement_template: purchase,
                                           document_url: purchase.document_url, field_placements: purchase.merge_field_placements)
    patch "/api/v1/agreements/#{agreement.id}", headers: headers, params: { agreement: { title: 'Draft', metadata: { template_ids: [disclosure.id, purchase.id] } } }.to_json
    expect(response).to have_http_status(:ok)
    expect(agreement.reload.field_placements).to eq([])
  end

  it 'starts every form\'s own boxes from the deal\'s last agreement' do
    company.agreements.create!(title: 'Old', status: 'draft', prepared_by: user, deal: deal, agreement_template: disclosure, document_url: disclosure.document_url,
                               custom_field_values: { 'serial' => 'OLD-1' })
    get '/api/v1/agreement_merge_fields', headers: headers, params: { deal_id: deal.id, template_id: purchase.id, template_ids: "#{purchase.id},#{disclosure.id}" }
    expect(body['carry_forward']).to eq('serial' => 'OLD-1')
  end

  it 'never carries one form\'s fee into another form\'s fee' do
    company.agreements.create!(title: 'Old', status: 'draft', prepared_by: user, deal: deal, agreement_template: disclosure, document_url: disclosure.document_url,
                               custom_field_values: { 'fee' => '750' })
    ask = { deal_id: deal.id, template_id: purchase.id, template_ids: "#{purchase.id},#{disclosure.id}" }
    get '/api/v1/agreement_merge_fields', headers: headers, params: ask
    expect(body['carry_forward']).to eq('fee_form2' => '750')

    company.agreements.create!(title: 'Both', status: 'draft', prepared_by: user, deal: deal, agreement_template: purchase, document_url: purchase.document_url,
                               metadata: { template_ids: [purchase.id, disclosure.id] }, custom_field_values: { 'fee' => '100', 'fee_form2' => '800' })
    get '/api/v1/agreement_merge_fields', headers: headers, params: ask
    expect(body['carry_forward']).to eq('fee' => '100', 'fee_form2' => '800')
  end

  it 'lists who can sign for the dealership: this company, still working there' do
    gm = User.create!(email: "gm-#{SecureRandom.hex(4)}@example.com", first_name: 'Gail', last_name: 'Manager', title: 'GM', password: 'Pass1234!', company_id: company.id, role: 'company_admin', status: 'active')
    User.create!(email: "old-#{SecureRandom.hex(4)}@example.com", first_name: 'Old', last_name: 'Rep', password: 'Pass1234!', company_id: company.id, role: 'company_admin', status: 'inactive')
    User.create!(email: "them-#{SecureRandom.hex(4)}@example.com", first_name: 'Other', last_name: 'Dealer', password: 'Pass1234!', company_id: Company.create!(name: 'Elsewhere').id, role: 'company_admin', status: 'active')
    user.update!(status: 'active')
    get '/api/v1/agreement_forms/dealer_signers', headers: headers
    expect(body['items'].map { |u| u['name'] }).to eq(['Gail Manager', 'Rita Rep'])
    expect(body['items'].first).to eq('id' => gm.id, 'name' => 'Gail Manager', 'email' => gm.email, 'title' => 'GM')
  end

  it 'offers only blank forms, and says why others cannot be combined' do
    credit = template('Credit Application', sensitive: true, document_url: pdf('CREDIT'))
    text = template('Text addendum', template_type: 'editor', content: '<p>Hi</p>')
    template('Empty', document_url: nil)
    other = Company.create!(name: 'Other').agreement_templates.create!(name: 'Theirs', status: 'active', template_type: 'upload', document_url: pdf('X'))

    get '/api/v1/agreement_forms', headers: headers
    names = body['templates'].reject { |t| t['is_platform_template'] }.map { |t| t['name'] }
    expect(names).to eq(['Disclosure', 'Purchase Agreement', 'Text addendum'])

    expect(combine(purchase, credit)['error']).to include('Credit Application cannot be used here')
    expect(combine(purchase, text)['error']).to include('Text templates and PDF forms')
    expect(combine(purchase, other)['error']).to include('no longer available')
    expect(combine['error']).to eq('Choose at least one form')
  end

  it 'joins text templates with a page between them' do
    one = template('One', template_type: 'editor', content: '<p>One {{custom.fee}} fee</p>', custom_field_definitions: [{ key: 'fee', label: 'A', type: 'text' }])
    two = template('Two', template_type: 'editor', content: '<p>Two {{custom.fee}} fee</p>', custom_field_definitions: [{ key: 'fee', label: 'B', type: 'text' }])
    expect(combine(one, two)['content']).to match(%r{One \{\{custom\.fee\}\} fee</p><div style="page-break-before.*Two \{\{custom\.fee_form2\}\} fee})
  end
end
