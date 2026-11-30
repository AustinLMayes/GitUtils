# Source-commit -> { commit:, branch:, title:, description: }. First whitespace-token of
# the subject becomes the sub-branch suffix; the rest becomes the PR title.
def plan_stacked_entry(commit)
  msg = Git.commit_message(commit)
  subject = msg[:title].to_s.strip
  body = msg[:body].to_s
  parts = subject.split(/\s+/, 2)
  first_token = parts[0].to_s
  rest = parts[1].to_s.strip
  if first_token.empty? || rest.empty?
    error "Commit #{commit[0, 10]} has subject #{subject.inspect}; expected `<first-token> <rest>` (e.g. `ab/lol Some change`)"
  end
  branch = "stacks/austin/#{first_token}"
  { commit: commit, branch: branch, title: rest, description: body.strip, subject: subject, label: first_token }
end

def stack_plan_problems(plan)
  problems = plan.group_by { |entry| entry[:label] }.filter_map do |label, entries|
    next if entries.length < 2
    "#{entries.length} commits share the first token `#{label}` and would push over each other on #{entries.first[:branch]}: #{entries.map { |e| e[:commit][0, 10] }.join(", ")}"
  end
  plan.reject { |entry| entry[:label].include?("/") }.each do |entry|
    problems << "#{entry[:commit][0, 10]} #{entry[:subject].inspect} doesn't start with a `<label>/` token"
  end
  sole = plan.filter_map do |entry|
    ids = Linear.issue_ids(entry[:subject], entry[:description])
    [ids.first, entry] if ids.length == 1
  end
  sole.group_by(&:first).each do |id, pairs|
    next if pairs.length < 2
    problems << "#{id} is the only Linear id on #{pairs.length} commits (#{pairs.map { |_, e| e[:commit][0, 10] }.join(", ")}), so the first merge closes it. Give each commit its own child issue"
  end
  problems
end

def validate_stack_plan(plan)
  problems = stack_plan_problems(plan)
  return if problems.empty?
  problems.each { |problem| warning problem }
  error "Not pushing this stack until the subjects are fixed (`git rebase -i`, reword)"
end

