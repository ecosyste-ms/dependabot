class NpmPackageRepair
  def self.run(apply: false, output: $stdout)
    invalid = Package.where(ecosystem: "npm").where("name ~ ?", Package::INVALID_NPM_NAME.source)
    links = IssuePackage.where(package_id: invalid.select(:id))
    counts = Hash.new(0)

    Issue.where(id: links.select(:issue_id)).find_each do |issue|
      change = if apply
        issue.with_lock { issue.repair_npm_links(apply: true) }
      else
        issue.repair_npm_links(apply: false)
      end

      if change
        counts[:issues] += 1
        counts[:add] += change[:add].size
        counts[:remove] += change[:remove].size
      else
        counts[:skipped] += 1
      end
      output.puts({ issue_id: issue.id, change: change }.to_json)
    end
    output.puts({ apply: apply, counts: counts }.to_json)
  end
end
