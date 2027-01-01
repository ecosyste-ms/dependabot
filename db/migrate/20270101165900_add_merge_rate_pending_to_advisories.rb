class AddMergeRatePendingToAdvisories < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :advisories, :merge_rate_pending, :boolean, default: false, null: false
    add_index :advisories, :id, where: "merge_rate_pending", name: "index_advisories_pending_merge_rate", algorithm: :concurrently
  end
end
