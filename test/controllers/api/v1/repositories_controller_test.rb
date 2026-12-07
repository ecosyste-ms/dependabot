require 'test_helper'

class Api::V1::RepositoriesControllerTest < ActionDispatch::IntegrationTest
  test "show exposes the collected dependabot config" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(
      host: host,
      full_name: 'test/configured-repo',
      dependabot_config: "version: 2\nupdates: []\n",
      dependabot_config_path: '.github/dependabot.yml',
      dependabot_config_updated_at: Time.current
    )

    get api_v1_host_repository_path(host, repository)

    assert_response :success
    assert_equal "version: 2\nupdates: []\n", response.parsed_body['dependabot_config']
    assert_equal '.github/dependabot.yml', response.parsed_body['dependabot_config_path']
    assert response.parsed_body['dependabot_config_updated_at'].present?
  end

  test "lookup syncs a stale repository" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(host: host, full_name: 'test/lookup-repo', last_synced_at: 2.days.ago)
    Repository.any_instance.expects(:sync_repository_async)

    get api_v1_repositories_lookup_path(url: 'https://github.com/test/lookup-repo')

    assert_redirected_to api_v1_host_repository_path(host, repository)
  end
end
