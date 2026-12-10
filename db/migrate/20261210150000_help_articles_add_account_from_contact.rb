# frozen_string_literal: true

# Help text for Add Account on a contact (2026-12-10). The edits are in
# db/guide/article_edits_2026_12_10_add_account_from_contact.yml. Each is an
# exact replacement on the live article and is skipped when the old text is
# gone, so it is safe to run again and safe where the article was edited since.
class HelpArticlesAddAccountFromContact < ActiveRecord::Migration[8.0]
  EDITS = Rails.root.join('db/guide/article_edits_2026_12_10_add_account_from_contact.yml')

  def up
    YAML.safe_load_file(EDITS).each do |e|
      article = Knowledge::Article.find_by(slug: e['slug'])
      next unless article
      next unless article.content.to_s.include?(e['old'])

      article.update_columns(content: article.content.sub(e['old']) { e['new'] }, updated_at: Time.current)
      say "#{e['slug']}: updated"
    end
  end

  def down; end
end
