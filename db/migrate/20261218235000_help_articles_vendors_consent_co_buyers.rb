# frozen_string_literal: true

# Help text for the 2026-12-18 changes (several vendors, consent, co-buyers,
# videos). The edits are in db/guide/article_edits_2026_12_18_vendors_consent_co_buyers.yml.
#
# Production showed a section twice in three articles: the source file already
# had it when the article was loaded, and the edit that adds it ran afterwards,
# because it only looked for the old text (which stays, above the added part).
# So an edit here is also skipped when its new text is there, and the repeats go.
class HelpArticlesVendorsConsentCoBuyers < ActiveRecord::Migration[8.0]
  EDITS = Rails.root.join('db/guide/article_edits_2026_12_18_vendors_consent_co_buyers.yml')
  REPEATED = {
    'lead-conversion' => '### Adding a lead to an account that already exists',
    'managing-contacts' => '### Adding an account for a contact',
    'how-it-works-contacts' => '## A contact with no account'
  }.freeze

  def up
    REPEATED.each { |slug, heading| change(slug) { |text| drop_repeat(text, heading) } }
    YAML.safe_load_file(EDITS).each do |e|
      change(e['slug']) { |text| text.include?(e['new']) ? text : text.sub(e['old']) { e['new'] } }
    end
  end

  def down; end

  private

  def change(slug)
    article = Knowledge::Article.find_by(slug: slug)
    return unless article

    text = yield(article.content.to_s)
    return if text == article.content

    article.update_columns(content: text, updated_at: Time.current)
    say "#{slug}: updated"
  end

  # Takes out the second copy only when it is word for word the first one.
  def drop_repeat(text, heading)
    first = text.index("#{heading}\n")
    second = first && text.index("#{heading}\n", first + 1)
    return text unless second

    section = text[first...second]
    text[second, section.length] == section ? text[0...second] + text[(second + section.length)..] : text
  end
end
