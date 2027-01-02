require "test_helper"

class ImportTest < ActiveSupport::TestCase
  setup do
    @host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
  end

  test "archive refreshes changed advisory rates including earlier enrichment and skips unrelated links" do
    hour = Time.utc(2026, 12, 30, 5)
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(package_event(hour)))
    assert Import.import_hour(hour)[:success]
    issue = Issue.sole
    advisory = Advisory.create!(uuid: 'affected')
    other = Advisory.create!(uuid: 'other')
    issue.advisories << advisory
    assert advisory.reload.merge_rate_pending?
    [13, 14].each do |number|
      sibling = issue.repository.issues.create!(host: @host, number: number, uuid: number.to_s, pull_request: true)
      sibling.advisories << advisory
      sibling.advisories << other
    end
    other.update_columns(merge_rate: 50, merge_rate_pending: false)
    advisory.update_column(:merge_rate_pending, false)

    later = hour + 1.hour
    event = JSON.parse(package_event(later))
    event['payload']['issue']['state'] = 'closed'
    event['payload']['issue']['pull_request']['merged_at'] = later.iso8601
    stub_request(:get, Import.url_for(later)).to_return(body: Zlib.gzip(event.to_json))
    result = Import.import_hour(later)
    assert result[:success], result[:error]
    assert_equal 33.33, advisory.reload.merge_rate
    assert_not advisory.merge_rate_pending?
    assert_equal 50, other.reload.merge_rate
  end

  test "retry refreshes pending rates after link creation and resets the last deleted link" do
    hour = Time.utc(2026, 12, 30, 5)
    advisory = Advisory.create!(uuid: 'linked')
    repo = @host.repositories.create!(full_name: 'org/repo')
    issue = repo.issues.create!(host: @host, number: 1, uuid: '1', merged_at: hour)
    issue.advisories << advisory
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(''))
    Advisory.stubs(:refresh_pending_merge_rates).raises(ActiveRecord::Deadlocked)
    assert_not Import.import_hour(hour)[:success]
    assert advisory.reload.merge_rate_pending?
    Advisory.unstub(:refresh_pending_merge_rates)
    assert Import.sole.retry![:success]
    assert_equal 100, advisory.reload.merge_rate

    issue.destroy!
    assert advisory.reload.merge_rate_pending?
    assert Import.import_hour(hour)[:success]
    assert_equal 0, advisory.reload.merge_rate
    assert_not advisory.merge_rate_pending?
  end

  test "a failed batch leaves its flags intact for the next import" do
    hour = Time.utc(2026, 12, 30, 5)
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(''))
    Advisory.insert_all!(101.times.map { |i| { uuid: "pending-#{i}", merge_rate_pending: true, merge_rate: 10 } })
    final = Advisory.last
    connection = Advisory.connection
    connection.execute("ALTER TABLE advisories ADD CONSTRAINT reject_last_rate CHECK (id != #{final.id} OR merge_rate_pending)")
    assert_not Import.import_hour(hour)[:success]
    assert_equal [final.id], Advisory.where(merge_rate_pending: true).pluck(:id)
    connection.execute("ALTER TABLE advisories DROP CONSTRAINT reject_last_rate")
    assert Import.sole.retry![:success]
    assert_not final.reload.merge_rate_pending?
    assert_equal 0, final.merge_rate
  end

  test "a PR body links only complete advisory identifiers sharing the same suffix" do
    target = Advisory.create!(uuid: 'target', identifiers: ['GHSA-abcd-efgh-ijkl'])
    Advisory.create!(uuid: 'other', identifiers: ['GHSA-xxxx-efgh-ijkl'])
    hour = Time.utc(2026, 12, 30, 5)
    event = JSON.parse(package_event(hour))
    event['payload']['issue']['body'] = 'Fixes GHSA-abcd-efgh-ijkl (GHSA-abcd-efgh-ijkl)'
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(event.to_json))
    assert Import.import_hour(hour)[:success]
    assert_equal [target.id], Issue.sole.advisory_ids
  end

  test "OpenDigger combines sparse events and comment snapshots by repository and number" do
    hour = Time.utc(2026, 12, 30, 5)
    Import.create!(filename: Import.filename_for(hour), success: true)
    opened = {
      type: 'PullRequestEvent', repo: { name: 'Org/project' }, created_at: hour.iso8601,
      payload: { action: 'opened', pull_request: { id: 13, number: 12, head: { ref: 'dependabot/npm/a' } } }
    }
    comment = {
      type: 'IssueCommentEvent', repo: { name: 'org/project' },
      payload: { action: 'created', issue: {
        id: 42, number: 12, user: { login: 'dependabot[bot]' }, title: 'Bump alpha from 1 to 2',
        state: 'closed', created_at: hour.iso8601, updated_at: (hour + 10.minutes).iso8601,
        closed_at: (hour + 9.minutes).iso8601, pull_request: { merged_at: (hour + 9.minutes).iso8601 }
      } }
    }
    body = Zlib.gzip([opened, comment, opened].map(&:to_json).join("\n"))
    url = 'https://gharchive.open-digger.net/2026-12-30-5.json.gz'
    stub_request(:get, url).to_return(body: body)
    assert Import.import_hour(hour, source: :opendigger)[:success]
    issue = Issue.sole
    assert_equal '13', issue.uuid
    assert_equal 'Bump alpha from 1 to 2', issue.title
    assert_equal 'closed', issue.state
    assert_equal hour + 9.minutes, issue.merged_at
    assert_equal hour + 10.minutes, issue.updated_at
    assert Import.import_hour(hour, source: :opendigger)[:skipped]
    assert_requested :get, url, times: 1
  end

  test "one batch groups counts across packages and separates issue statuses" do
    hour = Time.current.utc.beginning_of_hour
    events = %w[alpha beta alpha].each_with_index.map do |name, i|
      event = JSON.parse(package_event(hour, "Bump #{name} from 1.0.0 to 2.0.0"))
      data = event['payload']['issue']
      data.merge!('number' => i + 1, 'id' => i + 1, 'created_at' => (hour - i.days * 31).iso8601)
      data['state'] = 'closed' if i > 0
      data['pull_request']['merged_at'] = hour.iso8601 if i == 2
      event.to_json
    end
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(events.join("\n")))
    queries = []
    listener = ->(*args) { queries << args.last[:sql] if args.last[:sql].include?('COUNT(DISTINCT repositories.id)') }
    ActiveSupport::Notifications.subscribed(listener, 'sql.active_record') do
      result = Import.import_hour(hour)
      assert result[:success], result[:error]
    end

    assert_equal 1, queries.size
    assert_equal [[1, 1, 1, 1, 0, { 'major' => 2 }], [1, 0, 0, 0, 1, { 'major' => 1 }]],
      Package.order(:name).pluck(:unique_repositories_count, :unique_repositories_count_past_30_days,
        :open_issues_count, :merged_issues_count, :closed_issues_count, :update_type_counts)
  end

  test "an archive resolves unknown ecosystems outside the write transaction and rereads the PR" do
    hour = Time.utc(2026, 12, 30, 5)
    event = JSON.parse(package_event(hour))
    data = event['payload']['issue']
    data.merge!('labels' => [], 'body' => 'Bumps [alpha](https://github.com/org/alpha)')
    first = JSON.parse(package_event(hour, 'Bump beta from 1.0.0 to 2.0.0'))
    first['payload']['issue'].merge!('number' => 2, 'id' => 2)
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip([first, event, event].map(&:to_json).join("\n")))
    depth = Issue.connection.open_transactions
    observations = []
    lookup = stub_request(:get, %r{https://packages.ecosyste.ms/api/v1/packages/lookup}).to_return do
      observations << [Issue.connection.open_transactions, Package.sole.open_issues_count]
      { body: [{ purl: 'pkg:npm/alpha' }].to_json }
    end

    result = Import.import_hour(hour)
    assert result[:success], result[:error]
    assert_equal [[depth, 1]], observations
    assert_requested lookup, times: 1
    assert_equal 2, result[:created_count]
    assert_equal ['alpha'], Issue.find_by!(number: 12).packages.pluck(:name)
  end

  test "an interrupted archive commits only recounted batches and retries the remainder" do
    hour = Time.utc(2026, 12, 30, 5)
    events = (Import::EVENT_BATCH_SIZE + 1).times.map do |i|
      event = JSON.parse(package_event(hour))
      event['payload']['issue'].merge!('number' => i + 1, 'id' => i + 1)
      event.to_json
    end
    complete = events.join("\n")
    stub_request(:get, Import.url_for(hour)).to_return(
      { body: Zlib.gzip(complete + "\n{") }, { body: Zlib.gzip(complete) }
    )

    recounts = []
    listener = lambda do |*args|
      sql = args.last[:sql]
      recounts << sql if sql.include?('UPDATE "packages"') && sql.include?('"unique_repositories_count"')
    end
    ActiveSupport::Notifications.subscribed(listener, 'sql.active_record') do
      assert_not Import.import_hour(hour)[:success]
      assert_equal Import::EVENT_BATCH_SIZE, IssuePackage.count
      assert_equal IssuePackage.count, Package.sole.open_issues_count
      assert_equal 1, recounts.size

      assert Import.sole.retry![:success]
      assert_equal events.size, IssuePackage.count
      assert_equal events.size, Package.sole.open_issues_count
      assert_equal 1, Package.sole.unique_repositories_count
      assert_equal 2, recounts.size
    end
  end

  test "a sparse event can resolve the author of a PR buffered earlier in the archive" do
    hour = Time.utc(2026, 12, 30, 5)
    close = { type: 'PullRequestEvent', repo: { name: 'org/project' }, created_at: (hour + 1.minute).iso8601,
              payload: { action: 'merged', pull_request: { id: 55, number: 12 } } }
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip([package_event(hour), close.to_json].join("\n")))
    result = Import.import_hour(hour)
    assert result[:success], result[:error]
    assert_equal 2, result[:dependabot_count]
    assert_equal hour + 1.minute, Issue.sole.merged_at
    assert_equal 1, Package.sole.merged_issues_count
  end

  test "retrying a failed OpenDigger import restores the PR and its package links" do
    hour = Time.utc(2026, 12, 30, 5)
    stub_request(:get, 'https://gharchive.open-digger.net/2026-12-30-5.json.gz')
      .to_return(body: Zlib.gzip(package_event(hour)))
    Package.any_instance.stubs(:update_unique_repositories_counts!).raises(ActiveRecord::Deadlocked)
    result = Import.import_hour(hour, source: :opendigger)
    assert_not result[:success]
    assert_empty Issue.all
    assert_empty IssuePackage.all

    Package.any_instance.unstub(:update_unique_repositories_counts!)
    assert Import.sole.retry![:success]
    assert_equal ['alpha'], Issue.sole.packages.pluck(:name)
    assert Import.sole.success?
  end

  test "a concurrent duplicate package link does not abort the remaining links" do
    hour = Time.utc(2026, 12, 30, 5)
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(package_event(hour)))
    assert Import.import_hour(hour)[:success]
    assert_equal ['alpha'], Issue.sole.packages.pluck(:name)

    # Simulate the other insert winning after the uniqueness check.
    IssuePackage.any_instance.stubs(:valid?).returns(true)
    later = hour + 1.hour
    stub_request(:get, Import.url_for(later)).to_return(body: Zlib.gzip(package_event(later, 'Bump alpha and beta')))
    result = Import.import_hour(later)
    assert result[:success], result[:error]
    assert_equal %w[alpha beta], Issue.sole.packages.order(:name).pluck(:name)
  end

  def package_event(time, title = 'Bump alpha from 1.0.0 to 2.0.0')
    {
      type: 'IssueCommentEvent', repo: { name: 'org/project' },
      payload: { action: 'created', issue: {
        id: 42, number: 12, user: { login: 'dependabot[bot]' }, title: title,
        state: 'open', created_at: '2026-12-30T04:00:00Z', updated_at: time.iso8601,
        labels: [{ name: 'javascript' }], pull_request: { merged_at: nil }
      } }
    }.to_json
  end

  test "sparse lifecycle events distinguish merges, closures and reopens" do
    hour = Time.utc(2026, 12, 30, 5)
    events = %w[merged closed closed reopened].each_with_index.map do |action, index|
      number = [1, 2, 3, 3][index]
      { type: 'PullRequestEvent', repo: { name: 'org/project' }, created_at: (hour + index.minutes).iso8601,
        payload: { action: action, pull_request: { id: number, number: number, head: { ref: 'dependabot/npm/a' } } } }
    end
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(events.map(&:to_json).join("\n")))
    assert Import.import_hour(hour)[:success]
    merged, closed, reopened = Issue.order(:number)
    assert_equal hour, merged.merged_at
    assert_equal 'closed', merged.state
    assert_nil closed.merged_at
    assert_equal hour + 1.minute, closed.closed_at
    assert_nil reopened.closed_at
    assert_nil reopened.time_to_close
    assert_equal 'open', reopened.state
  end

  test "an older comment fills missing fields without reopening a merged PR" do
    hour = Time.utc(2026, 12, 30, 5)
    events = [
      { type: 'PullRequestEvent', repo: { name: 'org/project' }, created_at: hour.iso8601,
        payload: { action: 'merged', pull_request: { id: 52, number: 7, head: { ref: 'dependabot/npm/a' } } } },
      { type: 'IssueCommentEvent', repo: { name: 'Org/project' },
        payload: { issue: { id: 98, number: 7, user: { login: 'dependabot[bot]' }, state: 'open',
                            title: 'Update alpha', created_at: (hour - 1.hour).iso8601,
                            updated_at: (hour - 2.minutes).iso8601, pull_request: { merged_at: nil } } } }
    ]
    stub_request(:get, 'https://gharchive.open-digger.net/2026-12-30-5.json.gz')
      .to_return(body: Zlib.gzip(events.map(&:to_json).join("\n")))
    assert Import.import_hour(hour, source: :opendigger)[:success]
    issue = Issue.sole
    assert_equal 'Update alpha', issue.title
    assert_equal 'closed', issue.state
    assert_equal hour, issue.merged_at
    assert_equal hour, issue.updated_at
    assert_equal 3600, issue.time_to_close
  end

  test "sanitize_string removes null bytes" do
    # Test the private method through a helper
    assert_equal "helloworld", Import.send(:sanitize_string, "hello\0world")
    assert_equal "teststring", Import.send(:sanitize_string, "test\0\0string")
    assert_nil Import.send(:sanitize_string, nil)
    assert_equal "", Import.send(:sanitize_string, "")
    assert_equal "normal", Import.send(:sanitize_string, "normal")
  end

  test "only processes dependabot PRs and ignores regular user PRs" do
    # Create test data with both dependabot and regular user PRs
    test_data = [
      {
        "type" => "PullRequestEvent",
        "repo" => { "name" => "test/repo" },
        "payload" => {
          "action" => "opened",
          "pull_request" => {
            "id" => 123456,
            "number" => 1,
            "title" => "Bump package from 1.0 to 2.0",
            "body" => "Updates package",
            "state" => "open",
            "user" => { "login" => "dependabot[bot]" },
            "created_at" => "2023-01-01T00:00:00Z",
            "updated_at" => "2023-01-01T00:00:00Z",
            "closed_at" => nil,
            "merged_at" => nil,
            "labels" => [],
            "assignees" => [],
            "author_association" => "CONTRIBUTOR",
            "locked" => false,
            "comments" => 0,
            "review_comments" => 0,
            "commits" => 1,
            "additions" => 10,
            "deletions" => 5,
            "changed_files" => 1
          }
        }
      },
      {
        "type" => "PullRequestEvent",
        "repo" => { "name" => "test/repo" },
        "payload" => {
          "action" => "opened",
          "pull_request" => {
            "id" => 123457,
            "number" => 2,
            "title" => "Fix bug in component",
            "body" => "This fixes a bug",
            "state" => "open",
            "user" => { "login" => "regular-user" },
            "created_at" => "2023-01-01T00:00:00Z",
            "updated_at" => "2023-01-01T00:00:00Z",
            "closed_at" => nil,
            "merged_at" => nil,
            "labels" => [],
            "assignees" => [],
            "author_association" => "CONTRIBUTOR",
            "locked" => false,
            "comments" => 0,
            "review_comments" => 0,
            "commits" => 1,
            "additions" => 5,
            "deletions" => 2,
            "changed_files" => 1
          }
        }
      }
    ].map(&:to_json).join("\n")

    initial_issue_count = Issue.count
    stats = Import.send(:process_gharchive_data, test_data)
    
    # Should only count the dependabot PR
    assert_equal 1, stats[:dependabot_count]
    assert_equal 1, stats[:pr_count]
    assert_equal 1, stats[:created_count]
    
    # Should only create one issue (the dependabot one)
    assert_equal initial_issue_count + 1, Issue.count
    created_issue = Issue.where(uuid: 123456).first
    assert_not_nil created_issue
    assert_equal "dependabot[bot]", created_issue.user
    assert_equal "Bump package from 1.0 to 2.0", created_issue.title
    
    # Should not create the regular user issue
    regular_issue = Issue.where(uuid: 123457).first
    assert_nil regular_issue
  end

  test "sets default state when state field is missing in degraded format" do
    # Test degraded GHArchive format where state field is missing
    test_data = [{
      "type" => "PullRequestEvent",
      "repo" => { "name" => "test/repo" },
      "payload" => {
        "action" => "opened",
        "pull_request" => {
          "id" => 999999,
          "number" => 99,
          "head" => { "ref" => "dependabot/npm/package-1.0.0" }
          # Note: no state field, no user field (degraded format)
        }
      }
    }].map(&:to_json).join("\n")

    initial_issue_count = Issue.count
    stats = Import.send(:process_gharchive_data, test_data)

    # Should create the issue
    assert_equal 1, stats[:dependabot_count]
    assert_equal 1, stats[:created_count]
    assert_equal initial_issue_count + 1, Issue.count

    # Should have default state of 'open'
    created_issue = Issue.where(uuid: 999999).first
    assert_not_nil created_issue
    assert_equal 'open', created_issue.state
    assert_equal 'open', created_issue.effective_state
  end

  test "does not import repositories for a hidden owner" do
    repository = Repository.create!(
      host: @host,
      full_name: "Hidden-Org/existing",
      owner: "Hidden-Org"
    )
    Owner.create!(host: @host, login: "hidden-org", hidden: true)

    hour = Time.utc(2026, 12, 30, 5)
    events = [repository.full_name, 'HIDDEN-ORG/new', 'org/project', 'Org/Project', 'other/repo'].each_with_index.map do |name, i|
      event = JSON.parse(package_event(hour))
      event['repo']['name'] = name
      event['payload']['issue'].merge!('number' => i + 1, 'id' => i + 1)
      event.to_json
    end
    stub_request(:get, Import.url_for(hour)).to_return(body: Zlib.gzip(events.join("\n")))
    queries = []
    listener = ->(*args) { queries << args.last[:sql] if args.last[:sql].include?('lower(full_name)') }
    ActiveSupport::Notifications.subscribed(listener, 'sql.active_record') do
      result = Import.import_hour(hour)
      assert result[:success], result[:error]
      assert_equal 5, result[:dependabot_count]
      assert_equal 3, result[:created_count]
    end
    assert_equal 1, queries.size
    assert_equal [3, 4], Repository.find_by!(full_name: 'org/project').issues.order(:number).pluck(:number)
    assert_empty repository.issues
    assert_not Repository.exists?(host: @host, full_name: "HIDDEN-ORG/new")
  end

  test "processes different dependabot user variations" do
    # Test different dependabot user formats
    test_data = [
      {
        "type" => "PullRequestEvent",
        "repo" => { "name" => "test/repo" },
        "payload" => {
          "action" => "opened",
          "pull_request" => {
            "id" => 123458,
            "number" => 3,
            "title" => "Bump package1",
            "body" => "Updates package1",
            "state" => "open",
            "user" => { "login" => "dependabot[bot]" },
            "created_at" => "2023-01-01T00:00:00Z",
            "updated_at" => "2023-01-01T00:00:00Z",
            "closed_at" => nil,
            "merged_at" => nil,
            "labels" => [],
            "assignees" => [],
            "author_association" => "CONTRIBUTOR",
            "locked" => false,
            "comments" => 0,
            "review_comments" => 0,
            "commits" => 1,
            "additions" => 1,
            "deletions" => 1,
            "changed_files" => 1
          }
        }
      },
      {
        "type" => "PullRequestEvent",
        "repo" => { "name" => "test/repo" },
        "payload" => {
          "action" => "opened",
          "pull_request" => {
            "id" => 123459,
            "number" => 4,
            "title" => "Bump package2",
            "body" => "Updates package2",
            "state" => "open",
            "user" => { "login" => "dependabot-preview[bot]" },
            "created_at" => "2023-01-01T00:00:00Z",
            "updated_at" => "2023-01-01T00:00:00Z",
            "closed_at" => nil,
            "merged_at" => nil,
            "labels" => [],
            "assignees" => [],
            "author_association" => "CONTRIBUTOR",
            "locked" => false,
            "comments" => 0,
            "review_comments" => 0,
            "commits" => 1,
            "additions" => 1,
            "deletions" => 1,
            "changed_files" => 1
          }
        }
      }
    ].map(&:to_json).join("\n")

    initial_issue_count = Issue.count
    stats = Import.send(:process_gharchive_data, test_data)
    
    # Should count both dependabot PRs
    assert_equal 2, stats[:dependabot_count]
    assert_equal 2, stats[:pr_count]
    assert_equal 2, stats[:created_count]
    
    # Should create both issues
    assert_equal initial_issue_count + 2, Issue.count
  end
end
