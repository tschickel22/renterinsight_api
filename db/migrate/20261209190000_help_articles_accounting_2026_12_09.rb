# frozen_string_literal: true

# Help text for the accounting changes of 2026-12-09 (Tom asked): a bill paid
# by a queued check is paid when the check prints and a card payment credits
# the card, recurring templates with Auto-post on post each morning, Apply to
# invoice and Undo on cash receipts, who can pay commissions and approve deals
# for the books, commission plans are company-wide, voided entries and year
# close, and no online invoice payments for now.
#
# The edits are in db/guide/article_edits_2026_12_09.yml. Each is an exact
# replacement on the live article and is skipped when the old text is gone,
# so it is safe to run again and safe where an article was edited since.
# Production copies article edits from staging, so it may arrive there
# first; this run then finds nothing to change.
class HelpArticlesAccounting20261209 < ActiveRecord::Migration[8.0]
  EDITS = Rails.root.join('db/guide/article_edits_2026_12_09.yml')

  def up
    YAML.safe_load_file(EDITS).each do |e|
      article = Knowledge::Article.find_by(slug: e['slug'])
      next unless article

      old_text = e['live_old'] || e['old']
      next unless article.content.to_s.include?(old_text)

      article.update_columns(content: article.content.sub(old_text) { e['live_new'] || e['new'] }, updated_at: Time.current)
      say "#{e['slug']}: updated"
    end
  end

  def down; end
end
