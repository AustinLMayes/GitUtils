namespace :train do
  desc "Start a train off of a specified branch"
  task start: :before do |task, args|
    branch = args.extras[0]
    error "Branch name is required" if branch.nil?
    num = GitHub.get_pr_number(branch, only_mine: false)
    error "No PR found for branch #{branch}" if num.nil?
    repo = Git.repo_name_with_org
    # Stop at the first failure. The rest only make sense against a PR that is actually in the
    # train, and firing them anyway is how a half-started train looks started.
    next unless train("pr", "add", branch, repo, num)
    next unless train("pr", "unpause", repo, num)
  end
end
