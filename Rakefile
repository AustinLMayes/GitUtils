require 'common/git'
require 'common/github'
require 'common/linear'
require 'common/reviewers'
require 'common/ax'
require 'common/file_utils'
require 'common/time'
require 'common/temp_storage'
require 'common/clipboard'
require 'common/delays'
require "json"
require 'active_support/time'

# GUTILS_NO_TRAIN=true makes every PRTrain call in this repo a no-op, without touching
# the call sites. The unattended bug-run sets it: that run creates branches and PRs but
# must never register them with the train, because train registration is what moves
# Linear to a testing state — and it was doing that for commits it never pushed.
TRAIN_ENABLED = ENV["GUTILS_NO_TRAIN"] != "true"

# Orgs PRTrain runs for (`PRTrain::Actions::AGENT_ORG`), comma-separated. Empty means no train.
TRAIN_ORGS = ENV.fetch("GUTILS_TRAIN_ORGS", "").split(",").map(&:strip).reject(&:empty?).freeze

def train_knows?(repo)
  return true if TRAIN_ORGS.include?(repo.split("/").first)

  warning "PRTrain doesn't run #{repo}, so the PR stays out of a train"
  false
end

# 🔴 `ax`, not a socket. These used to POST to localhost:4567 through `ExternalServer#send_request`,
# which answers true/false — so a task could loop over ten PRs, have every one refused, and print
# ten successes. `ax` reads the daemon's receipt and says what actually moved.
#
# Three outcomes, not two, because a caller in a loop needs to tell them apart:
#   true   — it did something, and `out` says what
#   false  — the train ACCEPTED the command and nothing changed, or refused it; this PR only
#   :down  — the daemon is not running, so every remaining PR in this loop will fail the same way

def train(*args)
  argv = args.map(&:to_s)
  unless TRAIN_ENABLED
    warning "GUTILS_NO_TRAIN=true — skipping `ax #{argv.join(" ")}`"
    return nil
  end

  result = Ax.call(*argv, fail_open: false, stderr: :merge)
  out = result.out.strip
  code = result.status&.exitstatus
  case code
  when 0
    info out unless out.empty?
    true
  when Ax::TRAIN_NO_CHANGE
    # Accepted, and nothing moved. That is an answer, not a problem — `info`, not `warning`, or
    # every already-tracked PR in a stack reads as something going wrong.
    info out unless out.empty?
    false
  when Ax::TRAIN_UNREACHABLE
    warning out
    :down
  else
    warning out.empty? ? "`ax #{argv.join(" ")}` failed (exit #{code})" : out
    false
  end
end

# The summary line every stack-wide task needs: say which PRs moved and which did not, instead of
# counting the ones we tried.
def report_train_results(results, noun)
  moved = results.select { |_pr, ok| ok == true }.map(&:first)
  refused = results.select { |_pr, ok| ok == false }.map(&:first)
  info "#{noun}: ##{moved.join(', #')}" unless moved.empty?
  warning "NOT #{noun} (#{refused.length}): ##{refused.join(', #')} — see the reasons above" unless refused.empty?
  warning "PRTrain is not running — #{results.count { |_p, ok| ok == :down }} PR(s) were not sent" if results.any? { |_p, ok| ok == :down }
end

def assign_in_this_run?
  Rake.application.top_level_tasks.any? { |name| name.match?(/\A(?:u?stacking|prs):assign\b/) }
end

def train_reviewers(pr_number)
  result = Ax.call("pr", "show", Git.repo_name_with_org, pr_number.to_s, stderr: :discard)
  return nil unless result&.ok?
  Array(JSON.parse(result.out)["intendedReviewers"])
rescue JSON::ParserError
  nil
end

# The train pauses a PR on `No reviewers assigned` and nothing un-pauses it, re-running the submit included.
def warn_unassigned(pr_numbers, assign_task, branch)
  return if !TRAIN_ENABLED || pr_numbers.empty? || assign_in_this_run?
  bare = pr_numbers.select { |n| train_reviewers(n)&.empty? }
  return if bare.empty?
  warning "No reviewers on ##{bare.join(", #")}, so the train will pause it on `No reviewers assigned`. On #{branch}: fgutils '#{assign_task}[<handle>]', handle one of game, infra, protocol, anticheat, cluster, content, web"
end

def determine_dev_branch
  if Git.branch_exists "master"
    "master"
  else
    "main"
  end
end

desc "Wait between x and x seconds"
task :wait do |task, args|
  wait_range *args.extras
end

desc "Run prereqs"
task :before do |task, args|
  Git.ensure_git Dir.pwd
  @current = Git.current_branch
  unless ENV["GUTILS_DO_DELAY"]
    info "Delay variable not set! Use delays (y/n)"
    input = STDIN.gets.strip.downcase
    input = "y" unless input
  end
  $delays_enabled = ENV["GUTILS_DO_DELAY"] == "true"
  info ($delays_enabled ? "" : "NOT ") + "Using Delays!"
  $extra_slow = ENV["GUTILS_EXTRA_SLOW"] == "true"
  info "Using double delay times" if $extra_slow
  $dev_branch = determine_dev_branch
  $dont_push = ENV["GUTILS_DONT_PUSH"] == "true"
end

def get_non_stacked_branches(args)
  branches = [Git.current_branch]
  if args.extras.length > 0
    if args.extras[0] == "all" && args.extras[1].nil?
      branches = Git.find_branches("^austin\\/(?![su]\\/).*")
    else
      branches = Git.find_branches_multi(args.extras)
    end
  end
  branches
end

def skip_worktree_branches(branches)
  held = Git.capture("branch").lines.select { |line| line.start_with?("+") }.map { |line| line[1..].strip }
  skipped = branches & held
  warning "Skipping #{skipped.join(", ")}: checked out in another worktree" unless skipped.empty?
  branches - skipped
end

def skip_unseen_remote_heads(branches)
  return branches if branches.empty?
  heads = Git.capture("ls-remote", "--heads", "origin", *branches.map { |branch| "refs/heads/#{branch}" }).lines.to_h { |line| line.split.reverse }
  skipped = branches.reject do |branch|
    remote = heads["refs/heads/#{branch}"]
    # the reflog half is what lets a rebased or amended branch through: its old head is no longer an ancestor
    remote.nil? || Git.ok?(nil, "merge-base", "--is-ancestor", remote, branch) ||
      Git.out(nil, "log", "-g", "--format=%H", "refs/heads/#{branch}").to_s.split.include?(remote)
  end
  warning "Refusing to force push #{skipped.join(", ")}: origin has a head the local branch never held. Reset onto origin first" unless skipped.empty?
  branches - skipped
end

Dir["#{File.dirname(__FILE__)}/components/*.rb"].each { |file| load file }


