# frozen_string_literal: true

namespace :truebuild do
  desc 'Cut cabinet pull and knob layers to the pulls alone, from the drawings already made (free)'
  task :pulls_recut, [:again] => :environment do |_, args|
    puts Truebuild::Trueview::PullsRecut.call(again: args[:again] == 'again').inspect
    Truebuild::Trueview::PullHoles.sweep
    puts 'pull holes done'
  end
end
