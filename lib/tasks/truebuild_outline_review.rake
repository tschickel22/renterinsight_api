# frozen_string_literal: true

# Turned down outlines reviewed in a Claude Code session (Truebuild::Trueview::OutlineReview).
# Lists and verdicts pass through platform settings, read and written by the session.
namespace :truebuild do
  namespace :outline_review do
    desc 'List outlines waiting on review into the outline_review:pending setting'
    task :pending, [:limit] => :environment do |_, args|
      list = Truebuild::Trueview::OutlineReview.pending(limit: (args[:limit] || 100).to_i)
      Setting.set('platform', nil, 'outline_review:pending', list)
      puts "OUTLINE_REVIEW pending=#{list.size}"
    end

    desc 'Apply the verdicts in the outline_review:verdicts setting ({ mask id => { action, cuts, note, by } })'
    task apply: :environment do
      verdicts = Setting.get('platform', nil, 'outline_review:verdicts', {})
      done = verdicts.to_h do |id, verdict|
        mask = TruebuildSurfaceMask.find_by(id: id)
        [id, mask ? Truebuild::Trueview::OutlineReview.apply!(mask, verdict) : 'not found']
      rescue StandardError => e
        [id, "failed: #{e.message.first(200)}"]
      end
      Setting.set('platform', nil, 'outline_review:applied', done)
      Setting.where(scope_type: 'platform', scope_id: nil, key: 'outline_review:verdicts').delete_all
      puts "OUTLINE_REVIEW applied=#{done.size}"
    end
  end
end
