require "test_helper"
require "rake"

class NpmPackageRepairTest < ActiveSupport::TestCase
  setup do
    host = Host.create!(name: "forge.test", url: "https://forge.test", kind: "github")
    repo = Repository.create!(host: host, full_name: "owner/repo", owner: "owner")
    @issue = Issue.create!(host: host, repository: repo, user: "dependabot[bot]", state: "open",
                          number: 1, labels: ["dependencies"], title: "Bump form-data, node-sass and sass-loader")
    Package.insert_all!([{ name: "form-data, node-sass", ecosystem: "npm" }])
    @bad = Package.find_by!(name: "form-data, node-sass")
    @issue.issue_packages.create!(package: @bad)
    @keep = @issue.issue_packages.create!(package: Package.create!(name: "sass-loader", ecosystem: "npm"))
  end

  test "previews changes without writes, applies once and preserves good links" do
    output = StringIO.new
    assert_no_difference ["Package.count", "IssuePackage.count", "SyncPackageWorker.jobs.size"] do
      NpmPackageRepair.run(output: output)
    end
    assert_equal %w[form-data node-sass], JSON.parse(output.string.lines.first).dig("change", "add")
    assert_nil @issue.reload.dependency_metadata

    NpmPackageRepair.run(apply: true, output: StringIO.new)
    names = %w[form-data node-sass sass-loader]
    assert_equal names, @issue.reload.packages.pluck(:name).sort
    assert_equal names, @issue.dependency_metadata.fetch("packages").pluck("name")
    assert_equal 0, @bad.reload.issues_count
    assert @keep.reload.persisted?
    assert_no_difference ["Package.count", "IssuePackage.count", "SyncPackageWorker.jobs.size"] do
      NpmPackageRepair.run(apply: true, output: StringIO.new)
    end
  end

  test "skips a reparse that loses a valid association" do
    @issue.update!(title: "Bump form-data and node-sass")
    NpmPackageRepair.run(apply: true, output: StringIO.new)
    assert_equal [@bad.id, @keep.package_id].sort, @issue.reload.package_ids.sort
    assert_nil @issue.dependency_metadata
  end

  test "reports unsafe parses without changing links" do
    {
      "Bump form-data and node-sass from 1 to 2" => "ambiguous_title",
      "Bump form-data, node-sass and sass-loader from 1 to 2" => "ambiguous_title",
      "Bump form-data, 1.2 and sass-loader" => "invalid_name",
      "Bump form-data, form-data and sass-loader" => "duplicate_names",
      "Bump unrelated and sass-loader" => "unmatched_names"
    }.each do |title, reason|
      @issue.update!(title: title)
      assert_skip reason
    end

    @issue.update!(labels: ["ruby"], title: "Bump form-data, node-sass and sass-loader")
    assert_skip "wrong_ecosystem"
    @issue.issue_packages.create!(package: Package.create!(ecosystem: "rubygems", name: "rails"))
    assert_skip "mixed_ecosystems"
  end

  test "requires a complete group table and matching version" do
    @bad.update_column(:name, "`5.0.2`")
    @issue.update!(title: "Bump the frontend group with 2 updates", body: <<~BODY)
      | Package | From | To |
      | --- | --- | --- |
      | sass-loader | `1` | `2` |
    BODY
    assert_skip "incomplete_group"
    @issue.update!(body: @issue.body + "| vite | `4.0.1` | `5.0.1` |\n")
    assert_skip "unmatched_group_value"
    @issue.update!(body: @issue.body.sub("5.0.1", "5.0.2"))
    NpmPackageRepair.run(apply: true, output: StringIO.new)
    assert_equal %w[sass-loader vite], @issue.reload.packages.pluck(:name).sort
  end

  test "rolls back incomplete replacements and continues before reporting failure" do
    later = copy_issue
    form = Package.create!(name: "form-data", ecosystem: "npm")
    node = Package.create!(name: "node-sass", ecosystem: "npm")
    Package.stubs(:find_or_create_by!).returns(form, form, form, node)
    output = StringIO.new
    assert_raises(RuntimeError) { NpmPackageRepair.run(apply: true, output: output) }

    rows = output.string.lines.map { |line| JSON.parse(line) }
    assert_match(/Incomplete repair/, rows.first.fetch("error"))
    assert_equal 1, rows.last.dig("counts", "errors")
    assert_equal 1, rows.last.dig("counts", "issues")
    assert_equal [@bad.id, @keep.package_id].sort, @issue.reload.package_ids.sort
    assert_nil @issue.dependency_metadata
    assert_equal %w[form-data node-sass sass-loader], later.reload.packages.pluck(:name).sort
  end

  test "recounts shared packages once in the batch and keeps the counter cache" do
    copy_issue
    Package.any_instance.expects(:update_unique_repositories_counts!).times(3)
    NpmPackageRepair.run(apply: true, output: StringIO.new)
    assert_equal 0, @bad.reload.issues_count
    assert_equal 2, Package.find_by!(name: "node-sass").issues_count
  end

  test "a rolled back npm package never queues a sync" do
    assert_no_difference "SyncPackageWorker.jobs.size" do
      Package.transaction(requires_new: true) do
        Package.create!(name: "never-committed", ecosystem: "npm")
        raise ActiveRecord::Rollback
      end
    end
  end

  test "the rake task only writes with APPLY=1" do
    previous = ENV["APPLY"]
    Rails.application.load_tasks unless Rake::Task.task_defined?("packages:repair_npm_links")
    task = Rake::Task["packages:repair_npm_links"]
    [nil, "0", "true"].each do |flag|
      ENV["APPLY"] = flag
      capture_io { task.execute }
      assert_includes @issue.reload.package_ids, @bad.id
    end

    ENV["APPLY"] = "1"
    capture_io { task.execute }
    assert_not_includes @issue.reload.package_ids, @bad.id
  ensure
    ENV["APPLY"] = previous
  end

  def copy_issue
    @issue.dup.tap do |copy|
      copy.update!(number: 2)
      copy.issue_packages.create!(package: @bad)
      copy.issue_packages.create!(package: @keep.package)
    end
  end

  def assert_skip(reason)
    output = StringIO.new
    NpmPackageRepair.run(apply: true, output: output)
    assert_equal reason, JSON.parse(output.string.lines.first).dig("change", "skip")
    assert_equal 1, JSON.parse(output.string.lines.last).dig("skips", reason)
    assert_includes @issue.reload.package_ids, @bad.id
    assert_nil @issue.dependency_metadata
  end
end
