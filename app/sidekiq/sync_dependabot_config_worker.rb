class SyncDependabotConfigWorker
  include Sidekiq::Worker

  def perform(repository_id)
    Repository.find_by_id(repository_id)&.sync_dependabot_config
  end
end
