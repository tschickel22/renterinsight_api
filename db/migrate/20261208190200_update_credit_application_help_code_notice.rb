# frozen_string_literal: true

# The credit application article (2026-12-08, fifth pass): the rep is told whenever a code cannot be texted, not only for website buyers. Earlier: New Application on
# the Agreements page and on contacts, the lead page link, a finished
# application converting the lead, and Send again when the code cannot be
# texted. Also puts the Finish later paragraph back under the desk section.
#
# Guide::ArticleLoader inserts only, so this replaces the slug's text from
# db/guide/how_it_works_finance_management.yml on purpose. Production copies
# article edits from staging.
class UpdateCreditApplicationHelpCodeNotice < ActiveRecord::Migration[8.0]
  SLUG = 'how-it-works-client-applications'

  def up
    data = YAML.safe_load_file(Rails.root.join('db/guide/how_it_works_finance_management.yml'))
    a = data['articles'].find { |x| x['slug'] == SLUG }
    n = Knowledge::Article.where(slug: SLUG).update_all(title: a['title'], excerpt: a['excerpt'], content: a['content'], updated_at: Time.current)
    say "#{SLUG}: #{n.positive? ? 'updated' : 'not there'}"
  end

  def down; end
end
