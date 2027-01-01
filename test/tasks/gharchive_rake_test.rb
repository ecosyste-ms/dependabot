require 'test_helper'
require 'rake'

class GharchiveRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('gharchive:import_24_hours')
    @task = Rake::Task['gharchive:import_24_hours']
  end

  test 'a concurrent invocation skips both feeds without releasing the running import' do
    original = ENV['OPENDIGGER_ENABLED']
    ENV['OPENDIGGER_ENABLED'] = 'true'
    ScheduledTaskLock.new('gharchive:import_24_hours').synchronize do |owner|
      output, = capture_io { @task.execute }
      assert_match /Skipping/, output
      assert_not_requested :get, /.*/
      assert owner.renew
    end
  ensure
    ENV['OPENDIGGER_ENABLED'] = original
  end

  test 'an expired owner stops before the next hour and leaves the new lock intact' do
    key = ScheduledTaskLock.new('gharchive:import_24_hours').key
    request = stub_request(:get, %r{http://data\.gharchive\.org/}).to_return do
      REDIS.set(key, 'new-owner', ex: 60)
      { body: Zlib.gzip("{}\n") }
    end

    error = assert_raises(RuntimeError) { capture_io { @task.execute } }
    assert_match /Lost gharchive/, error.message
    assert_requested request, times: 1
    assert_equal 'new-owner', REDIS.get(key)
  ensure
    REDIS.del(key) if key
  end

  test 'an interrupted task releases its lock' do
    Import.expects(:import_range).raises('interrupted')
    assert_raises(RuntimeError) { capture_io { @task.execute } }
    assert_not REDIS.exists?(ScheduledTaskLock.new('gharchive:import_24_hours').key)
  end

  test 'the hourly task gates OpenDigger downloads and retries independently of GH Archive' do
    original = ENV['OPENDIGGER_ENABLED']
    task = @task
    travel_to Time.utc(2026, 12, 30, 7) do
      archive = Zlib.gzip("{}\n")
      stub_request(:get, %r{http://data\.gharchive\.org/}).to_return(body: archive)
      url = 'https://gharchive.open-digger.net/2026-12-30-5.json.gz'
      stub_request(:get, url).to_return({ body: archive[0...-4] }, { body: archive })

      ENV['OPENDIGGER_ENABLED'] = 'true'
      task.reenable
      capture_io { task.invoke }
      assert_equal 25, Import.where(success: true).count
      failed = Import.where(success: false).sole
      assert_equal url, failed.url

      ENV['OPENDIGGER_ENABLED'] = 'false'
      task.reenable
      capture_io { task.invoke }
      assert_requested :get, url, times: 1

      ENV['OPENDIGGER_ENABLED'] = 'true'
      task.reenable
      capture_io { task.invoke }
      assert failed.reload.success?
      assert_requested :get, url, times: 2
    end
  ensure
    ENV['OPENDIGGER_ENABLED'] = original
  end
end
