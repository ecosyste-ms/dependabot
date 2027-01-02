class Package < ApplicationRecord
  has_many :issue_packages, dependent: :destroy
  has_many :issues, through: :issue_packages
  
  INVALID_NPM_NAME = /[[:space:],`]/
  validates :name, format: { without: INVALID_NPM_NAME }, if: -> { ecosystem == "npm" }, on: :create
  validates :name, presence: true
  validates :ecosystem, presence: true, inclusion: { in: -> { Issue::DEPENDABOT_ECOSYSTEMS.values.uniq }, message: "must be a supported Dependabot ecosystem" }
  validates :name, uniqueness: { scope: :ecosystem }
  
  scope :by_ecosystem, ->(ecosystem) { where(ecosystem: ecosystem) }
  scope :without_metadata, -> { where("LENGTH(metadata::text) = 2") }
  
  after_create_commit :sync_async
  
  def self.enqueue_stale_for_sync(limit: 1000)
    stale_package_ids = without_metadata
                          .or(where(updated_at: ..1.week.ago))
                          .where("ecosystem != 'npm' OR name !~ ?", INVALID_NPM_NAME.source)
                          .order(Arel.sql('RANDOM()'))
                          .limit(limit)
                          .pluck(:id)
    
    # Bulk enqueue jobs - more efficient than individual perform_async calls
    jobs = stale_package_ids.map { |id| [id] }
    SyncPackageWorker.perform_bulk(jobs) if jobs.any?
    
    stale_package_ids.count
  end
  
  # Mapping from GitHub ecosystem names to PURL type names
  # Based on https://github.com/package-url/purl-spec/blob/main/PURL-TYPES.rst
  ECOSYSTEM_TO_PURL_TYPE = {
    'npm' => 'npm',
    'rubygems' => 'gem',
    'pip' => 'pypi',
    'go' => 'golang',
    'maven' => 'maven',
    'gradle' => 'maven',  # Gradle uses Maven format
    'sbt' => 'maven',  # sbt resolves from Maven repositories
    'nuget' => 'nuget',
    'cargo' => 'cargo',
    'docker' => 'docker',
    'hex' => 'hex',
    'packagist' => 'composer',
    'pub' => 'pub',
    'terraform' => 'terraform',
    'actions' => 'githubactions',  # GitHub Actions
    'elm' => 'elm',
    'swift' => 'swift',
    'swiftpm' => 'swift',
    'cocoapods' => 'cocoapods',
    'carthage' => 'carthage',
    'conda' => 'conda',
    'helm' => 'helm',
    'kubernetes' => 'k8s',
    'bazel' => 'bazel',
    'julia' => 'julia',
    'nix' => 'nix'
    # Note: devcontainers, vcpkg, rust-toolchain, submodules, pre-commit have no official PURL type
    # They fall back to ecosystem name via purl_type method
  }.freeze
  
  def to_s
    "#{name} (#{purl_type})"
  end
  
  def purl_type
    ECOSYSTEM_TO_PURL_TYPE[ecosystem] || ecosystem
  end
  
  def purl
    "pkg:#{purl_type}/#{name}"
  end
  
  def to_param
    "#{ecosystem}/#{CGI.escape(name)}"
  end
  
  def fetch_metadata_from_ecosyste_ms
    return {} if ecosystem == "npm" && name.match?(INVALID_NPM_NAME)
    return metadata if metadata.present? && metadata != {}
    
    purl_encoded = CGI.escape(purl)
    url = "https://packages.ecosyste.ms/api/v1/packages/lookup?purl=#{purl_encoded}"
    
    begin
      response = Faraday.get(url)
      if response.success?
        data_array = JSON.parse(response.body)
        # API returns an array, we want the first item
        data = data_array.first || {}
        return {} if data.empty?
        # Update metadata and repository_url if available
        update_columns(
          metadata: data,
          repository_url: data['repository_url'] || repository_url
        )
        
        data
      else
        Rails.logger.warn "Failed to fetch metadata for #{purl}: #{response.status}"
        {}
      end
    rescue => e
      Rails.logger.error "Error fetching metadata for #{purl}: #{e.message}"
      {}
    end
  end
  
  def infer_ecosystem_from_metadata
    return ecosystem if ecosystem.present?
    
    metadata_info = fetch_metadata_from_ecosyste_ms
    
    # Extract ecosystem from the PURL type in the metadata
    if metadata_info['purl']
      purl_parts = metadata_info['purl'].split(':')
      if purl_parts.length >= 2
        purl_type = purl_parts[1]
        
        # Map PURL types back to our ecosystem names
        inferred_ecosystem = case purl_type
        when 'npm' then 'npm'
        when 'pypi' then 'pip'
        when 'gem' then 'rubygems'
        when 'maven' then 'maven'
        when 'cargo' then 'cargo'
        when 'nuget' then 'nuget'
        when 'golang' then 'go'
        when 'composer' then 'packagist'
        when 'github' then 'actions'
        else purl_type
        end
        
        update_column(:ecosystem, inferred_ecosystem) if inferred_ecosystem != ecosystem
        return inferred_ecosystem
      end
    end
    
    ecosystem
  end
  
  def sync_async
    SyncPackageWorker.perform_async(id)
  end
  
  def sync
    fetch_metadata_from_ecosyste_ms
  end
  
  def unique_repositories_count
    # Use cached value if available, otherwise calculate
    if has_attribute?(:unique_repositories_count) && read_attribute(:unique_repositories_count)
      read_attribute(:unique_repositories_count)
    else
      issues.joins(:repository).distinct.count('repositories.id')
    end
  end
  
  def unique_repositories_count_past_30_days
    # Use cached value if available, otherwise calculate
    if has_attribute?(:unique_repositories_count_past_30_days) && read_attribute(:unique_repositories_count_past_30_days)
      read_attribute(:unique_repositories_count_past_30_days)
    else
      issues.joins(:repository, :issue_packages)
            .where(issue_packages: { pr_created_at: 30.days.ago.. })
            .distinct
            .count('repositories.id')
    end
  end
  
  def latest_issue_at
    if has_attribute?(:latest_issue_at) && read_attribute(:latest_issue_at)
      read_attribute(:latest_issue_at)
    else
      issue_packages.maximum(:pr_created_at)
    end
  end

  def open_issues_count
    read_attribute(:open_issues_count) || issue_status_counts['open']
  end

  def merged_issues_count
    read_attribute(:merged_issues_count) || issue_status_counts['merged']
  end

  def closed_issues_count
    read_attribute(:closed_issues_count) || issue_status_counts['closed']
  end

  def update_type_counts
    cached = read_attribute(:update_type_counts)
    return cached if cached.present?
    issue_packages.group(:update_type).count
  end

  ISSUE_STATUSES = %w[open merged closed].freeze

  def adjust_status_count(from_status, to_status)
    return if from_status == to_status
    return unless ISSUE_STATUSES.include?(from_status) && ISSUE_STATUSES.include?(to_status)
    return if read_attribute(:open_issues_count).nil?

    from_col = "#{from_status}_issues_count"
    to_col = "#{to_status}_issues_count"
    Package.where(id: id).update_all(
      "#{from_col} = GREATEST(#{from_col} - 1, 0), #{to_col} = COALESCE(#{to_col}, 0) + 1"
    )
  end

  def issue_status_counts
    @issue_status_counts ||= begin
      counts = issues.group(Arel.sql("CASE WHEN issues.merged_at IS NOT NULL THEN 'merged' WHEN issues.state = 'closed' THEN 'closed' ELSE 'open' END")).count
      { 'open' => 0, 'merged' => 0, 'closed' => 0 }.merge(counts)
    end
  end

  def self.counts_for_packages(ids)
    links = IssuePackage.where(package_id: ids)
    types = Hash.new { |hash, id| hash[id] = {} }
    links.where.not(update_type: nil).group(:package_id, :update_type).count.each do |(id, type), count|
      types[id][type] = count
    end

    rows = links.left_joins(issue: :repository).group(:package_id).pluck(
      :package_id,
      Arel.sql("COUNT(DISTINCT repositories.id)"),
      Arel.sql("COUNT(DISTINCT repositories.id) FILTER (WHERE issue_packages.pr_created_at >= ?)", 30.days.ago),
      Arel.sql("MAX(issue_packages.pr_created_at)"),
      Arel.sql("COUNT(issues.id) FILTER (WHERE issues.merged_at IS NULL AND issues.state IS DISTINCT FROM 'closed')"),
      Arel.sql("COUNT(issues.merged_at)"),
      Arel.sql("COUNT(*) FILTER (WHERE issues.merged_at IS NULL AND issues.state = 'closed')")
    ).to_h { |id, *counts| [id, counts] }

    ids.to_h do |id|
      total, recent, latest, open, merged, closed = rows.fetch(id, [0, 0, nil, 0, 0, 0])
      [id, {
        unique_repositories_count: total,
        unique_repositories_count_past_30_days: recent,
        latest_issue_at: latest,
        open_issues_count: open,
        merged_issues_count: merged,
        closed_issues_count: closed,
        update_type_counts: types[id]
      }]
    end
  end

  def update_unique_repositories_counts!(counts = Package.counts_for_packages([id]).fetch(id))
    @issue_status_counts = nil
    update_columns(counts)
  end

  def advisories
    Advisory.by_package(ecosystem, name)
  end
end
