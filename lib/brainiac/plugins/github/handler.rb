# frozen_string_literal: true

module Brainiac
  module Plugins
    module Github
      module Handler
        # Marker that starts every crash-notification comment (see register_crash_handler!).
        CRASH_COMMENT_PREFIX = "💥"

        # Circuit breaker: max comment dispatches per (repo, PR, agent) within the window.
        # Stops any comment -> dispatch -> crash -> comment feedback loop, regardless of
        # who posted the comment or what it says.
        COMMENT_DISPATCH_LIMIT = 4
        COMMENT_DISPATCH_WINDOW = 120 # seconds
        COMMENT_DISPATCH_LOCK = Mutex.new
        COMMENT_DISPATCH_TIMES = Hash.new { |h, k| h[k] = [] }

        class << self
          def handle_pr_merged(payload)
            pr = payload["pull_request"]
            branch = pr.dig("head", "ref")
            base = pr.dig("base", "ref")
            pr_url = pr["html_url"]
            pr_title = pr["title"]
            repo_full_name = payload.dig("repository", "full_name")

            default_branch = payload.dig("repository", "default_branch") || "main"

            # Extract card number from branch name (e.g., "fizzy-1182-add-goodbye-method" → 1182)
            card_number_from_branch = branch&.match(/^fizzy-(\d+)-/)
            card_number_from_branch = card_number_from_branch[1].to_i if card_number_from_branch

            # Emit a hook for ALL merges (including epic branches) so consumers can decide
            if card_number_from_branch
              Brainiac.emit(:pr_merged_to_branch,
                            card_number: card_number_from_branch,
                            branch: branch,
                            base_branch: base,
                            pr_url: pr_url,
                            pr_title: pr_title,
                            repo_full_name: repo_full_name)
            end

            unless base == default_branch
              LOG.info "PR merged into #{base}, not #{default_branch} — ignoring"

              # Trigger #2: a child PR merging *into* an epic branch redeploys the
              # epic's ephemeral env (if one is tracked for that branch).
              epic_redeployed = maybe_redeploy_epic_ephemeral_env(base_branch: base)
              return [200, { status: "processed", action: "epic_redeploy", base: base }.to_json] if epic_redeployed

              return [200, { status: "ignored", reason: "not merged into #{default_branch}" }.to_json]
            end

            project_result = identify_project_by_repo(repo_full_name)
            unless project_result
              LOG.info "No project found for GitHub repo #{repo_full_name}"
              return [200, { status: "ignored", reason: "no matching project" }.to_json]
            end

            project_key, project_config = project_result
            repo_path = project_config["repo_path"]

            result = find_work_item_by_branch(branch)
            unless result
              LOG.info "No card found for branch #{branch}"
              return [200, { status: "ignored", reason: "no matching card" }.to_json]
            end

            _internal_id, card_info = result
            card_number = extract_card_number(card_info)
            unless card_number
              LOG.warn "Card has no number — can't comment or move"
              return [200, { status: "ignored", reason: "card has no number" }.to_json]
            end

            LOG.info "PR merged into main for card ##{card_number} (project: #{project_key}): #{pr_url}"
            process_merged_pr(card_info, card_number, branch, pr, pr_url, pr_title, project_key, project_config, repo_path)

            [200, { status: "processed", card: card_number, pr: pr_url, action: "merged_to_uat", project: project_key }.to_json]
          rescue StandardError => e
            LOG.error "Error handling merged PR: #{e.message}"
            [500, { error: e.message }.to_json]
          end

          def handle_pr_opened(payload)
            track_pr_in_work_items(payload)

            # Emit :pr_opened hook so plugins (e.g., brainiac-basecamp) can trigger review gates.
            pr = payload["pull_request"]
            branch = pr.dig("head", "ref")

            result = find_work_item_by_branch(branch)
            if result
              _internal_id, card_info = result
              card_number = extract_card_number(card_info)
              pr_number = pr["number"]
              repo_name = payload.dig("repository", "full_name")
              repo_path = card_info["worktree"] || find_repo_path_for(payload)
              base_branch = pr.dig("base", "ref")

              Brainiac.emit(:pr_opened,
                            card_number: card_number, card_info: card_info,
                            pr_number: pr_number, repo_name: repo_name,
                            repo_path: repo_path, branch: branch,
                            base_branch: base_branch, pull_request: pr)
            end

            [200, { status: "processed", action: "pr_tracked" }.to_json]
          end

          def handle_pr_synchronized(payload)
            pr = payload["pull_request"]
            branch = pr.dig("head", "ref")
            base_branch = pr.dig("base", "ref")

            # Trigger #1: a push to an epic PR's head branch redeploys the epic env.
            # Epic envs have no card, so resolve this before the card lookup bails.
            epic_redeployed = maybe_redeploy_epic_ephemeral_env(branch: branch)

            result = find_work_item_by_branch(branch)
            unless result
              return [200, { status: "processed", action: "epic_sync", branch: branch, epic_redeployed: true }.to_json] if epic_redeployed

              return [200, { status: "ignored", reason: "no matching card" }.to_json]
            end

            _internal_id, card_info = result
            card_number = extract_card_number(card_info)
            worktree = card_info["worktree"]

            return [200, { status: "ignored", reason: "no worktree" }.to_json] unless worktree && File.directory?(worktree)

            # Pull latest changes into worktree
            system("git", "pull", "--ff-only", chdir: worktree)

            # Try to redeploy to ephemeral Belt environment if one exists
            ephemeral_redeployed = maybe_redeploy_ephemeral_belt_env(
              card_info: card_info, card_number: card_number, worktree: worktree,
              base_branch: base_branch
            )

            # Also emit the hook for other plugins (e.g., brainiac-fizzy persistent env redeploy)
            results = Brainiac.emit(:pr_synchronized, card_number: card_number, card_info: card_info,
                                                      worktree: worktree, pull_request: pr, branch: branch)

            if ephemeral_redeployed || epic_redeployed || results.any?
              [200,
               { status: "processed", action: "pr_sync", card: card_number, ephemeral_redeployed: ephemeral_redeployed,
                 epic_redeployed: epic_redeployed }.to_json]
            else
              [200, { status: "ignored", reason: "no deployment plugin" }.to_json]
            end
          rescue StandardError => e
            LOG.error "[PR Sync] Error: #{e.message}"
            [500, { error: e.message }.to_json]
          end

          def handle_pr_review_submitted(payload)
            pr = payload["pull_request"]
            review = payload["review"]
            branch = pr.dig("head", "ref")
            pr_number = pr["number"]
            repo_name = payload.dig("repository", "full_name")
            review_state = review["state"]
            reviewer = review.dig("user", "login")
            reviewer_type = review.dig("user", "type")

            # If the review was submitted by a remote agent bot, ignore — the other machine handles it.
            if reviewer_type == "Bot"
              reviewing_agent = agent_name_from_bot_login(reviewer)
              if reviewing_agent && !local_agent_names.include?(reviewing_agent)
                LOG.info "[GitHub] Ignoring review from remote agent bot #{reviewer} (agent: #{reviewing_agent}) on PR ##{pr_number}"
                return [200, { status: "ignored", reason: "remote agent bot review" }.to_json]
              end
            end

            # If the PR was opened by a remote agent bot (not local to this machine),
            # skip dispatch — the other machine that owns the agent will handle it.
            unless pr_owned_locally?(pr)
              pr_author = pr.dig("user", "login")
              LOG.info "[GitHub] PR ##{pr_number} owned by remote agent (#{pr_author}) — skipping dispatch"
              return [200, { status: "ignored", reason: "PR owned by remote agent" }.to_json]
            end

            project_result = identify_project_by_repo(repo_name)
            return [200, { status: "ignored", reason: "no matching project" }.to_json] unless project_result

            project_key, project_config = project_result
            repo_path = project_config["repo_path"]

            result = find_work_item_by_branch(branch)

            if result
              work_item_id, card_info = result
              card_number = extract_card_number(card_info)
              unless card_number
                LOG.warn "Card has no number — can't dispatch review"
                return [200, { status: "ignored", reason: "card has no number" }.to_json]
              end
            else
              work_item_id = nil
              card_info = {}
              card_number = nil
            end

            # Always emit the hook so gate tracking works for approvals too
            Brainiac.emit(:pr_review_received,
                          card_number: card_number,
                          reviewer: reviewer,
                          review_state: review_state,
                          pr_number: pr_number,
                          repo_name: repo_name,
                          project_config: project_config,
                          repo_path: repo_path)

            # Only dispatch the implementation agent for changes_requested or commented reviews
            # Approvals don't need the agent to do anything (the gate hook handles the flow)
            unless %w[changes_requested commented].include?(review_state)
              LOG.info "PR review (#{review_state}) by #{reviewer} on PR ##{pr_number} — hook emitted, no agent dispatch"
              return [200, { status: "processed", card: card_number, pr: pr_number, reviewer: reviewer, action: "hook_only" }.to_json]
            end

            # If the work item's assigned agent is NOT local to this machine,
            # skip dispatch — the other machine owns this PR's agent.
            # This check is intentionally AFTER the hook emit so gate tracking
            # works on both machines, but only one machine dispatches the agent.
            if result
              work_item_agent = card_info["agent"]
              if work_item_agent && !local_agent_names.include?(work_item_agent)
                LOG.info "[GitHub] PR ##{pr_number} assigned to remote agent #{work_item_agent} — skipping review dispatch"
                return [200, { status: "ignored", reason: "work item owned by remote agent" }.to_json]
              end
            else
              # No work item found — check if the PR's branch exists as a local worktree.
              # This handles PRs opened manually (not through a card) where the worktree
              # exists on only one machine. The machine that has the worktree should handle it.
              unless branch_exists_locally?(repo_path, branch)
                LOG.info "[GitHub] PR ##{pr_number} branch '#{branch}' not found locally — skipping review dispatch"
                return [200, { status: "ignored", reason: "branch not on this machine" }.to_json]
              end
            end

            card_key = "pr-review-#{repo_name.tr("/", "-")}-#{pr_number}"

            return [200, { status: "ignored", reason: "session already active" }.to_json] if session_active?(card_key)

            card_context = card_number ? " for card ##{card_number}" : ""
            LOG.info "PR review submitted by #{reviewer} on PR ##{pr_number}#{card_context} (project: #{project_key})"
            dispatch_pr_review(card_number, card_key, card_info, pr_number, review, reviewer,
                               repo_name, project_key, project_config, repo_path, work_item_id: work_item_id)

            [200, { status: "processed", card: card_number, pr: pr_number, reviewer: reviewer, project: project_key }.to_json]
          rescue StandardError => e
            LOG.error "Error handling PR review: #{e.message}"
            [500, { error: e.message }.to_json]
          end

          def handle_issue_comment(payload)
            comment = payload["comment"]
            issue = payload["issue"]
            comment_body = comment["body"] || ""
            comment_id = comment["id"]
            comment_user = comment.dig("user", "login")
            comment_user_type = comment.dig("user", "type")
            repo_name = payload.dig("repository", "full_name")

            rejection = issue_comment_rejection(issue, comment_body)
            return rejection if rejection

            project_result = identify_project_by_repo(repo_name)
            unless project_result
              LOG.info "No project found for GitHub repo #{repo_name}"
              return [200, { status: "ignored", reason: "no matching project" }.to_json]
            end

            project_key, project_config = project_result
            pr_number = issue["number"]
            agent_name = agent_name_for(project_config)

            # Mention detection: if the comment mentions a specific agent, dispatch
            # that agent instead of the project's default. This enables cross-agent
            # reviews on PRs.
            #
            # Supported syntax (to avoid tagging real GitHub users with @):
            #   "Threepio, review this"   — name + comma at the start
            #   "/ask Threepio review"    — /ask Name
            #   "/Threepio review this"   — /Name
            #   "@Threepio review this"   — @Name (legacy, works but tags real users)
            mentioned = detect_github_mention(comment_body)
            if mentioned && mentioned.downcase != agent_name.downcase && local_agent_names.include?(mentioned)
              LOG.info "[GitHub] Mention detected: #{mentioned} in PR comment (default agent: #{agent_name})"
              agent_name = mentioned
            end

            # Ignore comments from agent bots that shouldn't trigger dispatch on this machine:
            # 1. Self-triggered: bot matches the dispatching agent (prevents loops)
            # 2. Remote agent: bot matches a known agent that isn't local (other machine handles it)
            # Cross-agent LOCAL bot comments (e.g. GLaDOS commenting on Galen's PR) are still processed.
            bot_ignore_reason = bot_comment_ignore_reason(comment_user, comment_user_type, agent_name, pr_number)
            return bot_ignore_reason if bot_ignore_reason

            if comment_dispatch_throttled?(repo_name, pr_number, agent_name)
              LOG.warn "[GitHub] PR ##{pr_number}: >#{COMMENT_DISPATCH_LIMIT} dispatches for #{agent_name} in " \
                       "#{COMMENT_DISPATCH_WINDOW}s — possible loop, ignoring comment"
              return [200, { status: "ignored", reason: "dispatch rate limit" }.to_json]
            end

            branch = fetch_pr_branch(repo_name, pr_number, agent_name, project_config)
            result = find_work_item_by_branch(branch)

            # If a work item exists and has an assigned agent, use that agent
            # instead of the project default. This ensures comments on a PR
            # route to whoever is actually working it (e.g. GLaDOS opened the PR,
            # so GLaDOS should handle follow-up comments — not the project's default agent).
            # Explicit mentions still take priority (already resolved above).
            #
            # If the work item's assigned agent is NOT local to this machine,
            # skip dispatch entirely — the other machine owns this PR's agent.
            if result && !mentioned
              override_result = resolve_comment_agent_override(result, agent_name, pr_number)
              return override_result if override_result.is_a?(Array)

              agent_name = override_result if override_result
            end

            # Fallback for human-opened PRs with no assigned agent: if there's no work item,
            # or the work item has no agent field, both machines would dispatch because each
            # has its own local project default agent. Use branch_exists_locally? as a
            # tiebreaker — only the machine that has the branch as a local worktree/branch
            # should handle the comment. Explicit mentions bypass this check.
            unless mentioned || work_item_has_agent?(result)
              repo_path = project_config["repo_path"]
              unless branch_exists_locally?(repo_path, branch)
                LOG.info "[GitHub] PR ##{pr_number} branch '#{branch}' not found locally — skipping comment dispatch"
                return [200, { status: "ignored", reason: "branch not on this machine" }.to_json]
              end
            end

            card_number, worktree = resolve_comment_worktree(result, mentioned, agent_name, pr_number, project_config)
            return worktree if worktree.is_a?(Array)

            card_key = "pr-comment-#{repo_name.tr("/", "-")}-#{pr_number}-#{agent_name.downcase}"

            if session_active?(card_key)
              LOG.info "Skipping PR comment on #{card_key} — agent session already active"
              return [200, { status: "ignored", reason: "session already active" }.to_json]
            end

            card_context = card_number ? " for card ##{card_number}" : ""
            LOG.info "PR comment from #{comment_user} on PR ##{pr_number}#{card_context} (project: #{project_key})"
            dispatch_pr_comment(card_number, card_key, pr_number, comment_id, comment_user, comment_body,
                                repo_name, worktree, project_key, project_config, agent_name: agent_name)

            [200, { status: "processed", card: card_number, pr: pr_number, comment_id: comment_id, project: project_key }.to_json]
          rescue StandardError => e
            LOG.error "Error handling PR comment: #{e.message}"
            [500, { error: e.message }.to_json]
          end

          def handle_issue_opened(payload)
            issue = payload["issue"]
            issue_url = issue["html_url"]
            issue_title = issue["title"]
            issue_number = issue["number"]
            repo_name = payload.dig("repository", "full_name")

            LOG.info "New GitHub issue ##{issue_number} on #{repo_name}: #{issue_title} (#{issue_url})"
            [200, { status: "logged", issue: issue_number, title: issue_title, url: issue_url }.to_json]
          end

          def handle_workflow_run(payload)
            workflow = payload["workflow_run"]
            workflow_name = workflow["name"]
            conclusion = workflow["conclusion"]
            repo_full_name = payload.dig("repository", "full_name")
            run_url = workflow["html_url"]

            if workflow_name == "Deploy to Production" && conclusion == "failure"
              project_key = identify_project_by_repo(repo_full_name)&.first || repo_full_name
              Notifications.send_workflow_failure(project_key, workflow_name, run_url)
              return [200, { status: "processed", action: "prod_deploy_failure_notified", project: project_key }.to_json]
            end

            if workflow_name == "Deploy to UAT" && conclusion == "success"
              project_key = identify_project_by_repo(repo_full_name)&.first || repo_full_name
              Notifications.send_uat_deploy(project_key)
              return [200, { status: "processed", action: "uat_deploy_notified", project: project_key }.to_json]
            end

            return [200, { status: "ignored", reason: "conclusion: #{conclusion}" }.to_json] unless conclusion == "success"
            return [200, { status: "ignored", reason: "workflow: #{workflow_name}" }.to_json] unless workflow_name == "Deploy to Production"

            project_result = identify_project_by_repo(repo_full_name)
            return [200, { status: "ignored", reason: "no matching project" }.to_json] unless project_result

            project_key, project_config = project_result
            close_uat_cards_after_deploy(project_key, project_config)
          rescue StandardError => e
            LOG.error "Error handling workflow run: #{e.message}"
            [500, { error: e.message }.to_json]
          end

          private

          def find_work_item_by_branch(branch)
            map = load_work_item_map
            map.each do |internal_id, info|
              next unless info["branch"] == branch

              return [internal_id, info]
            end
            nil
          end

          # Determine if this machine should handle a PR based on who opened it.
          # If the PR was opened by a bot that maps to a known agent, only the
          # machine where that agent is local should dispatch. Human-opened PRs
          # are always considered local (handled by normal routing logic).
          #
          # This prevents both machines from dispatching when they share the same
          # GitHub webhook — e.g. Adam's Kaylee opens a PR, only Adam's machine handles it.
          def pr_owned_locally?(pull_request)
            pr_author = pull_request.dig("user", "login")
            pr_author_type = pull_request.dig("user", "type")
            pr_author_owned_locally?(pr_author, pr_author_type)
          end

          # Early-exit guards for issue_comment events. Returns a Rack-style response
          # array when the comment should be ignored, or nil to continue dispatch.
          def issue_comment_rejection(issue, comment_body)
            unless issue["pull_request"]
              LOG.info "Issue comment on non-PR issue ##{issue["number"]}, ignoring"
              return [200, { status: "ignored", reason: "not a PR comment" }.to_json]
            end

            # If the PR was opened by a remote agent bot (not local to this machine),
            # skip dispatch — the other machine that owns the agent will handle it.
            pr_author = issue.dig("user", "login")
            pr_author_type = issue.dig("user", "type")
            unless pr_author_owned_locally?(pr_author, pr_author_type)
              LOG.info "[GitHub] PR ##{issue["number"]} owned by remote agent (#{pr_author}) — skipping dispatch"
              return [200, { status: "ignored", reason: "PR owned by remote agent" }.to_json]
            end

            # Crash notifications are posted via `gh` as the human's account when the app
            # client isn't configured, so the bot-login checks below can't catch them.
            # Without this guard each crash comment re-dispatches the agent, which crashes
            # again, forever.
            if crash_notification_comment?(comment_body)
              LOG.info "[GitHub] Ignoring crash notification comment on PR ##{issue["number"]}"
              return [200, { status: "ignored", reason: "crash notification" }.to_json]
            end

            nil
          end

          # True when a comment is a crash notification posted by the crash handler.
          # These are posted via `gh` as the human account when no app client is
          # configured, so the bot-login checks can't catch them — match on the prefix.
          def crash_notification_comment?(comment_body)
            comment_body.to_s.lstrip.start_with?(CRASH_COMMENT_PREFIX)
          end

          # Check PR ownership given the author login and account type.
          # Used by both pull_request_review (has full PR object) and issue_comment
          # (has issue.user which is the PR author on PR-linked issues).
          def pr_author_owned_locally?(pr_author, pr_author_type)
            # Human-opened PRs are always handled (normal routing applies)
            return true unless pr_author_type == "Bot"

            # Extract agent name from bot login (e.g. "kaylee-brainiac[bot]" → "Kaylee")
            agent_from_bot = agent_name_from_bot_login(pr_author)
            return true unless agent_from_bot

            # If the bot's agent is local to this machine, we own it
            local_agent_names.include?(agent_from_bot)
          end

          # Check if a work item result has an assigned agent.
          # Returns true if the result exists and has a non-empty agent field.
          def work_item_has_agent?(result)
            return false unless result

            agent = result[1]["agent"]
            agent && !agent.empty?
          end

          # Resolve agent override from a work item for PR comment dispatch.
          # Returns:
          #   - A Rack response array if dispatch should be skipped (remote agent owns it)
          #   - An agent name string if the work item agent should override the default
          #   - nil if no override needed
          def resolve_comment_agent_override(result, current_agent, pr_number)
            _, card_info = result
            work_item_agent = card_info["agent"]
            return nil unless work_item_agent

            unless local_agent_names.include?(work_item_agent)
              LOG.info "[GitHub] PR ##{pr_number} assigned to remote agent #{work_item_agent} — skipping dispatch"
              return [200, { status: "ignored", reason: "work item owned by remote agent" }.to_json]
            end

            if work_item_agent.downcase != current_agent.downcase
              LOG.info "[GitHub] Work item agent override: #{work_item_agent} (project default: #{current_agent})"
              return work_item_agent
            end

            nil
          end

          # Check if a branch exists as a local worktree or local branch.
          # Used to determine if this machine should handle a PR when there's no work item.
          #
          # @param repo_path [String] Path to the main repo
          # @param branch [String] Branch name to check
          # @return [Boolean] True if the branch exists locally
          def branch_exists_locally?(repo_path, branch)
            return false unless repo_path && File.directory?(repo_path)

            # Check if branch exists in any local worktree
            output, status = Open3.capture2("git", "worktree", "list", "--porcelain", chdir: repo_path)
            return false unless status.success?

            output.each_line do |line|
              if line.start_with?("branch refs/heads/")
                wt_branch = line.sub("branch refs/heads/", "").strip
                return true if wt_branch == branch
              end
            end

            # Also check if it's a local branch (not in a separate worktree)
            _, status = Open3.capture2("git", "rev-parse", "--verify", "refs/heads/#{branch}",
                                       chdir: repo_path, err: File::NULL)
            status.success?
          end

          # Extract a Brainiac agent display name from a GitHub bot login.
          # Bot logins follow the pattern "<name>-brainiac[bot]" or "<name>-brainiac".
          # Returns the matched agent display name, or nil if not a known agent bot.
          def agent_name_from_bot_login(bot_login)
            return nil unless bot_login

            # Normalize: remove [bot] suffix, lowercase
            normalized = bot_login.to_s.downcase.delete_suffix("[bot]").strip

            # Match against known agents — bot logins are "<agent>-brainiac"
            all_agent_names.each do |name|
              return name if normalized == "#{name.downcase}-brainiac"
              return name if normalized == name.downcase
            end

            nil
          end

          # Generate a GH_TOKEN env var for the agent process so `gh` CLI
          # authenticates as the app bot instead of the user's personal account.
          # Falls back to the shared "brainiac" app if the agent's own app isn't configured.
          # Returns empty hash if no app credentials are available at all.
          def github_agent_env(agent_name, repo_name)
            # Try agent's own app first, fall back to shared "brainiac" app
            effective_agent = if AppClient.configured?(agent_name)
                                agent_name
                              elsif AppClient.configured?("brainiac")
                                LOG.info "[GitHub] Agent #{agent_name} has no app configured, falling back to shared brainiac app"
                                "brainiac"
                              end
            return {} unless effective_agent

            repo_owner = repo_name.split("/").first
            token = AppClient.installation_token_for(effective_agent, repo_owner: repo_owner)
            return {} unless token

            { "GH_TOKEN" => token }
          rescue StandardError => e
            LOG.warn "[GitHub] Could not generate agent token: #{e.message}"
            {}
          end

          # Extract the card number from a work item info hash, supporting both
          # the old flat format ("number") and new source-based format ("sources.fizzy.card_number").
          def extract_card_number(card_info)
            card_info["number"] || card_info.dig("sources", "fizzy", "card_number")
          end

          # Resolve the agent name from a work item, falling back to the project default.
          # Work items track which agent is assigned (e.g. GLaDOS opened the PR), so
          # comments/reviews should route to that agent rather than the project default.
          def resolve_work_item_agent(card_info, project_config)
            work_item_agent = card_info["agent"] if card_info
            if work_item_agent && local_agent_names.include?(work_item_agent)
              work_item_agent
            else
              agent_name_for(project_config)
            end
          end

          # Fetch the head branch name of a PR using the GitHub App or `gh` CLI.
          def fetch_pr_branch(repo_name, pr_number, agent_name, project_config)
            if AppClient.configured?(agent_name)
              pr_response = AppClient.get("/repos/#{repo_name}/pulls/#{pr_number}", agent_key: agent_name)
              pr_response.dig("head", "ref")
            else
              pr_data = run_cmd("gh", "api", "/repos/#{repo_name}/pulls/#{pr_number}", "--jq", "{branch: .head.ref}",
                                chdir: project_config["repo_path"])
              JSON.parse(pr_data)["branch"]
            end
          end

          # Resolve the card number and worktree for a PR comment.
          # Returns [card_number, worktree_path] on success, or a Rack response array
          # (to be returned early) when the comment should be ignored.
          def resolve_comment_worktree(result, mentioned, agent_name, pr_number, project_config)
            return [nil, project_config["repo_path"]] unless result

            _, card_info = result
            card_number = extract_card_number(card_info)
            worktree = card_info["worktree"]

            is_mention = mentioned && mentioned.downcase == agent_name.downcase
            if is_mention
              worktree = project_config["repo_path"] unless worktree && File.directory?(worktree)
            else
              unless worktree && File.directory?(worktree)
                LOG.info "No active worktree for PR ##{pr_number}, ignoring comment"
                return [200, { status: "ignored", reason: "no active worktree" }.to_json]
              end
            end

            [card_number, worktree]
          end

          # Detect an agent mention in a GitHub PR comment using syntax that
          # avoids tagging real GitHub users.
          #
          # Supported patterns (case-insensitive):
          #   "Threepio, review this"        — agent name + comma at the start of text
          #   "/ask Threepio review"         — /ask followed by agent name
          #   "/Threepio review this"        — slash followed by agent name
          #   "@threepio-brainiac review"    — @name-brainiac (matches bot username pattern)
          #
          # Returns the display name of the matched agent, or nil.
          def detect_github_mention(text)
            return nil if text.nil? || text.strip.empty?

            downcased = text.strip.downcase
            agent_names = all_agent_names

            agent_names.each do |name|
              name_lower = name.downcase

              # Pattern: "Name, ..." at the start (vocative)
              return name if downcased.match?(/\A#{Regexp.escape(name_lower)}\s*,/)

              # Pattern: "/ask Name ..."
              return name if downcased.match?(%r{\A/ask\s+#{Regexp.escape(name_lower)}\b})

              # Pattern: "/Name ..."
              return name if downcased.match?(%r{\A/#{Regexp.escape(name_lower)}\b})

              # Pattern: "@Name-brainiac ..." (matches the bot account naming convention)
              return name if downcased.match?(/@#{Regexp.escape(name_lower)}-brainiac\b/)
            end

            nil
          end

          # Determine if a bot comment should be ignored by this machine.
          # Returns a Rack response array if the comment should be ignored, or nil if it should be processed.
          #
          # Ignores:
          # 1. Self-triggered: bot matches the dispatching agent (prevents loops)
          # 2. Remote agent: bot matches a known agent that isn't local (other machine handles it)
          # Allows: cross-agent LOCAL bot comments (e.g. GLaDOS commenting on Galen's PR)
          # Records a dispatch attempt; true when the (repo, PR, agent) is over the limit.
          def comment_dispatch_throttled?(repo_name, pr_number, agent_name)
            key = [repo_name, pr_number, agent_name.to_s.downcase]
            now = Time.now.to_f
            COMMENT_DISPATCH_LOCK.synchronize do
              times = COMMENT_DISPATCH_TIMES[key]
              times.reject! { |t| now - t > COMMENT_DISPATCH_WINDOW }
              return true if times.size >= COMMENT_DISPATCH_LIMIT

              times << now
              false
            end
          end

          def bot_comment_ignore_reason(comment_user, comment_user_type, agent_name, pr_number)
            return nil unless comment_user_type == "Bot"

            if own_bot_comment?(comment_user, agent_name)
              LOG.info "Ignoring self-triggered bot comment from #{comment_user} (agent: #{agent_name})"
              return [200, { status: "ignored", reason: "self-triggered bot comment" }.to_json]
            end

            commenting_agent = agent_name_from_bot_login(comment_user)
            if commenting_agent && !local_agent_names.include?(commenting_agent)
              LOG.info "[GitHub] Ignoring comment from remote agent bot #{comment_user} (agent: #{commenting_agent}) on PR ##{pr_number}"
              return [200, { status: "ignored", reason: "remote agent bot comment" }.to_json]
            end

            nil
          end

          # Check if a bot comment is from the same agent that would handle this PR.
          # e.g. "galen-brainiac[bot]" is a self-trigger for agent "Galen",
          # but "glados-brainiac[bot]" is a cross-agent request and should be processed.
          def own_bot_comment?(bot_login, agent_name)
            # Bot logins are like "galen-brainiac[bot]" — check if it starts with the agent name
            normalized_login = bot_login.to_s.downcase.delete_suffix("[bot]")
            normalized_agent = agent_name.to_s.downcase
            normalized_login.start_with?(normalized_agent)
          end

          # Extract PRs array from a work item, supporting both old flat format and new source-based format.
          def extract_prs(card_info)
            card_info.dig("sources", "github", "prs") || card_info["prs"] || []
          end

          # Store PRs in the correct location based on the work item format.
          def store_prs(card_info, prs)
            if card_info.key?("sources")
              card_info["sources"] ||= {}
              card_info["sources"]["github"] ||= {}
              card_info["sources"]["github"]["prs"] = prs
            else
              card_info["prs"] = prs
            end
          end

          def process_merged_pr(card_info, card_number, branch, pull_request, pr_url, pr_title, project_key, project_config, repo_path)
            mark_work_item_merged(card_number)

            # Destroy ephemeral Belt environment BEFORE worktree cleanup (infrastructure lives in worktree)
            maybe_destroy_ephemeral_belt_env(
              card_info: card_info, card_number: card_number, project_key: project_key
            )

            cleanup_work_item_worktrees(card_number, repo_path: repo_path,
                                                     primary_worktree: card_info["worktree"], primary_branch: branch)

            Brainiac.emit(:pr_merged,
                          card_number: card_number, card_info: card_info,
                          branch: branch, pull_request: pull_request,
                          pr_url: pr_url, pr_title: pr_title,
                          project_key: project_key, project_config: project_config, repo_path: repo_path)
          end

          def track_pr_in_work_items(payload)
            pr = payload["pull_request"]
            branch = pr.dig("head", "ref")
            pr_number = pr["number"]
            pr_url = pr["html_url"]

            result = find_work_item_by_branch(branch)
            unless result
              LOG.info "[PR Track] No card found for branch #{branch}"
              return
            end

            internal_id, card_info = result
            prs = extract_prs(card_info)
            return if prs.any? { |p| p["number"] == pr_number }

            prs << { "number" => pr_number, "url" => pr_url }
            store_prs(card_info, prs)

            map = load_work_item_map
            map[internal_id] = card_info
            save_work_item_map(map)
            LOG.info "[PR Track] Tracked PR ##{pr_number} on card ##{extract_card_number(card_info)} (branch: #{branch})"
          end

          def dispatch_pr_comment(card_number, card_key, pr_number, comment_id, comment_user, comment_body,
                                  repo_name, worktree, project_key, project_config, agent_name: nil)
            agent_name ||= agent_name_for(project_config)

            Thread.new do
              if AppClient.configured?(agent_name)
                AppClient.create_comment_reaction(repo_name, comment_id, "eyes", agent_key: agent_name)
              else
                run_cmd("gh", "api", "-X", "POST", "/repos/#{repo_name}/issues/comments/#{comment_id}/reactions",
                        "-f", "content=eyes", "-H", "Accept: application/vnd.github+json", chdir: worktree)
              end
            rescue StandardError => e
              LOG.warn "Could not add reaction to comment: #{e.message}"
            end

            prompt = render_prompt(Prompts::PR_COMMENT,
                                   { "CARD_NUMBER" => card_number || "PR-#{pr_number}",
                                     "CARD_ID" => card_number || "PR-#{pr_number}",
                                     "COMMENT_CREATOR" => comment_user, "COMMENT_BODY" => comment_body,
                                     "PR_NUMBER" => pr_number.to_s, "WORKTREE_PATH" => worktree },
                                   brain_context: build_brain_context(agent_name: agent_name, card_number: card_number,
                                                                      project_key: project_key, comment_body: comment_body),
                                   agent_name: agent_name, channel: :github)

            intent_ctx = fetch_pr_intent_context(pr_number, repo_name, agent_name)
            agent_env = github_agent_env(agent_name, repo_name)
            run_agent_opts = { project_config: project_config, chdir: worktree,
                               log_name: "pr-comment-#{pr_number}",
                               agent_name: agent_name, source: :github,
                               source_context: { pr_number: pr_number, repo_name: repo_name, work_dir: worktree },
                               message: comment_body, channel: "GitHub PR comment",
                               context: intent_ctx }
            work_item_id = find_work_item_by_worktree(worktree)&.first if respond_to?(:find_work_item_by_worktree, true)
            run_agent_opts.merge!(dispatch_override_opts(project_config, comment_body, agent_name, work_item_id))
            run_agent_opts[:env] = agent_env if method(:run_agent).parameters.flatten.include?(:env)
            pid, log_file = run_agent(prompt, **run_agent_opts)
            return unless pid

            register_session(card_key, pid, log_file: log_file, agent_name: agent_name,
                                               title: "PR ##{pr_number}: #{comment_body}")
          end

          def dispatch_pr_review(card_number, card_key, card_info, pr_number, review, reviewer,
                                 repo_name, project_key, project_config, repo_path, work_item_id: nil)
            review_id = review["id"]
            agent_name = resolve_work_item_agent(card_info, project_config)

            Thread.new do
              # GitHub has no reactions endpoint for PR reviews, so react on the
              # PR itself (PRs are issues under the hood) to signal "on it".
              if AppClient.configured?(agent_name)
                AppClient.create_pr_reaction(repo_name, pr_number, "eyes", agent_key: agent_name)
              else
                run_cmd("gh", "api", "-X", "POST", "/repos/#{repo_name}/issues/#{pr_number}/reactions",
                        "-f", "content=eyes", "-H", "Accept: application/vnd.github+json", chdir: repo_path)
              end

              react_to_review_comments(review_id, pr_number, repo_name, repo_path, agent_name)
            rescue StandardError => e
              LOG.warn "Could not add reaction to review: #{e.message}"
            end

            Brainiac.emit(:pr_review_received, card_number: card_number, reviewer: reviewer,
                                               agent_name: agent_name, project_config: project_config, repo_path: repo_path)

            review_context = build_review_context(reviewer, review, pr_number, repo_name, agent_name)
            worktree = card_info["worktree"]
            work_dir = worktree && File.directory?(worktree) ? worktree : repo_path

            prompt = render_prompt(Prompts::PR_REVIEW,
                                   { "CARD_NUMBER" => card_number || "PR-#{pr_number}",
                                     "CARD_ID" => card_number || "PR-#{pr_number}",
                                     "COMMENT_CREATOR" => reviewer, "REVIEW_CONTEXT" => review_context,
                                     "PR_NUMBER" => pr_number.to_s, "WORKTREE_PATH" => work_dir },
                                   brain_context: build_brain_context(agent_name: agent_name, card_number: card_number,
                                                                      project_key: project_key),
                                   agent_name: agent_name, channel: :github)

            agent_env = github_agent_env(agent_name, repo_name)
            run_agent_opts = { project_config: project_config, chdir: work_dir,
                               log_name: "review-#{card_number || "pr-#{pr_number}"}",
                               agent_name: agent_name,
                               source: :github,
                               source_context: { pr_number: pr_number, repo_name: repo_name, work_dir: work_dir },
                               message: review["body"], channel: "GitHub PR review",
                               context: fetch_pr_intent_context(pr_number, repo_name, agent_name) }
            run_agent_opts.merge!(dispatch_override_opts(project_config, review["body"].to_s, agent_name, work_item_id))
            run_agent_opts[:env] = agent_env if method(:run_agent).parameters.flatten.include?(:env)
            pid, log_file = run_agent(prompt, **run_agent_opts)
            return unless pid

            register_session(card_key, pid, log_file: log_file, agent_name: agent_name,
                                               title: "PR ##{pr_number} review: #{review['body']}")
          end

          # run_agent options for the CLI provider, model, effort and profile of a dispatch.
          # Core's resolve_dispatch_overrides parses the [cli:X]/[model]/[effort:X]/[p:X] tags,
          # falls back to the work item's stored overrides (so a card switched to claude in
          # Fizzy stays on claude for PR comments), resolves the model through the provider
          # that will actually run, and persists new tags. Older core builds lack it, so fall
          # back to the per-tag detectors there.
          def dispatch_override_opts(project_config, text, agent_name, work_item_id)
            supported = method(:run_agent).parameters.flatten
            opts = if respond_to?(:resolve_dispatch_overrides, true)
                     overrides = resolve_dispatch_overrides(project_config, text: text, agent_name: agent_name,
                                                                            work_item_id: work_item_id)
                     { cli_provider: overrides[:cli_provider], model: overrides[:model], effort: overrides[:effort],
                       profile: overrides[:profile], explicit_model: overrides[:explicit_model] }
                   else
                     legacy_override_opts(project_config, text)
                   end
            opts.compact.slice(*supported)
          end

          def legacy_override_opts(project_config, text)
            cli_provider = respond_to?(:detect_cli_provider, true) ? detect_cli_provider(text: text) : nil
            if respond_to?(:detect_model_explicit, true)
              model, explicit = detect_model_explicit(project_config, text: text, cli_provider_override: cli_provider)
            else
              model = detect_model(project_config, text: text)
            end
            { cli_provider: cli_provider, model: model, explicit_model: explicit,
              effort: detect_effort(project_config, text: text) }
          end

          def build_review_context(reviewer, review, pr_number, repo_name, agent_key = nil)
            context = "GitHub PR Review from @#{reviewer}:\n\n"
            context += "Review body:\n#{review["body"]}\n\n" if review["body"] && !review["body"].empty?

            review_comments = fetch_pr_review_comments(pr_number, repo_name, agent_key)
            if review_comments.any?
              context += "Line-specific comments:\n"
              review_comments.each do |comment|
                context += "- #{comment["path"]}:#{comment["line"]} (@#{comment["user"]}): #{comment["body"]}\n"
              end
            end
            context
          end

          def fetch_pr_review_comments(pr_number, repo, agent_key = nil)
            if AppClient.configured?(agent_key)
              response = AppClient.get("/repos/#{repo}/pulls/#{pr_number}/comments", agent_key: agent_key)
              # Response is an array of comment objects
              response.map { |c| { "path" => c["path"], "line" => c["line"], "body" => c["body"], "user" => c.dig("user", "login") } }
            else
              output = run_cmd("gh", "api", "/repos/#{repo}/pulls/#{pr_number}/comments",
                               "--jq", ".[] | {path, line, body, user: .user.login}",
                               chdir: PROJECTS.values.first&.dig("repo_path") || Dir.pwd)
              output.lines.map { |line| JSON.parse(line) }
            end
          rescue StandardError => e
            LOG.warn "Could not fetch PR review comments: #{e.message}"
            []
          end

          # React with 👀 to each individual comment in a review submission.
          # This makes reactions visible on line-level file comments, not just the review wrapper.
          def react_to_review_comments(review_id, pr_number, repo_name, repo_path, agent_key = nil)
            if AppClient.configured?(agent_key)
              comments = AppClient.get("/repos/#{repo_name}/pulls/#{pr_number}/reviews/#{review_id}/comments", agent_key: agent_key)
              comment_ids = comments.map { |c| c["id"] }
            else
              output = run_cmd("gh", "api", "/repos/#{repo_name}/pulls/#{pr_number}/reviews/#{review_id}/comments",
                               "--jq", ".[].id", chdir: repo_path)
              comment_ids = output.lines.map(&:strip).reject(&:empty?)
            end

            comment_ids.each do |comment_id|
              if AppClient.configured?(agent_key)
                AppClient.create_comment_reaction(repo_name, comment_id, "eyes", agent_key: agent_key)
              else
                run_cmd("gh", "api", "-X", "POST", "/repos/#{repo_name}/pulls/comments/#{comment_id}/reactions",
                        "-f", "content=eyes", "-H", "Accept: application/vnd.github+json", chdir: repo_path)
              end
            end
          rescue StandardError => e
            LOG.warn "Could not react to review comments: #{e.message}"
          end

          # Lightweight recent PR comment context for intent classification.
          # Returns "author: message" format (last 5 issue comments on the PR).
          def fetch_pr_intent_context(pr_number, repo_name, agent_key = nil)
            if AppClient.configured?(agent_key)
              comments = AppClient.get("/repos/#{repo_name}/issues/#{pr_number}/comments", agent_key: agent_key)
              entries = comments.last(5).map { |c| "#{c.dig("user", "login")}: #{c["body"]&.slice(0, 200)}" }
              return nil if entries.empty?

              entries.join("\n")
            else
              output = run_cmd("gh", "api", "/repos/#{repo_name}/issues/#{pr_number}/comments",
                               "--jq", ".[-5:] | .[] | \"\\(.user.login): \\(.body[0:200])\"",
                               chdir: PROJECTS.values.first&.dig("repo_path") || Dir.pwd)
              return nil if output.strip.empty?

              output.strip
            end
          rescue StandardError => e
            LOG.warn "[GitHub] Could not fetch intent context for PR ##{pr_number}: #{e.message}" if defined?(LOG)
            nil
          end

          def close_uat_cards_after_deploy(project_key, project_config)
            results = Brainiac.emit(:production_deployed, project_key: project_key, project_config: project_config)
            closed_cards = results.flatten.compact

            if closed_cards.any?
              Notifications.send_deploy(project_key, closed_cards)
              LOG.info "Prod deploy complete — closed #{closed_cards.size} cards"
            else
              LOG.info "Prod deploy processed — no cards closed (plugin may not be installed)"
            end

            [200, { status: "processed", action: "prod_deploy", closed_cards: closed_cards.map { |c| c[:number] }, project: project_key }.to_json]
          end

          # Destroy ephemeral Belt environment on PR merge.
          # Must be called BEFORE worktree cleanup since infrastructure lives in the worktree.
          def maybe_destroy_ephemeral_belt_env(card_info:, card_number:, project_key:)
            unless defined?(BeltConfig) && defined?(BeltEnvironment)
              LOG.debug "[EphemeralEnv] Belt utilities not available — skipping env destruction"
              return
            end

            env_name = BeltConfig.ephemeral_env_for_card(card_number)
            worktree = card_info&.dig("worktree")

            unless ephemeral_env_present?(worktree: worktree, env_name: env_name)
              LOG.debug "[EphemeralEnv] No ephemeral env '#{env_name}' found for card ##{card_number}"
              return
            end

            unless worktree && File.directory?(worktree)
              LOG.warn "[EphemeralEnv] Cannot destroy '#{env_name}' — worktree not found"
              return
            end

            LOG.info "[EphemeralEnv] Destroying ephemeral environment '#{env_name}' for card ##{card_number}"
            BeltEnvironment.destroy_environment(worktree: worktree, env_name: env_name)
          rescue StandardError => e
            LOG.error "[EphemeralEnv] Error destroying ephemeral env: #{e.message}"
          end

          # Redeploy to ephemeral Belt environment on PR sync (new commits pushed).
          # Only redeploys if an ephemeral env already exists for this card.
          def maybe_redeploy_ephemeral_belt_env(card_info:, card_number:, worktree:, base_branch: nil)
            return false unless defined?(BeltConfig) && defined?(BeltEnvironment)
            return false unless belt_app_worktree?(worktree)

            env_name = BeltConfig.ephemeral_env_for_card(card_number)

            unless ephemeral_env_present?(worktree: worktree, env_name: env_name)
              LOG.debug "[EphemeralEnv] No ephemeral env '#{env_name}' for card ##{card_number} — skipping redeploy"
              return false
            end

            LOG.info "[EphemeralEnv] Redeploying to ephemeral environment '#{env_name}' (PR sync)"

            frontend_only = BeltEnvironment.frontend_only_changes?(worktree: worktree, base_branch: base_branch)
            BeltEnvironment.deploy(worktree: worktree, env_name: env_name, frontend_only: frontend_only)
            true
          rescue StandardError => e
            LOG.error "[EphemeralEnv] Error redeploying ephemeral env: #{e.message}"
            false
          end

          # Redeploy an epic's ephemeral Belt environment.
          #
          # Epic envs aren't keyed by card number — they're tracked in
          # ephemeral_envs.json with `epic_branch` / `epic_pr` fields. This
          # resolves the env by matching the head branch (PR sync / push) or the
          # PR url (child merge into the epic branch), then redeploys its worktree.
          #
          # @param branch [String, nil] Head branch of the synced PR
          # @param base_branch [String, nil] Base branch (for merge-triggered redeploys)
          # @return [Boolean] true if a redeploy was attempted
          def maybe_redeploy_epic_ephemeral_env(branch: nil, base_branch: nil)
            return false unless defined?(BeltConfig) && defined?(BeltEnvironment)

            # Trigger #1: a push/synchronize on the epic PR branch itself.
            # Trigger #2: a child PR merging *into* the epic branch (base match).
            match = BeltConfig.epic_env_for_branch(branch) ||
                    BeltConfig.epic_env_for_branch(base_branch)
            return false unless match

            env_name, entry = match
            worktree = entry["worktree"]

            unless worktree && File.directory?(worktree)
              LOG.warn "[EphemeralEnv] Epic env '#{env_name}' worktree missing: #{worktree.inspect} — skipping redeploy"
              return false
            end
            return false unless belt_app_worktree?(worktree)

            unless ephemeral_env_present?(worktree: worktree, env_name: env_name)
              LOG.debug "[EphemeralEnv] Epic env '#{env_name}' not configured in worktree — skipping redeploy"
              return false
            end

            # Pull latest into the epic worktree so the deploy reflects the new commits.
            system("git", "pull", "--ff-only", chdir: worktree)

            LOG.info "[EphemeralEnv] Redeploying epic environment '#{env_name}' (branch: #{branch || base_branch})"

            # No reliable per-push base for an epic worktree, so let the diff base
            # fall back to origin/HEAD → origin/main → origin/master.
            frontend_only = BeltEnvironment.frontend_only_changes?(worktree: worktree)
            BeltEnvironment.deploy(worktree: worktree, env_name: env_name, frontend_only: frontend_only)
            true
          rescue StandardError => e
            LOG.error "[EphemeralEnv] Error redeploying epic env: #{e.message}"
            false
          end

          def belt_app_worktree?(worktree)
            BeltEnvironment.respond_to?(:belt_app?) && BeltEnvironment.belt_app?(worktree)
          end

          # Worktree infrastructure/<env>/ is the source of truth; tracking JSON is a fallback.
          def ephemeral_env_present?(worktree:, env_name:)
            if BeltEnvironment.respond_to?(:environment_configured?) &&
               BeltEnvironment.environment_configured?(worktree: worktree, env_name: env_name)
              return true
            end

            BeltConfig.ephemeral_env?(env_name)
          end
        end
      end
    end
  end
end
