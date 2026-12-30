require 'test_helper'

class IssuesControllerTest < ActionDispatch::IntegrationTest
  test "loads packages once for the description and dependency links" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = host.repositories.create!(full_name: 'owner/project')
    issue = repository.issues.create!(host: host, number: 1, uuid: '123', title: 'Update dependencies', pull_request: true, state: 'open', user: 'dependabot[bot]')
    %w[lodash semver].each do |name|
      issue.issue_packages.create!(package: Package.create!(ecosystem: 'npm', name: name))
    end

    assert_queries_match(/FROM "packages"/, count: 1) do
      get host_repository_issue_path(host, repository, issue)
    end
    assert_response :success
    %w[lodash semver].each do |name|
      assert_select "meta[name=description][content*=?]", name
      assert_select "a[href=?] code", show_packages_path('npm', name), text: name
    end
  end

  test "should show issue with markdown rendered body" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(host: host, full_name: 'owner/example-project')
    
    markdown_body = <<~MARKDOWN
      Bumps [lodash](https://github.com/lodash/lodash) from 4.17.20 to 4.17.21.
      
      <details>
      <summary>Release notes</summary>
      <p><em>Sourced from <a href="https://github.com/lodash/lodash/releases">lodash's releases</a>.</em></p>
      <blockquote>
      <h2>4.17.21</h2>
      <p>Security fixes</p>
      </blockquote>
      </details>
      
      **Note:** This contains security fixes.

      ### Package status

      | Package | Guide |
      | --- | --- |
      | ~~old-name~~ | https://example.org/guide |

      - [x] Published

      First line
      second line

      ```ruby
      puts "ready"
      ```
    MARKDOWN
    
    issue = Issue.create!(
      repository: repository,
      host: host,
      uuid: 'test-uuid-123',
      number: 1,
      title: 'Bump lodash from 4.17.20 to 4.17.21',
      state: 'closed',
      user: 'dependabot[bot]',
      pull_request: true,
      body: markdown_body
    )
    
    get host_repository_issue_path(host, repository, issue)
    assert_response :success
    
    # Check that the page renders the issue title
    assert_select 'h1', text: issue.title
    
    # Check that markdown is rendered (HTML details tag should be preserved)
    assert_select 'details'
    assert_select 'summary', text: 'Release notes'
    
    # Check that the body content is present
    assert_match 'Security fixes', response.body
    
    # Check that markdown links are converted to HTML
    assert_select 'a[href="https://github.com/lodash/lodash"]'
    assert_select 'h3#package-status a[href="#package-status"]'
    assert_select 'table td del', text: 'old-name'
    assert_select 'table td a[href="https://example.org/guide"]', text: 'https://example.org/guide'
    assert_select 'li input[type="checkbox"][checked]'
    assert_select 'p', text: /First line/ do
      assert_select 'br'
    end
    assert_select 'pre[lang="ruby"] code span'
  end
  
  test "should show issue without body gracefully" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(host: host, full_name: 'owner/example-project')
    
    issue = Issue.create!(
      repository: repository,
      host: host,
      uuid: 'test-uuid-456',
      number: 2,
      title: 'Bump express from 4.17.0 to 4.17.1',
      state: 'open',
      user: 'dependabot[bot]',
      pull_request: true,
      body: nil
    )
    
    get host_repository_issue_path(host, repository, issue)
    assert_response :success
    
    # Check that the page renders the issue title
    assert_select 'h1', text: issue.title
    
    # Should not render any markdown content when body is nil
    assert_no_match '<details>', response.body
  end
  
  test "should return 404 for missing issue" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(host: host, full_name: 'owner/example-project')
    
    # Try to access an issue number that doesn't exist
    get host_repository_issue_path(host, repository, 999999)
    
    # The route constraint allows any id pattern, but controller should raise RecordNotFound
    # which Rails handles as 404
    assert_response :not_found
  end
  
  test "should filter for security PRs when security param is true" do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.create!(host: host, full_name: 'owner/example-project')
    
    # Create a security issue
    security_issue = Issue.create!(
      repository: repository,
      host: host,
      uuid: 'security-uuid',
      number: 1,
      title: 'Security fix',
      body: 'This fixes CVE-2023-1234',
      state: 'open',
      user: 'dependabot[bot]',
      pull_request: true
    )
    
    # Create a non-security issue
    regular_issue = Issue.create!(
      repository: repository,
      host: host,
      uuid: 'regular-uuid',
      number: 2,
      title: 'Regular update',
      body: 'Updates package from 1.0 to 2.0',
      state: 'open',
      user: 'dependabot[bot]',
      pull_request: true
    )
    
    # Test with security filter
    get host_repository_issues_path(host, repository, security: 'true')
    assert_response :success
    
    # Should include security issue but not regular issue
    assert_match security_issue.title, response.body
    assert_no_match regular_issue.title, response.body
    
    # Test without security filter
    get host_repository_issues_path(host, repository)
    assert_response :success
    
    # Should include both issues
    assert_match security_issue.title, response.body
    assert_match regular_issue.title, response.body
  end
end
