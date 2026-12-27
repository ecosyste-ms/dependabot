class NpmPackageRepair
  def self.run(apply: false, output: $stdout)
    invalid_ids = Package.where(ecosystem: "npm").where("name ~ ?", Package::INVALID_NPM_NAME.source).pluck(:id)
    issue_ids = IssuePackage.where(package_id: invalid_ids).distinct.order(:issue_id).pluck(:issue_id)
    counts = Hash.new(0)
    skips = Hash.new(0)

    issue_ids.each_slice(500) do |ids|
      recount = Set.new
      Issue.where(id: ids).order(:id).each do |issue|
        begin
          change = process(issue, apply, recount)
        rescue StandardError => e
          counts[:errors] += 1
          output.puts({ issue_id: issue.id, error: e.message }.to_json)
          next
        end

        if change[:skip]
          counts[:skipped] += 1
          skips[change[:skip]] += 1
        else
          counts[:issues] += 1
          counts[:add] += change[:add].size
          counts[:remove] += change[:remove].size
        end
        output.puts({ issue_id: issue.id, change: change }.to_json)
      end

      Package.where(id: recount.to_a).find_each do |package|
        package.update_unique_repositories_counts!
      rescue StandardError => e
        counts[:errors] += 1
        output.puts({ package_id: package.id, error: e.message }.to_json)
      end
    end
    output.puts({ apply: apply, counts: counts, skips: skips }.to_json)
    raise "#{counts[:errors]} npm repair errors" if counts[:errors].positive?
  end

  def self.process(issue, apply, recount)
    return issue.repair_npm_links(apply: false, recount: nil) unless apply

    affected = Set.new
    result = issue.with_lock(requires_new: true) { issue.repair_npm_links(apply: true, recount: affected) }
    recount.merge(affected)
    result
  end
end
