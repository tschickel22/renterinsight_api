# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Catalog::ClaytonPlantSites do
  let(:home_page) do
    <<~HTML
      <html><head><title>Independence Archives - Clayton Lewistown</title></head><body>
      <a href="https://claytonbuiltlewistown.com/model-lines/gem/">Gem Series</a>
      <a href="https://claytonbuiltlewistown.com/model-lines/independence/"><span>Independence Series</span></a>
      <a href="https://claytonbuiltlewistown.com/model-lines/gem/">Gem Series</a>
      <a href="https://example.com/model-lines/other/">Not this plant</a>
      </body></html>
    HTML
  end

  it 'finds a plant by its town and lists its model lines' do
    asked = nil
    found = described_class.lookup('Lewistown', fetcher: ->(url) { asked = url; home_page })

    expect(asked).to eq('https://claytonbuiltlewistown.com/')
    expect(found['plant']).to eq('Clayton Lewistown')
    expect(found['lines'].map { |l| [l['name'], l['url']] }).to eq([
      ['Gem Series', 'https://claytonbuiltlewistown.com/model-lines/gem/'],
      ['Independence Series', 'https://claytonbuiltlewistown.com/model-lines/independence/']
    ])
  end

  it 'accepts the site address too' do
    expect(described_class.host_for('https://www.claytonbuiltlewistown.com/homes/')).to eq('claytonbuiltlewistown.com')
  end

  it 'never fetches anything but a Clayton plant site' do
    expect { described_class.lookup('http://169.254.169.254/latest', fetcher: ->(_) { raise 'fetched' }) }
      .to raise_error(described_class::NotFound, /Only Clayton plant sites/)
  end
end
