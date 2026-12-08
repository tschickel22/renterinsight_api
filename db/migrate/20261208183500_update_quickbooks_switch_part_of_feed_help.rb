# frozen_string_literal: true

# An employee card that is part of the company card can keep its own bank
# feed (one bill, a feed per card: Easy Homesource, 2026-12-08), and a switch
# not yet posted can change between a trial and going live. Rewrites both
# articles from db/guide/quickbooks_switch_articles.yml where nobody has
# edited them in Knowledge admin (updated_at still equal to created_at).
class UpdateQuickbooksSwitchPartOfFeedHelp < ActiveRecord::Migration[8.0]
  SLUGS = %w[quickbooks-switch-steps quickbooks-trial-go-live].freeze

  def up
    data = YAML.safe_load_file(Rails.root.join('db/guide/quickbooks_switch_articles.yml'))
    articles = Array(data['articles']).index_by { |a| a['slug'] }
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
