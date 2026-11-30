# frozen_string_literal: true

# The screens an article explains, like a video's "Screens it shows" (E120).
# Empty means the article's help module decides (Knowledge::ScreenHelp::MODULE_SCREENS).
class AddScreensToKnowledgeArticles < ActiveRecord::Migration[8.0]
  def change
    add_column :knowledge_articles, :screens, :jsonb, null: false, default: []
  end
end
