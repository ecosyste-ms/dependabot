class Repository < ApplicationRecord
  DEPENDABOT_CONFIG_PATHS = %w[.github/dependabot.yml .github/dependabot.yaml].freeze
  DEPENDABOT_CONFIG_MAX_BYTES = 64.kilobytes

  def self.sortable_columns
    {
      'issues_count' => 'issues_count',
      'pull_requests_count' => 'pull_requests_count',
      'merged_pull_requests_count' => 'merged_pull_requests_count',
      'avg_time_to_close_pull_request' => 'avg_time_to_close_pull_request',
      'avg_time_to_close_issue' => 'avg_time_to_close_issue',
      'created_at' => 'created_at',
      'updated_at' => 'updated_at',
      'full_name' => 'full_name',
    }
  end

  belongs_to :host

  has_many :issues, dependent: :destroy

  validates :full_name, presence: true

  after_create :sync_repository_async

  scope :active, -> { where(status: nil) }
  scope :without_hidden_owner, -> {
    where(<<~SQL.squish)
      NOT EXISTS (
        SELECT 1
        FROM owners
        WHERE owners.host_id = repositories.host_id
          AND lower(owners.login) = lower(repositories.owner)
          AND owners.hidden = TRUE
      )
    SQL
  }
  scope :visible, -> { active.without_hidden_owner.where.not(last_synced_at: nil) }
  scope :created_after, ->(date) { where('created_at > ?', date) }
  scope :updated_after, ->(date) { where('updated_at > ?', date) }
  scope :owner, ->(owner) { where(owner: owner) }
  scope :fork, -> { where(fork: true) }
  scope :not_fork, -> { where(fork: false) }
  scope :archived, -> { where(archived: true) }
  scope :not_archived, -> { where(archived: false) }
  scope :without_metadata, -> { where("LENGTH(metadata::text) = 2") }

  def self.sync_least_recently_synced
    Repository.active.order('last_synced_at ASC').limit(3000).each(&:sync_repository_async)
  end
  
  def self.enqueue_stale_for_sync(limit: 1000)
    stale_repository_ids = active
                             .where(last_synced_at: ..1.week.ago)
                             .or(active.where(last_synced_at: nil))
                             .order(Arel.sql('RANDOM()'))
                             .limit(limit)
                             .pluck(:id)
    
    # Bulk enqueue jobs - more efficient than individual perform_async calls
    jobs = stale_repository_ids.map { |id| [id] }
    SyncRepositoryWorker.perform_bulk(jobs) if jobs.any?
    
    stale_repository_ids.count
  end

  def to_s
    full_name
  end

  def to_param
    full_name
  end

  def subgroups
    return [] if full_name.split('/').size < 3
    full_name.split('/')[1..-2]
  end

  def project_slug
    full_name.split('/').last
  end

  def project_name
    full_name.split('/')[1..-1].join('/')
  end

  def owner
    read_attribute(:owner) || full_name.split('/').first
  end

  def owner_record
    return nil if owner.blank?
    host.owners.find_by('lower(login) = ?', owner.downcase)
  end

  def owner_hidden?
    return false if owner.blank?
    owner_record&.hidden? == true
  end

  def sync_details
    return if owner_hidden?

    conn = Faraday.new(repos_api_url) do |f|
      f.request :json
      f.request :retry
      f.response :json
      f.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    response = conn.get
    if response.status == 404
      self.status = 'not_found'
      self.save
      return
    end
    return if response.status != 200
    json = response.body
    return unless json.is_a?(Hash)

    # Store all metadata from repos.ecosyste.ms
    self.metadata = json
    self.owner = json['owner']
    self.status = json['status']
    self.default_branch = json['default_branch']
    self.fork = json['fork'] == true
    self.archived = json['archived'] == true
    self.last_synced_at = Time.now
    self.save    
  end

  def sync_dependabot_config
    return unless host.kind.to_s.casecmp?('github') && default_branch.present?

    config = nil
    host_instance = host.host_instance

    DEPENDABOT_CONFIG_PATHS.each do |path|
      file = host_instance.file_contents(self, path, max_bytes: DEPENDABOT_CONFIG_MAX_BYTES)
      next unless file

      unless file[:content].nil?
        body = file[:content].dup.force_encoding(Encoding::UTF_8)
        config = [path, body] if body.valid_encoding?
      end
      break
    end

    self.dependabot_config_path = config&.first
    self.dependabot_config = config&.last
    self.dependabot_config_updated_at = Time.current
    save
  rescue *(Hosts::Github::IGNORABLE_EXCEPTIONS - [Octokit::Unauthorized]), Faraday::TimeoutError, Faraday::ConnectionFailed
    # A transient failure leaves the stored config unchanged; errors that
    # Sidekiq should retry, like rate limiting or a revoked token, propagate.
    # Octokit::Unauthorized is excluded from the ignorable list here because a
    # revoked token should fail the job rather than silently skip every sync.
  end

  def repos_url
    "https://repos.ecosyste.ms/hosts/#{host.name}/repositories/#{full_name}"
  end

  def repos_api_url
    "https://repos.ecosyste.ms/api/v1/hosts/#{host.name}/repositories/#{full_name}"
  end

  def html_url
    "#{host.url}/#{full_name}"
  end

  def issue_labels_count
    issues.where(pull_request: false).pluck(:labels).flatten.compact.group_by(&:itself).map{|k,v| [k, v.count]}.to_h.sort_by{|k,v| -v}
  end

  def pull_request_labels_count
    issues.where(pull_request: true).pluck(:labels).flatten.compact.group_by(&:itself).map{|k,v| [k, v.count]}.to_h.sort_by{|k,v| -v}
  end

  def past_year_issue_labels_count
    issues.where(pull_request: false).past_year.pluck(:labels).flatten.compact.group_by(&:itself).map{|k,v| [k, v.count]}.to_h.sort_by{|k,v| -v}
  end

  def past_year_pull_request_labels_count
    issues.where(pull_request: true).past_year.pluck(:labels).flatten.compact.group_by(&:itself).map{|k,v| [k, v.count]}.to_h.sort_by{|k,v| -v}
  end

  def issue_author_associations_count
    issues.where(pull_request: false).with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def pull_request_author_associations_count
    issues.where(pull_request: true).with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def past_year_issue_author_associations_count
    issues.where(pull_request: false).past_year.with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def past_year_pull_request_author_associations_count
    issues.where(pull_request: true).past_year.with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def issue_authors
    issues.where(pull_request: false).group(:user).count.sort_by{|k,v| -v }
  end

  def pull_request_authors
    issues.where(pull_request: true).group(:user).count.sort_by{|k,v| -v }
  end

  def past_year_issue_authors
    issues.where(pull_request: false).past_year.group(:user).count.sort_by{|k,v| -v }
  end

  def past_year_pull_request_authors
    issues.where(pull_request: true).past_year.group(:user).count.sort_by{|k,v| -v }
  end

  def sync_issues
    host.host_instance.load_issues(self) do |data|
      data.each do |issue|
        i = issues.find_or_create_by(uuid: issue[:uuid])
        i.assign_attributes issue
        i.parse_dependabot_metadata
        i.time_to_close = i.closed_at - i.created_at if i.closed_at.present?
        i.host_id = host.id
        i.save(touch: false)
      end
    end

    self.pull_requests_count = issues.where(pull_request: true).count

    self.avg_time_to_close_issue = issues.where(pull_request: false).average(:time_to_close)
    self.avg_time_to_close_pull_request = issues.where(pull_request: true).average(:time_to_close)
    self.issues_closed_count = issues.where(pull_request: false, state: 'closed').count
    self.pull_requests_closed_count = issues.where(pull_request: true, state: 'closed').count
    self.pull_request_authors_count = issues.where(pull_request: true).distinct.count(:user)
    self.issue_authors_count = issues.where(pull_request: false).distinct.count(:user)
    self.avg_comments_per_issue = issues.where(pull_request: false).average(:comments_count)
    self.avg_comments_per_pull_request = issues.where(pull_request: true).average(:comments_count)
    self.bot_issues_count = issues.where(pull_request: false).bot.count
    self.bot_pull_requests_count = issues.where(pull_request: true).bot.count
    self.merged_pull_requests_count = issues.where(pull_request: true).merged.count

    self.past_year_issues_count = issues.where(pull_request: false).past_year.count
    self.past_year_pull_requests_count = issues.where(pull_request: true).past_year.count

    self.past_year_avg_time_to_close_issue = issues.where(pull_request: false).past_year.average(:time_to_close)
    self.past_year_avg_time_to_close_pull_request = issues.where(pull_request: true).past_year.average(:time_to_close)
    self.past_year_issues_closed_count = issues.where(pull_request: false, state: 'closed').past_year.count
    self.past_year_pull_requests_closed_count = issues.where(pull_request: true, state: 'closed').past_year.count
    self.past_year_pull_request_authors_count = issues.where(pull_request: true).past_year.distinct.count(:user)
    self.past_year_issue_authors_count = issues.where(pull_request: false).past_year.distinct.count(:user)
    self.past_year_avg_comments_per_issue = issues.where(pull_request: false).past_year.average(:comments_count)
    self.past_year_avg_comments_per_pull_request = issues.where(pull_request: true).past_year.average(:comments_count)
    self.past_year_bot_issues_count = issues.where(pull_request: false).past_year.bot.count
    self.past_year_bot_pull_requests_count = issues.where(pull_request: true).past_year.bot.count
    self.past_year_merged_pull_requests_count = issues.where(pull_request: true).past_year.merged.count

    self.last_synced_at = Time.now
    self.status = nil
    self.save
  rescue
    self.status = 'error'
    self.last_synced_at = Time.now
    self.save
  end

  def latest_issue_number
    issues.maximum(:number)
  end
  
  def sync_repository_async
    return if owner_hidden?

    SyncRepositoryWorker.perform_async(id)
  end
  
  def sync
    return if owner_hidden?

    sync_details
    SyncDependabotConfigWorker.perform_async(id)
  end
  
  def avatar_url
    "https://github.com/#{owner}.png"
  end
end
