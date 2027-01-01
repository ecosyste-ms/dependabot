module OwnerPagination
  def load_owners
    repositories = @host.repositories.without_hidden_owner.where.not(owner: nil)
    grouped = repositories.group(:owner).order(Arel.sql("COUNT(*) DESC"), :owner)
    @pagy, page = pagy(grouped, count: repositories.distinct.count(:owner))
    @owners = page.pluck(:owner, Arel.sql("COUNT(*)"))
  end
end
