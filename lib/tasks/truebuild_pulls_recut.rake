# frozen_string_literal: true

namespace :truebuild do
  desc 'Cut cabinet pull and knob layers to the whole cabinets outline again, from the drawings already made (free)'
  task :pulls_recut, [:again] => :environment do |_, args|
    puts Truebuild::Trueview::PullsRecut.call(again: args[:again] == 'again').inspect
  end
end
