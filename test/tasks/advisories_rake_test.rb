require 'test_helper'
require 'rake'

class AdvisoriesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('advisories:sync_fast')
    @task = Rake::Task['advisories:sync_fast']
    @lock = ScheduledTaskLock.new(@task.name)
  end

  test 'a second sync skips the feed and leaves the first lease intact' do
    @lock.synchronize do
      output, = capture_io { @task.execute }
      assert_match /Skipping advisories:sync_fast/, output
      assert_not_requested :get, /.*/
      assert @lock.renew
    end
  end

  test 'an archive import does not block the advisory sync' do
    request = stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return(body: '[]')
    ScheduledTaskLock.new('gharchive:import_24_hours').synchronize do |archive|
      @task.execute
      assert_requested request, times: 1
      assert archive.renew
      assert_not REDIS.exists?(@lock.key)
    end
  end

  test 'a lost lease prevents writes after a slow request' do
    stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return do
      REDIS.set(@lock.key, 'replacement', ex: 60)
      { body: [{ uuid: 'unprocessed' }].to_json }
    end
    assert_raises(RuntimeError) { @task.execute }
    assert_not Advisory.exists?(uuid: 'unprocessed')
    assert_equal 'replacement', REDIS.get(@lock.key)
  ensure
    REDIS.del(@lock.key)
  end
end
