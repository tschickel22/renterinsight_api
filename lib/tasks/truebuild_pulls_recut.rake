# frozen_string_literal: true

namespace :truebuild do
  desc 'Cut cabinet pull and knob layers to the pulls alone, from the drawings already made (free)'
  task pulls_recut: :environment do
    puts Truebuild::Trueview::PullsRecut.call.inspect
  end
end
