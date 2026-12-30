require 'test_helper'
require 'rake'

class GharchiveRakeTest < ActiveSupport::TestCase
  test 'the hourly task gates OpenDigger downloads and retries independently of GH Archive' do
    original = ENV['OPENDIGGER_ENABLED']
    Rails.application.load_tasks unless Rake::Task.task_defined?('gharchive:import_24_hours')
    task = Rake::Task['gharchive:import_24_hours']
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
