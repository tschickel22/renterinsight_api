# frozen_string_literal: true

# A Claude Code session checking a factory run's drawings (Truebuild::Trueview::SessionChecks).
# Lists and verdicts pass through platform settings, read and written by the session.
namespace :truebuild do
  namespace :session_checks do
    # One run at a time, under its own setting, so two sessions checking two
    # runs never see or overwrite each other's list.
    desc "List one run's drawings waiting on a session check into the session_checks:pending:RUN setting"
    task :pending, %i[run_id limit] => :environment do |_, args|
      run = TruebuildFactoryRun.find(args[:run_id].presence || abort('Say which run: truebuild:session_checks:pending[RUN,LIMIT]'))
      list = Truebuild::Trueview::SessionChecks.pending(run, limit: (args[:limit] || 200).to_i)
      Setting.set('platform', nil, "session_checks:pending:#{run.id}", list)
      puts "SESSION_CHECKS run=#{run.id} pending=#{list.size} waiting=#{Truebuild::Trueview::SessionChecks.waiting(run).count}"
    end

    # Verdicts passed in the command itself (deflated JSON, Base64), for a
    # Render one-off job: its start command has no spaces and no shell, and
    # the session reaches production's database read-only (bin/trueview_checks).
    desc 'Apply verdicts given as Base64 of deflated JSON ({ run => id, id => { score, note } })'
    task :apply_packed, %i[packed] => :environment do |_, args|
      verdicts = JSON.parse(Zlib::Inflate.inflate(Base64.decode64(args[:packed].to_s)).force_encoding('UTF-8'))
      tally = Truebuild::Trueview::SessionChecks.apply_all!(verdicts)
      puts "SESSION_CHECKS #{tally.to_json}"
    end

    desc 'Apply the verdicts in the session_checks:verdicts setting ({ run => id, id => { score, note } })'
    task apply: :environment do
      verdicts = Setting.get('platform', nil, 'session_checks:verdicts', {})
      tally = Truebuild::Trueview::SessionChecks.apply_all!(verdicts)
      Setting.where(scope_type: 'platform', scope_id: nil, key: 'session_checks:verdicts').delete_all
      puts "SESSION_CHECKS #{tally.to_json}"
    end
  end
end
