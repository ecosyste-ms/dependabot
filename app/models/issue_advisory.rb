class IssueAdvisory < ApplicationRecord
  belongs_to :issue
  belongs_to :advisory, counter_cache: :issues_count

  validates :issue_id, uniqueness: { scope: :advisory_id }

  after_create :mark_merge_rate_pending
  after_destroy :mark_merge_rate_pending

  def mark_merge_rate_pending
    Advisory.where(id: advisory_id).update_all(merge_rate_pending: true)
  end

  scope :recent, -> { order(created_at: :desc) }
end