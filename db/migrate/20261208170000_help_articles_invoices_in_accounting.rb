# frozen_string_literal: true

# Help text for 2026-12-08 (Tom asked): invoices moved to Accounting, the
# Finance & Agreements section is named for what it holds, and credit
# applications got a menu item, a Type filter and a portal page.
#
# The edits are in db/guide/article_edits_2026_12_08.yml. Each is an exact
# replacement on the live article and is skipped when the old text is gone,
# so it is safe to run again and safe where an article was edited since.
# Production copies article edits from staging, so it may arrive there
# first; this run then finds nothing to change.
#
# Also points the invoice screenshot recipes at their new page.
class HelpArticlesInvoicesInAccounting < ActiveRecord::Migration[8.0]
  EDITS = Rails.root.join('db/guide/article_edits_2026_12_08.yml')

  def up
    YAML.safe_load_file(EDITS).each do |e|
      article = Knowledge::Article.find_by(slug: e['slug'])
      next unless article

      old_text = e['live_old'] || e['old']
      next unless article.content.to_s.include?(old_text)

      article.update_columns(content: article.content.sub(old_text, e['live_new'] || e['new']), updated_at: Time.current)
      say "#{e['slug']}: updated"
    end

    Knowledge::Screenshot.where("route LIKE '/finance/invoices%'").find_each do |shot|
      shot.update_columns(route: shot.route.sub('/finance/invoices', '/accounting/invoices'), updated_at: Time.current)
    end
  end

  def down; end
end
