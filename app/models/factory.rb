# frozen_string_literal: true

class Factory < ApplicationRecord
  belongs_to :manufacturer
  has_many :parts
  has_many :catalog_plans, dependent: :nullify
  has_many :catalog_price_books, dependent: :restrict_with_error
  # Dealers a platform admin gave this factory for TrueBuild (backlog E64).
  has_many :dealer_factories, dependent: :destroy
  belongs_to :truebuild_released_by, class_name: 'User', optional: true

  validates :name, :code, presence: true
  validates :code, uniqueness: { scope: :manufacturer_id }
  validate :resource_links_are_links

  before_validation :tidy_resource_links

  scope :active, -> { where(is_active: true) }
  scope :by_name, -> { order(:name) }
  scope :truebuild_released, -> { where.not(truebuild_released_at: nil) }

  def truebuild_released? = truebuild_released_at.present?

  # The brand buyers and dealers know the homes by, never the plant: "Topeka,
  # Dutch Housing" is Dutch Housing; a plant named for its town alone builds
  # under the manufacturer's own name.
  def brand
    name.to_s.include?(',') ? name.split(',', 2).last.strip : manufacturer&.name
  end

  # Where the factory keeps its sales material (a manufacturer's Box folder
  # for the plant, a brochure page): [{ 'label' =>, 'url' => }].
  MAX_RESOURCE_LINKS = 20

  private

  def tidy_resource_links
    self.resource_links = Array(resource_links).filter_map do |l|
      l = l.to_h.stringify_keys
      url = l['url'].to_s.strip
      next if url.blank?

      { 'label' => l['label'].to_s.strip.presence || url, 'url' => url }
    end
  end

  def resource_links_are_links
    errors.add(:resource_links, "can hold at most #{MAX_RESOURCE_LINKS} links") if resource_links.size > MAX_RESOURCE_LINKS
    bad = resource_links.reject { |l| l['url'].match?(%r{\Ahttps?://[^\s/]+\.[^\s]+\z}i) }
    errors.add(:resource_links, "need a web address starting with https:// (#{bad.first['url']})") if bad.any?
  end
end
