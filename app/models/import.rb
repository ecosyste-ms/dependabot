class Import < ApplicationRecord
  require 'net/http'
  require 'zlib'
  require 'json'
  
  validates :filename, presence: true, uniqueness: true
  
  def self.filename_for(time, source: :gharchive)
    suffix = source == :opendigger ? '.opendigger' : ''
    "#{time.strftime('%Y-%m-%d')}-#{time.hour}#{suffix}.json.gz"
  end

  def source
    filename.end_with?('.opendigger.json.gz') ? :opendigger : :gharchive
  end

  def url
    base = source == :opendigger ? 'https://gharchive.open-digger.net' : 'http://data.gharchive.org'
    "#{base}/#{filename.sub('.opendigger.json.gz', '.json.gz')}"
  end

  def self.url_for(datetime)
    new(filename: filename_for(datetime)).url
  end

  def datetime
    DateTime.strptime(filename.split('.').first, '%Y-%m-%d-%H')
  end

  def retry!
    self.class.import_hour(datetime, source: source)
  end

  def self.already_imported?(datetime)
    exists?(filename: filename_for(datetime))
  end

  def self.failed_imports_last_24_hours
    where(success: false).where('imported_at >= ?', 24.hours.ago).order(imported_at: :desc)
  end

  def self.import_hour(datetime, source: :gharchive)
    import = find_or_initialize_by(filename: filename_for(datetime, source: source))
    return { success: true, skipped: true } if source == :opendigger && import.success?

    uri = URI(import.url)
    if source == :opendigger
      stats = process_events(GithubEventArchive.download(uri))
    else
      response = Net::HTTP.get_response(uri)
      return { success: false, error: 'HTTP 404' } if response.code == '404'
      response.value
      stats = Zlib::GzipReader.wrap(StringIO.new(response.body)) { |gzip| process_gharchive_data(gzip) }
    end

    Advisory.refresh_pending_merge_rates
    counts = stats.except(:affected_package_ids)
    import.update!(**counts, imported_at: Time.current, success: true, error_message: nil)
    { success: true, **counts }
  rescue => e
    Rails.logger.error "Import failed for #{import.filename}: #{e.message}"
    import.update!(imported_at: Time.current, success: false, error_message: e.message.truncate(5000)) unless import.success?
    { success: false, error: e.message }
  end

  def self.import_range(start_time, end_time)
    results = {
      total_hours: 0,
      successful_imports: 0,
      failed_imports: 0,
      skipped_imports: 0,
      **default_stats
    }
    
    current_time = start_time.beginning_of_hour
    
    while current_time <= end_time
      yield if block_given?
      results[:total_hours] += 1
      hour_str = current_time.strftime('%Y-%m-%d %H:00 UTC')
      
      if already_imported?(current_time)
        puts "⏭️  Skipping #{hour_str} (already imported)"
        results[:skipped_imports] += 1
        results[:successful_imports] += 1
        current_time += 1.hour
        next
      end
      
      puts "📥 Processing #{hour_str}..."
      result = import_hour(current_time)
      
      if result[:success]
        puts "✅ #{hour_str} - Found #{result[:dependabot_count]} Dependabot events"
        results[:successful_imports] += 1
        add_stats_to_totals(results, result)
      else
        puts "❌ #{hour_str} - Failed: #{result[:error]}"
        results[:failed_imports] += 1
      end
      
      current_time += 1.hour
    end
    
    results
  end
  
  def self.sanitize_string(str)
    return nil if str.nil?
    # Remove null bytes that cause PostgreSQL errors
    str.delete("\0")
  end
  
  def self.default_stats
    {
      dependabot_count: 0,
      pr_count: 0,
      comment_count: 0,
      review_count: 0,
      review_comment_count: 0,
      review_thread_count: 0,
      created_count: 0,
      updated_count: 0,
      affected_package_ids: Set.new
    }
  end
  
  def self.add_stats_to_totals(totals, stats)
    default_stats.keys.each do |key|
      if key == :affected_package_ids
        totals[key] ||= Set.new
        totals[key].merge(stats[key] || Set.new)
      else
        totals[key] ||= 0
        totals[key] += stats[key] || 0
      end
    end
  end
  
  EVENT_COUNTERS = {
    'PullRequestEvent' => :pr_count,
    'IssueCommentEvent' => :comment_count,
    'PullRequestReviewEvent' => :review_count,
    'PullRequestReviewCommentEvent' => :review_comment_count,
    'PullRequestReviewThreadEvent' => :review_thread_count
  }.freeze

  def self.process_gharchive_data(data)
    process_events(data.each_line.lazy.map { |line| JSON.parse(line) })
  end

  EVENT_BATCH_SIZE = 25

  def self.process_events(events)
    stats = default_stats
    batch = []
    events.each do |event|
      counter = EVENT_COUNTERS[event['type']]
      next unless counter

      payload = event['payload']
      next unless payload && event.dig('repo', 'name')
      next if counter == :pr_count && !%w[opened closed merged synchronize reopened edited].include?(payload['action'])

      data = counter == :comment_count ? payload['issue'] : payload['pull_request']
      next unless data && data['number'] && data['id']
      next if counter == :comment_count && !data['pull_request']

      author = data.dig('user', 'login')
      branch = data.dig('head', 'ref')
      author ||= 'dependabot[bot]' if branch&.include?('dependabot')
      if !author && !branch
        # Sparse events can refer to a PR opened earlier in this batch.
        save_event_batch(batch, stats) unless batch.empty?
        author = Issue.joins(:repository).where(number: data['number'])
          .where('lower(repositories.full_name) = ?', event['repo']['name'].downcase).pick(:user)
      end
      next unless author&.include?('dependabot')

      stats[:dependabot_count] += 1
      stats[counter] += 1
      batch << [event['repo']['name'], event, data, author]
      save_event_batch(batch, stats) if batch.size == EVENT_BATCH_SIZE
    end
    save_event_batch(batch, stats) unless batch.empty?
    stats
  end

  def self.save_event_batch(batch, stats)
    repositories = repositories_for_batch(batch.map(&:first))
    batch.map! do |name, *args|
      repository = repositories[name.downcase]
      [repository, *args] if repository
    end
    batch.compact!
    results = {}
    until batch.empty?
      missing = {}
      recount = Set.new
      transaction(requires_new: true) do
        while (entry = batch.first)
          repository, event, data, author = entry
          issue = repository.issues.find_or_initialize_by(number: data['number'])
          fresh = issue.new_record?
          issue.uuid = data['id'] if fresh
          apply_event(issue, event, data, repository, author)
          if issue.changed?
            metadata = issue.parse_dependabot_metadata do |url, fetch|
              results.fetch(url) do
                missing[url] = fetch
                nil
              end
            end
            break if missing.any?

            if save_issue_with_metadata(issue, recount, metadata)
              stats[fresh ? :created_count : :updated_count] += 1
            end
          end
          batch.shift
          results.clear
        end
        update_package_counts(recount)
      end
      stats[:affected_package_ids].merge(recount)

      # Retry this event against fresh issue data after the network wait.
      missing.each do |url, fetch|
        results[url] = fetch.call
        break if results[url]
      end
    end
  end

  def self.apply_event(issue, event, data, repository, author)
    attrs = map_github_pr_data(data, repository, author)
    time = attrs[:updated_at] || (Time.iso8601(event['created_at']) if event['created_at'])
    action = event.dig('payload', 'action') if event['type'] == 'PullRequestEvent'

    if attrs[:state].nil?
      case action
      when 'closed', 'merged'
        attrs[:state] = 'closed'
        attrs[:closed_at] = time
        attrs[:merged_at] = time if action == 'merged'
      when 'opened', 'reopened'
        attrs[:state] = 'open'
        attrs[:created_at] = time if action == 'opened' && time
      end
    end

    if issue.persisted? && (!time || time < issue.updated_at)
      attrs = attrs.slice(:title, :body, :node_id, :labels, :created_at, :merged_at).select do |key, _|
        next false if key == :merged_at && issue.state != 'closed'

        issue[key].blank? || (key == :created_at && issue.title.blank?)
      end
    else
      attrs[:state] ||= 'open' if issue.new_record?
      attrs[:closed_at] = nil if attrs[:state] == 'open'
      attrs[:created_at] ||= time if issue.new_record? && time
      attrs[:updated_at] = time if time && attrs[:state]
    end
    issue.assign_attributes(attrs)
  end

  def self.map_github_pr_data(pr_data, repository, actor_login = nil)
    # Support both old format (full data) and new format (minimal data)
    # Old format has pr_data['user'], new format requires actor_login parameter
    user_login = pr_data['user'] ? pr_data['user']['login'] : actor_login

    attrs = {
      number: pr_data['number'],
      user: sanitize_string(user_login),
      pull_request: true,
      host_id: repository.host_id
    }

    # Optional fields that may not be present in new GHArchive format
    attrs[:node_id] = pr_data['node_id'] if pr_data['node_id']
    attrs[:title] = sanitize_string(pr_data['title']) if pr_data['title']
    attrs[:body] = sanitize_string(pr_data['body']) if pr_data['body']
    attrs[:state] = pr_data['state'] if pr_data['state']
    attrs[:locked] = pr_data['locked'] if pr_data.key?('locked')
    attrs[:comments_count] = pr_data['comments'] if pr_data['comments']
    attrs[:created_at] = Time.parse(pr_data['created_at']) if pr_data['created_at']
    attrs[:updated_at] = Time.parse(pr_data['updated_at']) if pr_data['updated_at']
    attrs[:closed_at] = Time.parse(pr_data['closed_at']) if pr_data['closed_at']
    attrs[:labels] = (pr_data['labels'] || []).map { |l| sanitize_string(l['name']) } if pr_data['labels']
    attrs[:assignees] = (pr_data['assignees'] || []).map { |a| sanitize_string(a['login']) } if pr_data['assignees']
    attrs[:author_association] = sanitize_string(pr_data['author_association']) if pr_data['author_association']
    attrs[:state_reason] = sanitize_string(pr_data['state_reason']) if pr_data['state_reason']
    merged_at = pr_data['merged_at'] || pr_data.dig('pull_request', 'merged_at')
    attrs[:merged_at] = Time.parse(merged_at) if merged_at
    attrs[:merged_by] = sanitize_string(pr_data['merged_by']&.dig('login')) if pr_data['merged_by']
    attrs[:closed_by] = sanitize_string(pr_data['closed_by']&.dig('login')) if pr_data['closed_by']
    attrs[:draft] = pr_data['draft'] if pr_data.key?('draft')
    attrs[:mergeable] = pr_data['mergeable'] if pr_data.key?('mergeable')
    attrs[:mergeable_state] = sanitize_string(pr_data['mergeable_state']) if pr_data['mergeable_state']
    attrs[:rebaseable] = pr_data['rebaseable'] if pr_data.key?('rebaseable')
    attrs[:review_comments_count] = pr_data['review_comments'] if pr_data['review_comments']
    attrs[:commits_count] = pr_data['commits'] if pr_data['commits']
    attrs[:additions] = pr_data['additions'] if pr_data['additions']
    attrs[:deletions] = pr_data['deletions'] if pr_data['deletions']
    attrs[:changed_files] = pr_data['changed_files'] if pr_data['changed_files']

    attrs
  end
  
  def self.save_issue_with_metadata(issue, recount = nil, metadata = issue.parse_dependabot_metadata)
    issue.time_to_close = issue.closed_at && issue.created_at && issue.closed_at - issue.created_at
    
    begin
      affected_package_ids = Issue.transaction(requires_new: true) do
        raise ActiveRecord::Rollback unless issue.save(touch: false)

        issue.update_dependabot_metadata(recount: recount, metadata: metadata)
      end
      return false unless affected_package_ids

      recount&.merge(affected_package_ids)
      true
    rescue ActiveRecord::RecordNotUnique, PG::UniqueViolation => e
      # Handle unique constraint violations
      if e.message.include?('index_issues_on_repository_id_and_number_unique')
        Rails.logger.warn "Duplicate issue found for repository #{issue.repository_id}, number #{issue.number}. UUID: #{issue.uuid}. Skipping."
        return false
      elsif e.message.include?('index_issues_on_uuid')
        Rails.logger.warn "Duplicate UUID #{issue.uuid} found. This UUID already exists in the database. Skipping."
        return false
      else
        # Re-raise if it's a different constraint violation
        raise e
      end
    end
  end
  
  def self.repositories_for_batch(names)
    github_host = Host.find_by(name: 'GitHub')
    return {} unless github_host

    names = names.uniq(&:downcase).select { |name| name.include?('/') }
    owners = names.map { |name| name.split('/', 2).first.downcase }.uniq
    hidden = github_host.owners.hidden.where('lower(login) IN (?)', owners).pluck(:login).map(&:downcase).to_set
    names.reject! { |name| hidden.include?(name.split('/', 2).first.downcase) }

    existing = Repository.where(host: github_host).where('lower(full_name) IN (?)', names.map(&:downcase))
      .index_by { |repo| repo.full_name.downcase }
    names.each do |name|
      existing[name.downcase] ||= create_repository(github_host, name)
    end
    existing
  end

  def self.create_repository(github_host, repo_name)
    owner_name = repo_name.split('/', 2).first
    begin
      Repository.create!(
        full_name: repo_name,
        host: github_host,
        owner: owner_name
      )
    rescue ActiveRecord::RecordNotUnique
      # Handle race condition - find the existing record
      Repository.find_by('lower(full_name) = ? AND host_id = ?', repo_name.downcase, github_host.id)
    rescue => e
      Rails.logger.error "Failed to find/create repository #{repo_name}: #{e.message}"
      nil
    end
  end
  
  def self.update_package_counts(affected_package_ids)
    return unless affected_package_ids&.any?
    
    Package.where(id: affected_package_ids.to_a).find_in_batches(batch_size: 100) do |packages|
      counts = Package.counts_for_packages(packages.map(&:id))
      packages.each { |package| package.update_unique_repositories_counts!(counts.fetch(package.id)) }
    end
  end
end
