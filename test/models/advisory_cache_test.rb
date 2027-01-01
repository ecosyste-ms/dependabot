require 'test_helper'

class AdvisoryCacheTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @advisory = Advisory.create!(uuid: SecureRandom.uuid, identifiers: ['previous-id'])
  end

  teardown do
    @advisory.destroy!
  end

  test 'commit discards a matcher built on another connection before commit' do
    Advisory.transaction do
      @advisory.update!(identifiers: ['replacement-id'])
      reader = Thread.new do
        Advisory.connection_pool.with_connection { matches }
      end
      assert_equal ['previous-id'], reader.value
    end

    assert_equal ['replacement-id'], matches
  end

  test 'rollback discards a matcher built from uncommitted identifiers' do
    Advisory.transaction do
      @advisory.update!(identifiers: ['replacement-id'])
      assert_equal ['replacement-id'], matches
      raise ActiveRecord::Rollback
    end

    assert_equal ['previous-id'], matches
  end

  def matches
    Issue.new.extract_advisory_identifiers('previous-id replacement-id')
  end
end
