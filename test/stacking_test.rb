# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "rake"
load File.expand_path("../Rakefile", __dir__)

class StackingTest < Minitest::Test
  def entry(label, title, description = "", commit: "#{label.tr("/", "")}0000000000")
    { commit: commit, label: label, title: title, subject: "#{label} #{title}", description: description, branch: "stacks/austin/#{label}" }
  end

  def problems(plan)
    Linear::Teams.stub(:keys, %w[ROC CCENG]) { stack_plan_problems(plan) }
  end

  def test_a_clean_stack_has_no_problems
    assert_empty problems([entry("flags/a", "Add a (ROC-1432)"), entry("flags/b", "Add b (ROC-1433)")])
  end

  def test_two_commits_on_one_token_push_over_each_other
    found = problems([entry("flags/openfeature", "Add a", commit: "aaaaaaaaaa"), entry("flags/openfeature", "Add b", commit: "bbbbbbbbbb")])
    assert_equal 1, found.length
    assert_match "stacks/austin/flags/openfeature", found.first
    assert_match "aaaaaaaaaa, bbbbbbbbbb", found.first
  end

  def test_a_slashless_first_token_is_refused
    found = problems([entry("Fix", "the thing"), entry("fixup!", "flags/a Add a")])
    assert_equal 2, found.length
    assert(found.all? { |p| p.include?("<label>/") })
  end

  def test_one_umbrella_id_across_the_identity_pilot_is_refused
    plan = (1..5).map { |n| entry("identity/p#{n}", "Step #{n} (ROC-1)") }
    found = problems(plan)
    assert_equal 1, found.length
    assert_match "ROC-1 is the only Linear id on 5 commits", found.first
  end

  def test_an_id_in_the_body_counts
    found = problems([entry("a/one", "One", "ROC-7"), entry("a/two", "Two (ROC-7)")])
    assert_match "ROC-7", found.join
  end

  def test_a_shared_parent_beside_each_child_id_passes
    assert_empty problems([entry("a/one", "One (ROC-1432) ROC-1431"), entry("a/two", "Two (ROC-1433) ROC-1431")])
  end

  def test_tokens_that_are_not_linear_teams_are_ignored
    assert_empty problems([entry("enc/a", "Force UTF-8"), entry("enc/b", "Read UTF-8 too")])
  end

  def test_validate_stops_before_any_push
    plan = [entry("x/a", "A"), entry("x/a", "B")]
    out, = capture_io do
      assert_raises(SystemExit) { Linear::Teams.stub(:keys, []) { validate_stack_plan(plan) } }
    end
    assert_match "Not pushing this stack", out
  end

  def test_stack_source_target_strips_the_ref_prefixes
    %w[fix/chat stacks/austin/fix/chat origin/stacks/austin/fix/chat refs/heads/stacks/austin/fix/chat refs/remotes/origin/stacks/austin/fix/chat].each do |arg|
      assert_equal "fix/chat", stack_source_target(arg)
    end
    assert_equal "Fix message rendering", stack_source_target(" Fix message rendering ")
  end

  def test_a_branch_another_worktree_holds_is_skipped_with_a_warning
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        git = ->(*args) { Git.ok?(nil, *args) or raise "git #{args.join(" ")}" }
        git.("init", "-q", "-b", "production")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base")
        git.("branch", "austin/free")
        git.("worktree", "add", "-q", "-b", "austin/held", "held")

        kept = nil
        out, = capture_io { kept = skip_worktree_branches(%w[production austin/free austin/held]) }
        assert_equal %w[production austin/free], kept
        assert_match "Skipping austin/held", out

        out, = capture_io { kept = skip_worktree_branches(%w[production austin/free]) }
        assert_equal %w[production austin/free], kept
        assert_empty out
      end
    end
  end

  def test_a_unique_diff_ends_on_the_branch_it_started_on
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        git = ->(*args) { Git.ok?(nil, *args) or raise "git #{args.join(" ")}" }
        git.("init", "-q", "-b", "production")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base")
        git.("branch", "austin/u/a")
        git.("branch", "austin/u/b")
        git.("checkout", "-q", "-b", "austin/start")

        diffed = []
        capture_io do
          GitHub.stub(:pr_base, "production") do
            Git.stub(:push, true) do
              TOPLEVEL_BINDING.receiver.stub(:create_unique_stacked_prs, ->(_base, branch) { diffed << branch }) do
                Rake::Task["ustacking:diff"].execute(Rake::TaskArguments.new([], ["all"]))
              end
            end
          end
        end
        assert_equal %w[austin/u/a austin/u/b], diffed
        assert_equal "austin/start", Git.current_branch
      end
    end
  end

  def test_stack_sources_finds_the_source_commit_from_any_end
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        git = ->(*args) { Git.ok?(nil, *args) or raise "git #{args.join(" ")}" }
        git.("init", "-q", "-b", "production")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base")
        git.("checkout", "-q", "-b", "austin/s/whitelist")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "wl/shared Add shared accounts")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "wl/2fa Add 2FA ranges")
        git.("checkout", "-q", "-b", "austin/u/bugs", "production")
        git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "fix/chat Fix message rendering")
        git.("checkout", "-q", "-b", "austin/wl-shared", "production")

        hits = nil
        capture_io { hits = GitHub.stub(:pr_base, "production") { stack_sources("wl/2fa") } }
        assert_equal [["austin/s/whitelist", 2, 2]], hits.map { |h| [h[:branch], h[:position], h[:of]] }
        assert_equal Git.out(nil, "rev-parse", "austin/s/whitelist"), hits.first[:sha]

        capture_io { hits = GitHub.stub(:pr_base, "production") { stack_sources(stack_source_target("origin/stacks/austin/fix/chat")) } }
        assert_equal ["austin/u/bugs"], hits.map { |h| h[:branch] }

        capture_io { hits = GitHub.stub(:pr_base, "production") { stack_sources("add shared accounts") } }
        assert_equal ["wl/shared Add shared accounts"], hits.map { |h| h[:subject] }

        capture_io { hits = GitHub.stub(:pr_base, "production") { stack_sources("wl") } }
        assert_empty hits
      end
    end
  end

  def test_warns_when_the_train_has_no_reviewers_for_a_pr
    out = with_reviewers({ 7 => [], 8 => ["teamziax/game"] }, tasks: ["stacking:diff"]) do
      warn_unassigned([7, 8], "stacking:assign", "austin/s/x")
    end
    assert_match "No reviewers on #7,", out
    refute_match "#8", out
    assert_match "fgutils 'stacking:assign[<handle>]', handle one of game,", out
  end

  def test_quiet_when_assign_runs_in_the_same_invocation
    out = with_reviewers({ 7 => [] }, tasks: ["stacking:diff", "stacking:assign[game]"]) do
      warn_unassigned([7], "stacking:assign", "austin/s/x")
    end
    assert_empty out
  end

  def test_quiet_when_the_train_cant_say
    out = with_reviewers({ 7 => nil }, tasks: ["prs:submit"]) { warn_unassigned([7], "prs:assign", "austin/x") }
    assert_empty out
  end

  FAKE_GH = <<~'RUBY'
    #!/usr/bin/env ruby
    require "json"
    dir = ENV.fetch("FAKE_GH_DIR")
    File.open("#{dir}/log", "a") { |f| f.puts ARGV.join(" ") }
    made = File.exist?("#{dir}/made") ? JSON.parse(File.read("#{dir}/made")) : {}
    case ARGV[0..1]
    when %w[pr list]
      puts [{ number: 5, title: "Thing (ABC-1)", body: "", headRefName: "austin/x-a", isCrossRepository: false },
            { number: 9, title: "Fork (ABC-2)", body: "", headRefName: "austin/x-b", isCrossRepository: true }].to_json
    when %w[api graphql]
      puts({ data: { repository: { pr5: { number: 5, baseRefName: "production", stack: nil },
                                   pr6: { number: 6, baseRefName: "austin/x-a", stack: nil } } } }.to_json)
    else
      if ARGV[0] == "api" && ARGV.include?("POST")
        head = ARGV.find { |a| a.start_with?("head=") }.delete_prefix("head=")
        made[head] = 6
        File.write("#{dir}/made", made.to_json)
        puts({ number: 6 }.to_json)
      elsif ARGV[0] == "api" && (head = ARGV[1][/head=acme:([^&]+)/, 1])
        number = head == "austin/x-a" ? 5 : made[head]
        puts(number ? [{ number: number }].to_json : "[]")
      end
    end
  RUBY

  def test_an_open_pr_on_a_plain_branch_is_adopted_instead_of_opening_a_twin
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        git = ->(*args) { Git.ok?(nil, *args) or raise "git #{args.join(" ")}" }
        commit = lambda do |msg|
          File.write("f", msg)
          git.("add", "f")
          git.("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg)
        end
        git.("init", "-q", "--bare", "origin.git")
        git.("init", "-q", "-b", "production", "work")
        Dir.chdir("work") do
          git.("config", "url.#{dir}/origin.git.insteadOf", "git@github.com:acme/repo.git")
          git.("remote", "add", "origin", "git@github.com:acme/repo.git")
          commit.("base")
          git.("push", "-q", "origin", "production")
          git.("checkout", "-q", "-b", "austin/x-a")
          commit.("Thing (ABC-1)")
          git.("push", "-q", "origin", "austin/x-a")
          git.("checkout", "-q", "-b", "austin/s/x", "production")
          commit.("x/a Thing (ABC-1)")
          commit.("x/b Other (ABC-2)")

          File.write("#{dir}/gh", FAKE_GH)
          File.chmod(0o755, "#{dir}/gh")
          trains = []
          run = lambda do
            GitHub.instance_variable_set(:@open_pr_numbers, nil)
            capture_io do
              Linear::Teams.stub(:keys, %w[ABC]) do
                stub(:train, ->(*args) { trains << args.map(&:to_s); true }) do
                  stub(:train_of, ->(_n) { "austin/x-a" }) do
                    stub(:train_reviewers, ->(_n) { nil }) { create_stacked_prs("production", "austin/s/x") }
                  end
                end
              end
            end
          end
          env = { "PATH" => "#{dir}:#{ENV["PATH"]}", "FAKE_GH_DIR" => dir }
          with_env(env, &run)

          creates = File.readlines("#{dir}/log").grep(/POST/)
          assert_equal 1, creates.length
          assert_match "head=stacks/austin/x/b", creates.first
          assert_match "base=austin/x-a", creates.first
          assert_equal Git.out(nil, "rev-parse", "austin/s/x^"), GitHub.remote_sha("austin/x-a")
          assert_includes trains, ["pr", "remove", "acme/repo", "5"]
          assert_includes trains, ["pr", "add", "austin/s/x", "acme/repo", "5"]

          File.write("#{dir}/log", "")
          out, = with_env(env, &run)
          assert_empty File.readlines("#{dir}/log").grep(/POST/)
          assert_match "austin/x-a already carries", out
        end
      end
    end
  end

  def with_env(env)
    old = env.keys.to_h { |k| [k, ENV[k]] }
    env.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end

  def with_reviewers(map, tasks:, &block)
    out, = capture_io do
      Rake.application.stub(:top_level_tasks, tasks) do
        stub(:train_reviewers, ->(n) { map[n] }, &block)
      end
    end
    out
  end
end
