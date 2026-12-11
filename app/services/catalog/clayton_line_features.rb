# frozen_string_literal: true

module Catalog
  # Standard features a Clayton plant publishes once for a whole line, in a
  # brochure rather than on each model page (Lewistown's Independence series,
  # 2026-12-11: the model pages list no features at all). Each line is a spec
  # file in db/catalog_specs/clayton_line_features, transcribed from the
  # brochure and checked by eye, keyed by the SKU's plant and line prefix
  # ("56IND" = plant 56 Lewistown, line IND). The Clayton feed adds its
  # sections to every model of that line.
  #
  # A brochure is read by hand, not on every run: its three-column layout does
  # not survive text extraction, and a plant updates it a few times a year.
  # When a new brochure comes out, update the file.
  module ClaytonLineFeatures
    DIR = Rails.root.join('db/catalog_specs/clayton_line_features')

    module_function

    def for_sku(sku)
      sku = sku.to_s.upcase
      all.find { |spec| sku.start_with?(spec['sku_prefix'].to_s.upcase) }
    end

    def all
      @all ||= Dir[DIR.join('*.json')].sort.map { |f| JSON.parse(File.read(f)) }
    end

    def reload! = @all = nil
  end
end
