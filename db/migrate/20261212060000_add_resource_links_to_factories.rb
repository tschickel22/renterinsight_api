# frozen_string_literal: true

# Where a factory keeps its sales material: Champion's Box folder for each
# plant (brochures, standard feature flyers, order forms, tours, photos), so
# the next dealer with homes from that plant starts from it. A list of
# { "label", "url" }.
class AddResourceLinksToFactories < ActiveRecord::Migration[8.0]
  def change
    add_column :factories, :resource_links, :jsonb, null: false, default: []
  end
end
