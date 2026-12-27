require "test_helper"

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
end
