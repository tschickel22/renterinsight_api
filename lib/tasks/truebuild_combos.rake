# frozen_string_literal: true

namespace :truebuild do
  desc 'Draw each cabinet color with each pull where a photo has both (paid). Args: variant ids joined by spaces, or all; a limit'
  task :combos, %i[variants limit] => :environment do |_, args|
    ids = args[:variants].to_s == 'all' ? nil : args[:variants].to_s.split.map(&:to_i)
    abort 'Name the variant ids, or all' if ids&.empty?

    todo = Truebuild::Trueview::Combos.missing(ids)
    puts "#{todo.size} to draw: #{todo.map { |c| "#{c[:room]} #{c[:cabinets]['value']} + #{c[:pulls]['value']}" }.first(20).join('; ')}"
    puts "queued #{Truebuild::Trueview::Combos.queue!(ids, limit: args[:limit].presence&.to_i)}"
  end
end
