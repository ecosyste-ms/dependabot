class Export < ApplicationRecord
  validates_presence_of :date, :bucket_name, :issues_count

  def download_url
    "https://data.ecosyste.ms/dependabot-#{date}.tar.gz"
  end

  def latest?
    self == Export.order("date DESC").first
  end
end
