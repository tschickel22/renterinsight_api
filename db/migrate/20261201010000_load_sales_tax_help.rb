# frozen_string_literal: true

# Sales tax help (E119): adds "Sales tax settings" from db/guide/sales_tax_articles.yml
# (insert only, by slug; see Guide::ArticleLoader), and brings the loaded
# "How it works: sales tax" note up to date with county tax, Deliver to and the
# invoice's tax state. The note is rewritten only while it still has the text it
# was first loaded with, so an edit made in Knowledge admin is kept.
class LoadSalesTaxHelp < ActiveRecord::Migration[8.0]
  SLUG = 'how-it-works-sales-tax'
  OLD_LINE = 'Invoices use the tax set on the invoice, not these rates.'

  def up
    result = Guide::ArticleLoader.load!(Rails.root.join('db/guide/sales_tax_articles.yml'))
    say "sales_tax_articles: #{result.created.size} added, #{result.skipped.size} already there" \
        "#{result.missing_modules.any? ? ", modules missing: #{result.missing_modules.join(', ')}" : ''}"

    article = Knowledge::Article.find_by(slug: SLUG)
    return say("#{SLUG}: not loaded") unless article
    return say("#{SLUG}: edited by hand or already updated, left alone") unless article.content.to_s.include?(OLD_LINE)

    data = YAML.safe_load_file(Rails.root.join('db/guide/how_it_works_accounting.yml'))
    note = Array(data['articles']).find { |a| a['slug'] == SLUG }
    article.update_columns(content: note['content'], excerpt: note['excerpt'], updated_at: Time.current)
    say "#{SLUG}: updated"
  end

  def down
    # Articles are content; leave them.
  end
end
