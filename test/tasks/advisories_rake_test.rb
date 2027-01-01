require 'test_helper'
require 'rake'

class AdvisoriesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('advisories:sync_fast')
    @task = Rake::Task['advisories:sync_fast']
    @lock = ScheduledTaskLock.new(@task.name)
    REDIS.del(Advisory::SYNC_STATE_KEY)
  end

  teardown do
    REDIS.del(Advisory::SYNC_STATE_KEY)
  end

  test 'sync uses the previous start with overlap and refreshes unchanged scores daily' do
    start = Time.utc(2027, 1, 1, 10, 15)
    pages = []
    stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return do |request|
      params = request.uri.query_values
      pages << params
      rows = if params['page'] == '1' && !params.key?('updated_after')
        [{ uuid: 'CVE-2026-1234', epss_percentile: pages.length == 1 ? 0.1 : 0.9 }]
      else
        []
      end
      { body: rows.to_json }
    end
    [start, start + 1.hour, start + 1.day].each do |time|
      travel_to(time) { capture_io { @task.execute } }
    end
    assert_equal %w[1 2 1 1 2], pages.pluck('page')
    assert_equal [nil, nil, '2027-01-01T10:10:00Z', nil, nil], pages.pluck('updated_after')
    assert_equal 3, pages.pluck('sync_started_at').uniq.size
    assert_equal 0.9, Advisory.sole.epss_percentile
  end

  test 'a failed page leaves the last successful timestamp intact and retries the same window' do
    start = Time.utc(2027, 1, 1, 10, 15)
    pages = []
    stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return do |request|
      pages << request.uri.query_values
      case pages.size
      when 2, 4 then { body: [{ uuid: 'CVE-2026-1234' }].to_json }
      when 3 then { status: 503 }
      else { body: '[]' }
      end
    end
    travel_to(start) { @task.execute }
    travel_to(start + 1.hour) { assert_raises(RuntimeError) { capture_io { @task.execute } } }
    travel_to(start + 2.hours) { capture_io { @task.execute } }
    assert_equal %w[1 1 2 1 2], pages.pluck('page')
    assert_equal ['2027-01-01T10:10:00Z'], pages.drop(1).pluck('updated_after').uniq
    assert_equal 1, Advisory.count
    assert_equal (start + 2.hours).iso8601, REDIS.hget(Advisory::SYNC_STATE_KEY, 'last_sync')
  end

  test 'losing the lease on the last page prevents a checkpoint' do
    stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return do
      REDIS.set(@lock.key, 'replacement', ex: 60)
      { body: '[]' }
    end
    assert_raises(RuntimeError) { @task.execute }
    assert_not REDIS.exists?(Advisory::SYNC_STATE_KEY)
  ensure
    REDIS.del(@lock.key)
  end

  test 'invalid advisory data prevents a checkpoint' do
    stub_request(:get, %r{https://advisories.ecosyste.ms/}).to_return(body: '[{"uuid":null}]')
    assert_raises(ActiveRecord::RecordInvalid) { @task.execute }
    assert_not REDIS.exists?(Advisory::SYNC_STATE_KEY)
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
