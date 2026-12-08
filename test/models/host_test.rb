require "test_helper"
require "base64"

class HostTest < ActiveSupport::TestCase
  test 'find_by_name finds host by exact name' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    assert_equal host, Host.find_by_name('GitHub')
  end

  test 'find_by_name finds host case-insensitively' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    assert_equal host, Host.find_by_name('github')
    assert_equal host, Host.find_by_name('GITHUB')
  end

  test 'find_by_name falls back to domain lookup' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    assert_equal host, Host.find_by_name('github.com')
  end

  test 'find_by_name returns nil for blank name' do
    assert_nil Host.find_by_name('')
    assert_nil Host.find_by_name(nil)
  end

  test 'find_by_name returns nil for non-existent name' do
    assert_nil Host.find_by_name('nonexistent')
  end

  test 'find_by_name! finds host by name' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    assert_equal host, Host.find_by_name!('GitHub')
  end

  test 'find_by_name! raises RecordNotFound for non-existent name' do
    assert_raises(ActiveRecord::RecordNotFound) { Host.find_by_name!('nonexistent') }
  end

  test 'find_by_name! raises RecordNotFound for blank name' do
    assert_raises(ActiveRecord::RecordNotFound) { Host.find_by_name!(nil) }
  end

  test 'github file contents bounds the contents request timeout' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.new(host: host, full_name: 'owner/repo', default_branch: 'main')
    resource = stub(type: 'file', size: 0, content: '')
    client = mock
    client.stubs(:contents).returns(resource)
    host_instance = host.host_instance
    host_instance.expects(:api_client)
      .with(nil, connection_options: { request: { timeout: 10, open_timeout: 5 } })
      .returns(client)

    host_instance.file_contents(repository, '.github/dependabot.yml')
  end

  test 'github file contents uses the repository default branch and decodes base64 content' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.new(host: host, full_name: 'owner/repo', default_branch: 'feature/config#1')
    content = "version: 2\n"
    resource = stub(type: 'file', size: content.bytesize, content: Base64.encode64(content))
    client = mock
    client.expects(:contents)
      .with('owner/repo', path: '.github/dependabot.yml', ref: 'feature/config#1')
      .returns(resource)
    host_instance = host.host_instance
    host_instance.stubs(:api_client).returns(client)

    file = host_instance.file_contents(repository, '.github/dependabot.yml')

    assert_equal content.bytesize, file[:size]
    assert_equal content, file[:content]
  end

  test 'github file contents preserves an empty file' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.new(host: host, full_name: 'owner/repo', default_branch: 'main')
    resource = stub(type: 'file', size: 0, content: '')
    client = mock
    client.stubs(:contents).returns(resource)
    host_instance = host.host_instance
    host_instance.stubs(:api_client).returns(client)

    file = host_instance.file_contents(repository, '.github/dependabot.yml')

    assert_equal 0, file[:size]
    assert_equal '', file[:content]
  end

  test 'github file contents does not decode content over the byte limit' do
    host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    repository = Repository.new(host: host, full_name: 'owner/repo', default_branch: 'main')
    resource = stub(type: 'file', size: 2, content: Base64.encode64('aa'))
    client = mock
    client.stubs(:contents).returns(resource)
    host_instance = host.host_instance
    host_instance.stubs(:api_client).returns(client)

    file = host_instance.file_contents(repository, '.github/dependabot.yml', max_bytes: 1)

    assert_equal 2, file[:size]
    assert_nil file[:content]
  end

  test 'validates uniqueness case-insensitively' do
    Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
    host = Host.new(name: 'github', url: 'https://github2.com', kind: 'github')
    assert_not host.valid?
    assert_includes host.errors[:name], 'has already been taken'
  end
end
