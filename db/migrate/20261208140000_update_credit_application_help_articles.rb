# frozen_string_literal: true

# Tom asked for the two credit application articles to be brought up to date
# (2026-12-08): website tile, New Application on deals and accounts, step by
# step with needed questions, the co-applicant as second signer, retention.
#
# Guide::ArticleLoader inserts only, so this replaces the text of these two
# slugs from db/guide/how_it_works_finance_management.yml on purpose. A
# database without them gets them from the loader as usual.
class UpdateCreditApplicationHelpArticles < ActiveRecord::Migration[8.0]
  SLUGS = %w[how-it-works-client-applications how-it-works-agreements].freeze

  def up
    data = YAML.safe_load_file(Rails.root.join('db/guide/how_it_works_finance_management.yml'))
    data['articles'].select { |a| SLUGS.include?(a['slug']) }.each do |a|
      n = Knowledge::Article.where(slug: a['slug']).update_all(title: a['title'], excerpt: a['excerpt'],
                                                               content: a['content'], updated_at: Time.current)
      say "#{a['slug']}: #{n.positive? ? 'updated' : 'not there'}"
    end
  end

  def down
    # Articles are content; leave them.
  end
end
