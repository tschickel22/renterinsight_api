# frozen_string_literal: true

# Bringing over the year's QuickBooks transactions (E123, 2026-12-08): adds
# its article and refreshes the overview and step-by-step articles that link
# to it, where nobody has edited them in Knowledge admin.
class LoadQuickbooksYearHistoryHelp < ActiveRecord::Migration[8.0]
  SLUGS = %w[quickbooks-switch-overview quickbooks-switch-steps].freeze

  def up
    file = Rails.root.join('db/guide/quickbooks_switch_articles.yml')
    result = Guide::ArticleLoader.load!(file)
    say "Help articles: #{result.created.size} added"

    articles = Array(YAML.safe_load_file(file)['articles']).index_by { |a| a['slug'] }
    SLUGS.each do |slug|
      article = Knowledge::Article.find_by(slug: slug)
      next say("#{slug}: not loaded") unless article
      next say("#{slug}: edited in Knowledge admin, left alone") if (article.updated_at - article.created_at).abs > 1

      a = articles.fetch(slug)
      now = Time.current
      article.update_columns(content: a['content'], excerpt: a['excerpt'], title: a['title'], updated_at: now, created_at: now)
      say "#{slug}: updated"
    end
  end

  def down
    # Articles are content; leave them.
  end
end
