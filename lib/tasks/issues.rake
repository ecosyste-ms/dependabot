namespace :issues do
  desc 'Enrich incomplete Dependabot PRs with details from GitHub API'
  task enrich_incomplete: :environment do
    puts "Starting enrichment of incomplete Dependabot PRs..."

    result = Issue.enrich_incomplete_prs

    puts "\nEnrichment complete:"
    puts "  Enriched: #{result[:enriched]}"
    puts "  Failed: #{result[:failed]}"
    puts "  Duration: #{result[:duration]} seconds"
  end
end
