class AddDependabotConfigToRepositories < ActiveRecord::Migration[8.1]
  def change
    add_column :repositories, :dependabot_config, :text
    add_column :repositories, :dependabot_config_path, :string
    add_column :repositories, :dependabot_config_updated_at, :datetime
  end
end
