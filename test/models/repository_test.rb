require "test_helper"
require "base64"

class RepositoryTest < ActiveSupport::TestCase
  setup do
    @host = Host.find_or_create_by!(name: "GitHub") do |h|
      h.url = "https://github.com"
      h.kind = "github"
    end
    @repository = Repository.create!(
      host: @host,
      full_name: "owner/repo",
      owner: "owner"
    )
  end

  def dependabot_contents_json(body)
    {
      type: 'file',
      size: body.bytesize,
      encoding: 'base64',
      content: Base64.encode64(body)
    }.to_json
  end

  def stub_dependabot_config_requests(status:, body: '', size: nil)
    Repository::DEPENDABOT_CONFIG_PATHS.each do |path|
      response_body = status == 200 ? dependabot_contents_json(body) : '{}'
      response_body = JSON.parse(response_body).merge('size' => size).to_json if status == 200 && size
      stub_request(:get, "https://api.github.com/repos/owner/repo/contents/#{path}?ref=main")
        .to_return(status: status, body: response_body, headers: { 'Content-Type' => 'application/json' })
    end
  end

  def stub_repository_details
    stub_request(:get, @repository.repos_api_url)
      .to_return(
        status: 200,
        body: { owner: "owner", status: nil, default_branch: "main", fork: false, archived: false }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      )
  end

  context 'sync_details' do
    should "update repository from API response" do
      stub_request(:get, @repository.repos_api_url)
        .to_return(
          status: 200,
          body: { owner: "new-owner", status: nil, default_branch: "main", fork: false, archived: false }.to_json,
          headers: { 'Content-Type' => 'application/json' }
        )

      @repository.sync_details
      @repository.reload

      assert_equal "new-owner", @repository.owner
      assert_equal "main", @repository.default_branch
      assert_not_nil @repository.last_synced_at
    end

    should "mark repository as not_found on 404" do
      stub_request(:get, @repository.repos_api_url)
        .to_return(status: 404, body: '{}', headers: { 'Content-Type' => 'application/json' })

      @repository.sync_details
      @repository.reload

      assert_equal "not_found", @repository.status
    end

    should "return early on non-200 response" do
      stub_request(:get, @repository.repos_api_url)
        .to_return(status: 500, body: '', headers: {})

      @repository.sync_details
      @repository.reload

      assert_nil @repository.last_synced_at
    end

    should "return early when response body is not valid JSON" do
      stub_request(:get, @repository.repos_api_url)
        .to_return(
          status: 200,
          body: '<html>Bad Gateway</html>',
          headers: { 'Content-Type' => 'text/html' }
        )

      assert_nothing_raised do
        @repository.sync_details
      end

      @repository.reload
      assert_nil @repository.last_synced_at
    end

    should "return early when response body is empty" do
      stub_request(:get, @repository.repos_api_url)
        .to_return(
          status: 200,
          body: '',
          headers: { 'Content-Type' => 'application/json' }
        )

      assert_nothing_raised do
        @repository.sync_details
      end

      @repository.reload
      assert_nil @repository.last_synced_at
    end

    should "not request details for a hidden owner" do
      Owner.create!(host: @host, login: "OWNER", hidden: true)

      @repository.sync_details

      assert_not_requested :get, @repository.repos_api_url
      assert_nil @repository.reload.last_synced_at
    end
  end

  context 'sync_dependabot_config' do
    setup do
      @repository.update!(default_branch: 'main')
    end

    should "download and store dependabot.yml" do
      config = "version: 2\nupdates: []\n"
      stub_dependabot_config_requests(status: 200, body: config)

      @repository.sync_dependabot_config
      @repository.reload

      assert_equal config, @repository.dependabot_config
      assert_equal '.github/dependabot.yml', @repository.dependabot_config_path
      assert_not_nil @repository.dependabot_config_updated_at
    end

    should "fall back to dependabot.yaml" do
      config = "version: 2\nupdates: []\n"
      stub_request(:get, "https://api.github.com/repos/owner/repo/contents/.github/dependabot.yml?ref=main")
        .to_return(status: 404, body: '{}', headers: { 'Content-Type' => 'application/json' })
      stub_request(:get, "https://api.github.com/repos/owner/repo/contents/.github/dependabot.yaml?ref=main")
        .to_return(status: 200, body: dependabot_contents_json(config), headers: { 'Content-Type' => 'application/json' })

      @repository.sync_dependabot_config
      @repository.reload

      assert_equal config, @repository.dependabot_config
      assert_equal '.github/dependabot.yaml', @repository.dependabot_config_path
    end

    should "clear a stale config when both config paths are absent" do
      checked_at = 1.day.ago
      @repository.update!(dependabot_config: 'old config', dependabot_config_path: '.github/dependabot.yml', dependabot_config_updated_at: checked_at)
      stub_dependabot_config_requests(status: 404)

      @repository.sync_dependabot_config
      @repository.reload

      assert_nil @repository.dependabot_config
      assert_nil @repository.dependabot_config_path
      assert @repository.dependabot_config_updated_at > checked_at
    end

    should "preserve an existing config when the GitHub contents request fails" do
      checked_at = 1.day.ago
      @repository.update!(dependabot_config: 'old config', dependabot_config_path: '.github/dependabot.yml', dependabot_config_updated_at: checked_at)
      stub_dependabot_config_requests(status: 500)

      @repository.sync_dependabot_config
      @repository.reload

      assert_equal 'old config', @repository.dependabot_config
      assert_equal '.github/dependabot.yml', @repository.dependabot_config_path
      assert_equal checked_at.to_i, @repository.dependabot_config_updated_at.to_i
    end

    should "raise authentication errors so the worker retries them" do
      stub_dependabot_config_requests(status: 401)

      assert_raises(Octokit::Unauthorized) do
        @repository.sync_dependabot_config
      end
    end

    should "raise rate limiting errors so the worker retries them" do
      stub_dependabot_config_requests(status: 403)

      assert_raises(Octokit::Forbidden) do
        @repository.sync_dependabot_config
      end
    end

    should "clear a stale config when the stored file is too large" do
      checked_at = 1.day.ago
      @repository.update!(dependabot_config: 'old config', dependabot_config_path: '.github/dependabot.yml', dependabot_config_updated_at: checked_at)
      stub_dependabot_config_requests(status: 200, body: 'small', size: Repository::DEPENDABOT_CONFIG_MAX_BYTES + 1)

      @repository.sync_dependabot_config
      @repository.reload

      assert_nil @repository.dependabot_config
      assert_nil @repository.dependabot_config_path
      assert @repository.dependabot_config_updated_at > checked_at
    end

    should "clear a stale config when the stored file is not valid UTF-8" do
      checked_at = 1.day.ago
      invalid_body = [0xff].pack('C')
      @repository.update!(dependabot_config: 'old config', dependabot_config_path: '.github/dependabot.yml', dependabot_config_updated_at: checked_at)
      stub_dependabot_config_requests(status: 200, body: invalid_body)

      @repository.sync_dependabot_config
      @repository.reload

      assert_nil @repository.dependabot_config
      assert_nil @repository.dependabot_config_path
      assert @repository.dependabot_config_updated_at > checked_at
    end

  end

  context 'sync' do
    should "enqueue a dependabot config worker after syncing details" do
      stub_repository_details

      assert_difference -> { SyncDependabotConfigWorker.jobs.size }, 1 do
        @repository.sync
      end
    end
  end
end
