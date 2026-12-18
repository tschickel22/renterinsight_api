# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('db/migrate/20261218235000_help_articles_vendors_consent_co_buyers')

RSpec.describe HelpArticlesVendorsConsentCoBuyers do
  let(:section) { "### Adding an account for a contact\nClick **Add Account**.\n\n" }
  let!(:article) do
    Knowledge::Article.find_or_initialize_by(slug: 'managing-contacts').tap do |a|
      a.update!(title: 'Managing Contacts', is_published: true, content: "Intro\n\n#{section}#{section}### On a deal\nRoles.\n")
    end
  end
  let(:run) { -> { described_class.new.tap { |m| m.verbose = false }.up } }

  it 'removes the repeated section, adds the new one once, and changes nothing when run again' do
    run.call
    text = article.reload.content
    expect(text.scan('### Adding an account for a contact').size).to eq(1)
    expect(text.scan('### Adding a contact to an account you already have').size).to eq(1)
    expect(text).to end_with("### On a deal\nRoles.\n")

    expect { run.call }.not_to(change { article.reload.content })
  end

  it 'has edits that all name real text in the source articles' do
    sources = Dir[Rails.root.join('db/guide/*_articles.yml'), Rails.root.join('db/guide/how_it_works_*.yml')]
              .flat_map { |f| YAML.safe_load_file(f)['articles'] || [] }.to_h { |a| [a['slug'], a['content'].to_s] }
    YAML.safe_load_file(described_class::EDITS).each do |e|
      next unless sources.key?(e['slug'])

      expect(sources[e['slug']]).to include(e['new']), "#{e['slug']}: the source file lacks this edit"
    end
  end
end
