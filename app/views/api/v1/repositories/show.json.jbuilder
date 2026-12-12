json.partial! 'api/v1/repositories/repository', repository: @repository
json.dependabot_config_path @repository.dependabot_config_path
json.dependabot_config @repository.dependabot_config
json.dependabot_config_updated_at @repository.dependabot_config_updated_at
json.issue_labels_count @repository.issue_labels_count.to_h
json.pull_request_labels_count @repository.pull_request_labels_count.to_h

json.issue_author_associations_count @repository.issue_author_associations_count.to_h
json.pull_request_author_associations_count @repository.pull_request_author_associations_count.to_h

json.host @repository.host, partial: 'api/v1/hosts/host', as: :host

json.past_year_issue_labels_count @repository.past_year_issue_labels_count.to_h
json.past_year_pull_request_labels_count @repository.past_year_pull_request_labels_count.to_h

json.past_year_issue_author_associations_count @repository.past_year_issue_author_associations_count.to_h
json.past_year_pull_request_author_associations_count @repository.past_year_pull_request_author_associations_count.to_h

json.maintainers @maintainers do |maintainer, count|
  json.login maintainer
  json.count count
end

json.active_maintainers @active_maintainers do |maintainer, count|
  json.login maintainer
  json.count count
end