# Subjects that read like a repair of something rather than a change to something. Deliberately
# broad; a match alone never warns — it has to also point at an ancestor in the same stack.
DEFECT_SUBJECT_PATTERN = /\A(?:fix|hotfix|repair|correct|revert|undo|stop|prevent|resolve|patch|restore|unbreak|guard|no longer|don'?t)(?:s|es|ed)?\b/i

def commit_file_list(commit)
  Git.capture("diff-tree", "--no-commit-id", "--name-only", "-r", commit).split("\n").map(&:strip).reject(&:empty?)
end

# `strings/legacy-codes` and `strings/generic-links` are the same subject area and the label's
# first segment is the only thing that says so — #7292 repaired the commit below it while sharing
# not one file with it, so file overlap on its own would have missed the case this check exists for.
def label_namespace(label)
  label.to_s.split("/").first.to_s
end

# These name the KIND of change, not the area it touches, so two of them in one stack say nothing
# about whether either repairs the other. Measured over cubecraft production: 12 real `fix/*` runs,
# 60 commit pairs, zero shared files — every one an independent pre-existing fix that belongs
# stacked. Without this the check fires ~28 times on one 8-commit `fix/*` stack and gets ignored.
GENERIC_LABEL_NAMESPACES = %w[fix fixes hotfix chore clean cleanup misc wip nit tmp revert].freeze

def topical_namespace?(label)
  ns = label_namespace(label)
  !ns.empty? && !GENERIC_LABEL_NAMESPACES.include?(ns.downcase)
end

# P1 (cube-commit-testing): a fix for a defect introduced by commit N lands at or before N, amended
# in — not stacked on top of it. #7292 is the case: its repair sat in review above the commit whose
# breakage it fixed, and that breakage reached production alone.
def downstream_fix_findings(plan)
  files = plan.to_h { |entry| [entry[:commit], commit_file_list(entry[:commit])] }
  plan.each_with_index.filter_map do |entry, index|
    ancestors = plan[0...index]
    next if ancestors.empty?
    autosquash = entry[:label].to_s.match?(/\A(?:fixup|squash)!\z/i)
    next unless autosquash || entry[:title].to_s.match?(DEFECT_SUBJECT_PATTERN)
    targets = ancestors.filter_map do |ancestor|
      reasons = []
      shared = files[entry[:commit]] & files[ancestor[:commit]]
      reasons << "shares #{shared.length} changed file(s): #{shared.first(3).join(", ")}" unless shared.empty?
      if autosquash
        named = entry[:title].to_s.start_with?(ancestor[:label].to_s) ||
                entry[:title].to_s.strip == ancestor[:title].to_s.strip
        reasons << "named by the autosquash subject" if named
      elsif topical_namespace?(entry[:label]) && label_namespace(entry[:label]) == label_namespace(ancestor[:label])
        reasons << "same label namespace `#{label_namespace(entry[:label])}/`"
      end
      reasons.empty? ? nil : { entry: ancestor, reasons: reasons }
    end
    next if targets.empty? && !autosquash
    { entry: entry, targets: targets, autosquash: autosquash }
  end
end

def report_stack_ordering(findings)
  return if findings.empty?
  warning "Stack ordering: #{findings.length} commit(s) look like a fix for something BELOW them in this stack."
  findings.each do |finding|
    entry = finding[:entry]
    warning "  #{entry[:commit][0, 10]} #{entry[:subject]}"
    if finding[:autosquash]
      warning "    `#{entry[:label]}` is an autosquash marker — this run will push it as #{entry[:branch]} and open a PR for it"
    end
    finding[:targets].each do |target|
      warning "    over #{target[:entry][:commit][0, 10]} #{target[:entry][:subject]}"
      target[:reasons].each { |reason| warning "         #{reason}" }
    end
    next if finding[:targets].empty?
    warning "    A fix for a defect introduced by commit N lands at or before N: `gamend #{finding[:targets].last[:entry][:commit][0, 10]}`,"
    warning "    or slot it in BELOW that commit if it stands alone. Stacked above, it ships after the breakage does."
  end
end

def adoptable_prs
  result = GitHub.gh("pr", "list", "--repo", Git.repo_name_with_org, "--author", "@me", "--state", "open", "--limit", "200",
                     "--json", "number,title,body,headRefName,isCrossRepository", stderr: :discard)
  prs = result.ok? ? JSON.parse(result.out) : []
  # a source branch would be force-pushed down to one of its own commits
  prs.select { |pr| !pr["isCrossRepository"] && pr["headRefName"].match?(%r{\Aaustin/(?![su]/)}) }
end

# GitHub can't move a PR to another head, so we stack on its branch instead. Found by Linear id
# every run, not remembered, so a re-run lands on the same head and opens no stacks/austin twin.
def adopt_existing_prs(plan, report: true)
  prs = nil
  claims = plan.filter_map do |entry|
    next if GitHub.open_pr_number(entry[:branch])
    others = (plan - [entry]).flat_map { |e| Linear.issue_ids(e[:subject], e[:description]) }
    ids = Linear.issue_ids(entry[:subject], entry[:description]) - others
    next if ids.empty?
    prs ||= adoptable_prs
    matches = prs.select { |pr| Linear.issue_ids(pr["title"], pr["body"]).intersect?(ids) }
    next [entry, matches.first] if matches.length == 1
    warning "#{matches.length} open PRs of yours carry #{ids.join(", ")}#{matches.map { |pr| " ##{pr["number"]}" }.join}; opening #{entry[:branch]} for #{entry[:subject]}" if report
    nil
  end
  claims.group_by { |_, pr| pr["number"] }.each do |number, pairs|
    if pairs.length > 1
      warning "##{number} carries the ids of #{pairs.length} commits; adopting it for none of them" if report
      next
    end
    entry, pr = pairs.first
    info "Adopting ##{number} on #{pr["headRefName"]} for #{entry[:subject]}" if report
    entry[:branch] = pr["headRefName"]
    entry[:adopted] = true
  end
  plan
end

def train_of(pr_number)
  @train_rows ||= begin
    JSON.parse(Ax.call("pr", "list", "--json", stderr: :discard)&.out.to_s)
  rescue JSON::ParserError
    []
  end
  @train_rows.find { |row| row["repo"] == Git.repo_name_with_org && row["number"] == pr_number }&.dig("train")
end

def sync_stacked_pr(entry, base)
  branch = entry[:branch]
  pr_number = GitHub.open_pr_number(branch)
  if pr_number.nil?
    created = GitHub.make_pr(entry[:title], base: base, head: branch, body: entry[:description], draft: true)
    return created.nil? ? nil : created.to_i
  end
  unless GitHub.gh("pr", "edit", pr_number.to_s, "--repo", Git.repo_name_with_org,
                   "--title", entry[:title], "--body", entry[:description], stderr: :discard).ok?
    warning "Failed to sync PR ##{pr_number} title/body via gh pr edit"
  end
  pr_number
end

# GitHub refuses a base change on a PR inside one of its stacks, and it moves the bases itself as
# the stack merges. So only a real disagreement gets touched, and the stack is taken apart first.
def reconcile_stacked_bases(expected_bases, states)
  wrong = expected_bases.select { |n, base| states[n] && states[n]["baseRefName"] != base }
  return if wrong.empty?
  wrong.keys.filter_map { |n| states[n].dig("stack", "number") }.uniq.each do |stack|
    info "Unstacking GitHub stack ##{stack} to retarget ##{wrong.keys.join(", #")}"
    unless GitHub.stream("stack", "unstack", stack.to_s)
      warning "gh stack unstack #{stack} failed"
      next
    end
    states.each_value { |s| s["stack"] = nil if s.dig("stack", "number") == stack }
  end
  wrong.each do |n, base|
    info "Retargeting ##{n} onto #{base}"
    next if GitHub.gh("pr", "edit", n.to_s, "--repo", Git.repo_name_with_org, "--base", base, stderr: :discard).ok?
    warning "Failed to retarget PR ##{n} onto #{base}"
  end
end

def already_in_base?(commit, base)
  return true if Git.stream(nil, "merge-base", "--is-ancestor", commit, "origin/#{base}")
  Git.capture("cherry", "origin/#{base}", commit, "#{commit}^").start_with?("-")
end

# GitHub rebases the rest of a stack itself when the bottom PR merges, and repoclean rebases the
# source branch; both change the sha and neither changes the patch. Pushing on a sha mismatch alone
# undid GitHub's rebase every run. Same patch on the same parent is the same branch; the parent
# check is what catches a reorder, where every patch survives and the chain still changed.
def matching_remote_sha(branch, commit, parent)
  remote = GitHub.remote_sha(branch)
  return nil if remote.nil?
  return remote if remote == commit
  return nil unless Git.ok?(nil, "fetch", "-q", "origin", branch, stderr: :discard)
  remote_parent = Git.capture("rev-parse", "FETCH_HEAD^").strip
  remote_parent == (parent || Git.capture("rev-parse", "#{commit}^").strip) && patch_id("FETCH_HEAD") == patch_id(commit) ? remote : nil
end

def patch_id(rev)
  diff = Git.capture("diff-tree", "-p", "#{rev}^", rev)
  Git.run(nil, "patch-id", "--stable", stdin: diff, stderr: :inherit).out.split(" ").first
end

def remote_stacked_branches
  Git.capture("ls-remote", "--heads", "origin", "refs/heads/stacks/austin/*").split("\n").filter_map do |line|
    ref = line.split(/\s+/)[1].to_s
    ref.sub("refs/heads/", "") unless ref.empty?
  end
end

namespace :stacking do
  def base_stacking_branch
    GitHub.pr_base
  end

  def unique_stacking_base
    GitHub.pr_base(env: false)
  end

  def get_branches(args)
    branches = [Git.current_branch]
    unless args.extras[0].nil?
      if args.extras[0] == "all" && args.extras[1].nil?
        branches = Git.find_branches("austin/s/.*$")
      else
        branches = Git.find_branches_multi(args.extras)
      end
    end
    skip_worktree_branches(branches)
  end

  desc "Given the diff of the current branch, create pull requests for each commit in the diff"
  task diff: :before do |task, args|
    current = Git.current_branch
    Git.ensure_clean
    branches = skip_unseen_remote_heads(get_branches(args))
    branches.each do |branch|
      Git.stream nil, "checkout", branch
      Git.ensure_clean
      Git.push(force: true)
      create_stacked_prs(base_stacking_branch, branch)
    end
    Git.stream nil, "checkout", current
  end

  desc "Cherry-pick every stacked commit onto the dev branch, push it, and move each PR to testing"
  task to_testing: :before do |task, args|
    branches = get_branches(args)
    branches.each do |branch|
      Git.stream nil, "checkout", branch
      commits = Git.my_commits_between(base_stacking_branch, branch, "austin")
      next if commits.empty?
      Git.stream nil, "checkout", $dev_branch
      Git.ensure_clean
      unless Git.stream nil, "cherry-pick", "--strategy=recursive", "-X", "theirs", "--empty=drop", *commits
        Git.stream nil, "cherry-pick", "--abort"
        Git.stream nil, "checkout", branch
        error "Cherry-pick failed"
      end
      Git.push
      Git.stream nil, "checkout", branch
      Git.ensure_clean
      pr_numbers = stacked_pr_numbers(commits)
      if pr_numbers.empty?
        warning "No stacked PRs found for branch #{branch}"
      else
        results = pr_numbers.map do |pr_number|
          train("pr", "unpause", Git.repo_name_with_org, pr_number)
          [pr_number, train("pr", "to-testing", Git.repo_name_with_org, pr_number)]
        end
        report_train_results(results, "Queued for testing")
        info "Moved PR ##{pr_numbers.join(", ")} to testing"
      end
    end
  end

  desc "Resolve all open review conversations on every stacked PR for the given branch(es)"
  task resolve: :before do |task, args|
    branches = get_branches(args)
    branches.each do |branch|
      Git.stream nil, "checkout", branch
      commits = Git.my_commits_between(base_stacking_branch, branch, "austin")
      next if commits.empty?
      pr_numbers = stacked_pr_numbers(commits)
      if pr_numbers.empty?
        warning "No stacked PRs found for branch #{branch}"
      else
        results = pr_numbers.map { |n| [n, train("pr", "resolve", Git.repo_name_with_org, n)] }
        report_train_results(results, "Resolved conversations on")
      end
    end
  end

  desc "Assign reviewers (team / person shorthands) to every PR in the current stack via PRTrain"
  task :assign, [:handles] => :before do |task, args|
    handles = [args[:handles], *args.extras].compact.reject(&:empty?)
    raise "Usage: stacking:assign[<handle>[,<handle>...]]" if handles.empty?
    expanded =
      begin
        Reviewers.expand_all(handles, org: Git.repo_org)
      rescue Reviewers::UnknownHandle => e
        error e.message
      end
    branch = Git.current_branch
    commits = Git.my_commits_between(base_stacking_branch, branch, "austin")
    if commits.empty?
      warning "No stacked commits between #{base_stacking_branch} and #{branch}; nothing to assign"
      next
    end
    pr_numbers = stacked_pr_numbers(commits)
    if pr_numbers.empty?
      warning "Found #{commits.length} stacked commits but no PRs for any of them"
      next
    end
    results = pr_numbers.map { |n| [n, train("pr", "assign", Git.repo_name_with_org, n, *expanded)] }
    report_train_results(results, "Assigned #{expanded.inspect} to")
  end

  desc "Mark every PR in the current stack as QA-bound so the train holds it until QA Passed"
  task bind_qa: :before do |task, args|
    branch = Git.current_branch
    commits = Git.my_commits_between(base_stacking_branch, branch, "austin")
    if commits.empty?
      warning "No stacked commits between #{base_stacking_branch} and #{branch}; nothing to bind"
      next
    end
    pr_numbers = stacked_pr_numbers(commits)
    if pr_numbers.empty?
      warning "Found #{commits.length} stacked commits but no PRs for any of them"
      next
    end
    results = pr_numbers.map { |n| [n, train("pr", "bind-qa", Git.repo_name_with_org, n)] }
    report_train_results(results, "QA-bound")
  end

  def create_stacked_prs(base, parent)
    source_branch = Git.current_branch
    info "Creating stacked PRs for #{base}..#{source_branch}"
    commits = Git.my_commits_between(base, source_branch, "austin")
    if commits.empty?
      warning "No stacked commits between #{base} and #{source_branch}"
      return
    end

    plan = commits.map { |commit| plan_stacked_entry(commit) }
    ordering_findings = downstream_fix_findings(plan)
    report_stack_ordering(ordering_findings)

    Git.stream nil, "fetch", "-q", "origin", base
    live = plan.reject { |entry| already_in_base?(entry[:commit], base) }
    validate_stack_plan(live)
    adopt_existing_prs(live)
    info "Pushing #{plan.length} stacked branch(es)"
    prev_branch = base
    prev_sha = nil
    expected_bases = {}
    plan.each_with_index do |entry, index|
      if already_in_base?(entry[:commit], base)
        warning "#{entry[:commit][0, 10]} is already in #{base}; skipping #{entry[:branch]}"
        next
      end
      remote = matching_remote_sha(entry[:branch], entry[:commit], prev_sha)
      if remote
        info "#{entry[:branch]} already carries #{entry[:commit][0, 10]}; skipping push"
      else
        error "Failed to push #{entry[:branch]}" unless GitHub.push_sha(entry[:commit], entry[:branch])
      end
      pr_number = sync_stacked_pr(entry, prev_branch)
      prev_sha = remote || entry[:commit]
      if pr_number.nil?
        warning "No PR for #{entry[:branch]} — skipping train registration"
        prev_branch = entry[:branch]
        next
      end
      expected_bases[pr_number] = prev_branch
      prev_branch = entry[:branch]
      if entry[:adopted] && TRAIN_ENABLED && ![nil, parent].include?(old = train_of(pr_number))
        info "Taking ##{pr_number} out of train #{old}"
        train("pr", "remove", Git.repo_name_with_org, pr_number)
      end
      # Only position it if it actually went in — moving a PR that is not in the train is a
      # refusal we would then report as a successful reorder.
      if train("pr", "add", parent, Git.repo_name_with_org, pr_number)
        train("train", "move", parent, Git.repo_name_with_org, pr_number, index)
      end
    end

    unless expected_bases.empty?
      states = GitHub.pull_request_states(Git.repo_name_with_org, expected_bases.keys)
      reconcile_stacked_bases(expected_bases, states)
      link_stack(base, expected_bases.keys, states) if expected_bases.length > 1
    end
    warn_unassigned(expected_bases.keys, "stacking:assign", source_branch)

    unless ordering_findings.empty?
      warning "Stack ordering: #{ordering_findings.map { |f| f[:entry][:commit][0, 10] }.join(", ")} still sit above the commit(s) they look like a fix for — detail at the top of this run"
    end
  end

  # A merged PR still counts as a member, so growing an existing stack goes by its number — listing
  # only the open PRs reads as "remove the merged one" and is refused.
  def link_stack(base, pr_numbers, states)
    stack = pr_numbers.filter_map { |n| states[n]&.dig("stack", "number") }.first
    target = stack ? ["stack ##{stack}", [stack.to_s]] : ["a GitHub stack on #{base}", ["--base", base]]
    info "Linking ##{pr_numbers.join(", #")} into #{target[0]}"
    return if GitHub.stream("stack", "link", *target[1], *pr_numbers.map(&:to_s))
    warning "gh stack link failed; the PRs are chained by base branch but carry no stack map"
  end

  def stacked_pr_numbers(commits)
    plan = adopt_existing_prs(commits.map { |commit| plan_stacked_entry(commit) }, report: false)
    plan.filter_map { |entry| GitHub.open_pr_number(entry[:branch]) }
  end

  def get_first_commit(base)
    commits = Git.my_commits_between(base, Git.current_branch, "austin")
    commits.empty? ? nil : commits.first
  end

  desc "Run ./gradlew classes on all commits in the current branch"
  task build: :before do |task, args|
    branches = get_branches(args)
    branches.each do |branch|
      Git.ensure_clean
      Git.stream nil, "checkout", branch
      Git.ensure_clean
      cmd = "./gradlew classes"
      # check for microservices directory
      if Dir.exist?("microservices")
        cmd = "./gradlew -p microservices classes && ./gradlew :data-interface:classes"
      end
      error "Test failed for #{branch}" unless Git.stream nil, "rebase", "-x", cmd, base_stacking_branch
    end
  end

  def stacking_source_branches
    Git.find_branches('^austin/[su]/.*$')
  end

  def stacking_base_for(branch)
    branch.start_with?("austin/u/") ? unique_stacking_base : base_stacking_branch
  end

  def expected_stacked_branch(commit)
    subject = Git.commit_message(commit)[:title].to_s.strip
    first_token = subject.split(/\s+/, 2)[0].to_s
    first_token.empty? ? nil : "stacks/austin/#{first_token}"
  end

  def expected_stacked_branches
    stacking_source_branches.each_with_object([]) do |branch, acc|
      commits = Git.my_commits_between(stacking_base_for(branch), branch, "austin")
      acc.concat(commits.filter_map { |commit| expected_stacked_branch(commit) })
    end.uniq
  end

  def orphaned_stacked_branches
    remote_stacked_branches - expected_stacked_branches
  end

  def stack_source_target(arg)
    arg.to_s.strip.sub(%r{\A(?:refs/(?:heads|remotes)/)?(?:origin/)?(?:stacks/austin/)?}, "")
  end

  def stack_sources(target)
    stacking_source_branches.flat_map do |branch|
      lines = Git.capture("log", "--no-merges", "--reverse", "--format=%H%x09%s", "#{stacking_base_for(branch)}..#{branch}").split("\n")
      lines.each_with_index.filter_map do |line, index|
        sha, subject = line.split("\t", 2)
        label, title = subject.to_s.split(/\s+/, 2)
        next unless label == target || [subject, title].compact.any? { |text| text.casecmp?(target) }
        { branch: branch, sha: sha, subject: subject, position: index + 1, of: lines.length }
      end
    end
  end

  desc "Find the austin/s or austin/u source commit behind a label, a stacks/austin branch or a PR title"
  task source: :before do |task, args|
    target = stack_source_target(args.extras.join(","))
    error "Usage: stacking:source[<label|stacks/austin/<label>|PR title>]" if target.empty?
    hits = stack_sources(target)
    hits.each { |hit| info "#{hit[:branch]} #{hit[:sha][0, 10]} (#{hit[:position]} of #{hit[:of]}) #{hit[:subject]}" }
    warning "#{hits.length} commits match #{target.inspect}; the label is meant to be unique" if hits.length > 1
    next unless hits.empty?
    error "No austin/s or austin/u commit matches #{target.inspect}. Already merged (`git log origin/production --oneline | grep`), on a plain austin/<topic> branch, or someone else's"
  end

  desc "Report pushed stacks/austin/* branches that no longer back a source commit"
  task orphaned: :before do |task, args|
    expected = expected_stacked_branches
    remote = remote_stacked_branches
    (remote - expected).each do |branch|
      pr = GitHub.open_pr_number(branch)
      warning "Orphaned stack branch #{branch}#{pr ? " (PR ##{pr})" : " (no open PR)"}"
    end
    (remote & expected).each do |branch|
      pr = GitHub.open_pr_number(branch)
      info "#{pr ? "PR ##{pr}" : "no open PR"} → #{branch}"
    end
    info "No orphaned stack branches found" if (remote - expected).empty?
  end

  desc "Delete pushed stacks/austin/* branches that no longer back a source commit (closing their PRs) and drop them from the train"
  task prune: :before do |task, args|
    orphaned = orphaned_stacked_branches
    if orphaned.empty?
      info "No orphaned stack branches found"
      next
    end
    prs_by_branch = orphaned.to_h { |branch| [branch, GitHub.open_pr_number(branch)] }
    warning "Found #{orphaned.length} orphaned stack branch(es):"
    orphaned.each do |branch|
      pr = prs_by_branch[branch]
      warning "  #{branch}#{pr ? " (PR ##{pr})" : ""}"
    end
    info "Delete these branches on origin (closing their PRs)? (y/n)"
    unless STDIN.gets.to_s.strip.downcase.start_with?("y")
      info "Aborted; nothing deleted"
      next
    end
    orphaned.each { |branch| Git.stream nil, "push", "origin", "--delete", branch }
    pr_numbers = prs_by_branch.values.compact
    unless pr_numbers.empty?
      results = pr_numbers.map { |n| [n, train("pr", "remove", Git.repo_name_with_org, n)] }
      report_train_results(results, "Removed from the train")
    end
  end
end
