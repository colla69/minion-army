#!/usr/bin/env bash
# Tests the scripts of the working loop. Needs no network and never starts Claude.
# Each case runs a copy of the engine against a made-up project in a local origin, with a fake gh and a
# fake claude first on PATH. The fake gh answers from the rules of the case and logs each call.
# Usage: tests/loop-test.sh
set -uo pipefail

source_root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
REPO=colla69/demo
# The scripts commit, as in a release. A test machine, such as a CI runner, may have no git identity.
test_identity() {
  export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.org
  export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.org
}
test_identity

check() { # description, command...
  local description=$1
  shift
  if "$@"; then
    echo "ok: $description"
  else
    echo "FAILED: $description" >&2
    failures=$((failures + 1))
  fi
}
logged() { grep -qF -- "$1" "$case_dir/gh.log"; }
logged_anywhere() { local text; for text; do grep -qF -- "$text" "$work"/*/gh.log || return 1; done; }
not_logged() { ! grep -qF -- "$1" "$case_dir/gh.log" 2>/dev/null; }
claude_ran() { grep -qF -- "$1" "$case_dir/claude.log" 2>/dev/null; }
claude_never_ran() { [[ ! -s "$case_dir/claude.log" ]]; }
not_claude_ran() { ! claude_ran "$1"; }

# Creates a copy of the engine, the fakes, and a project whose dev branch holds a .minion folder.
# Without "bare", the project gets a config and a deploy-dev hook. With "bare", it has no .minion folder.
new_case() { # name, [bare]
  case_dir=$work/$1
  engine=$case_dir/engine
  seed=$case_dir/seed
  origin=$case_dir/remote/$REPO.git
  project=$case_dir/cache/minion-army/projects/${REPO/\//__}
  mkdir -p "$case_dir/bin" "$engine" "$seed/.minion/hooks" "$project"
  : >"$case_dir/gh.log"
  cp -r "$source_root/scripts" "$source_root/plugin" "$engine/"

  cat >"$case_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf "%s" "$*" | tr "\n" " " >>"$FAKE/gh.log"; echo >>"$FAKE/gh.log" # one line for each call
source "$FAKE/rules.sh"
respond "$@"
EOF
  cat >"$case_dir/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "$* TIMEOUT=${BASH_DEFAULT_TIMEOUT_MS:-}/${BASH_MAX_TIMEOUT_MS:-}" >>"$FAKE/claude.log"
if [[ -f "$FAKE/claude-action.sh" ]]; then source "$FAKE/claude-action.sh"; fi
EOF
  # Stands in for curl, which sends the Telegram messages. It logs the arguments and the config file.
  cat >"$case_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
{ echo "$*"; while [[ $# -gt 0 ]]; do [[ "$1" == -K ]] && cat "$2"; shift; done; } >>"$FAKE/curl.log"
EOF
  # Stands in for systemd-run: it notes the unit and runs the slot at once, with the given variables.
  cat >"$case_dir/bin/fake-start" <<'EOF'
#!/usr/bin/env bash
variables=()
while [[ "$1" == --* ]]; do
  case "$1" in
    --unit=*) echo "${1#--unit=}" >>"$FAKE/units.log" ;;
    --setenv=*) variables+=("${1#--setenv=}") ;;
  esac
  shift
done
env "${variables[@]}" "$@"
EOF
  chmod +x "$case_dir/bin/"*
  echo 'respond() { :; }' >"$case_dir/rules.sh"
  echo "REPOS=($REPO)" >"$case_dir/machine.conf"

  if [[ "${2:-}" == bare ]]; then
    echo "made-up project" >"$seed/README.md"
    rm -rf "$seed/.minion"
  else
    echo "WORKER_TOOLS=('Bash(make test)')" >"$seed/.minion/config.sh"
    printf '#!/usr/bin/env bash\necho deployed >>"$FAKE/deploy.log"\n' >"$seed/.minion/hooks/deploy-dev"
    chmod +x "$seed/.minion/hooks/deploy-dev"
  fi
  commit_seed "made-up start"
  git init -q --bare "$origin"
  git -C "$seed" remote add origin "$origin"
  git -C "$seed" push -q origin dev
  git -C "$seed" push -q origin dev:refs/pull/116/head
  sha=$(git -C "$seed" rev-parse dev)
  # The dev environment already runs this commit, so only a new commit deploys.
  echo "$sha" >"$project/dev-deployed"
}

# Commits the files of the seed to dev. A case that changes the project calls it again, then push_seed.
commit_seed() { # message
  [[ -d "$seed/.git" ]] || git init -q -b dev "$seed"
  git -C "$seed" add -A
  git -C "$seed" -c user.email=test@example.org -c user.name=Test commit -q --allow-empty -m "$1"
}
push_seed() { git -C "$seed" push -q origin dev; sha=$(git -C "$seed" rev-parse dev); }

run() { # script, arguments...
  local script=$1
  shift
  FAKE=$case_dir PATH="$case_dir/bin:$PATH" XDG_CACHE_HOME=$case_dir/cache \
    AGENT_START=$case_dir/bin/fake-start MINION_CONFIG=$case_dir/machine.conf \
    MINION_REMOTE_BASE=$case_dir/remote MINION_REPO=$REPO \
    "$engine/scripts/$script" "$@" >"$case_dir/out.log" 2>&1
}
units() { sort "$case_dir/units.log" 2>/dev/null | tr '\n' ' '; }
state() { echo "$case_dir/cache/minion-army"; }
# Holds the lock of a slot in the background, as a slot that runs.
hold_slot() { # slot
  mkdir -p "$(state)"
  flock "$(state)/slot-$1.lock" sleep 60 &
  holders+=($!)
  sleep 0.3
}
holders=()
stop_holders() { kill "${holders[@]}" 2>/dev/null; wait 2>/dev/null; holders=(); }

work_rules() { # issue, [pull request branch and url, as tab-separated lines]
  cat >"$case_dir/rules.sh" <<EOF
respond() {
  case "\$*" in
    "issue list"*) echo $1 ;;
    *dependencies/blocked_by*) echo 0 ;;
    "issue view $1"*) echo true ;;
    "pr list"*) printf '${2:-}' ;;
  esac
}
EOF
}

# A loop round with no work at all calls no Claude.
new_case idle
run agent-loop.sh
check "an idle round calls no Claude" claude_never_ran
check "an idle round deploys nothing" test ! -e "$case_dir/deploy.log"
check "an idle round clones the project" test -f "$project/clone/.minion/config.sh"
check "an idle round starts no slot" test -z "$(units)"
calls() { grep -cE -- "$1" "$case_dir/gh.log"; } # regular expression
check "a round looks once for pull requests" test "$(calls '^pr list .*--base dev .*owner_comment_waits')" -eq 1
check "a round looks once for issues" test "$(calls '^issue list .*env.LABEL')" -eq 1

# The round hands each job to one free slot. These rules have 3 jobs of each kind.
many_jobs() {
  cat >"$case_dir/rules.sh" <<'RULES'
respond() {
  case "$*" in
    "pr list"*owner_comment_waits*) printf 'fix\t1\ta\nreview\t2\tb\nfix\t3\tc\nreview\t4\td\nfix\t5\te\nreview\t6\tf\nnone\t7\tg\n' ;;
    "issue list"*) printf '11\n12\n13\n' ;;
    *dependencies/blocked_by*) echo 0 ;;
    "pr checks"*) echo pass ;;
  esac
}
RULES
  # A slot that only notes its job, as a slot that still runs when the round ends.
  cat >"$case_dir/bin/fake-start" <<'START'
#!/usr/bin/env bash
for part in "$@"; do case "$part" in --unit=*) unit=${part#--unit=minion-army-} ;; esac; done
echo "$unit ${*: -3}" >>"$FAKE/jobs.log"
START
}
jobs_of() { sort "$case_dir/jobs.log" 2>/dev/null | tr '\n' ' '; }
new_case hand-out
many_jobs
run agent-loop.sh
check "without a slot setting, 2 slots of each kind get the oldest jobs" test "$(jobs_of)" = \
  "fix-1 fix $REPO 1 fix-2 fix $REPO 3 review-1 review $REPO 2 review-2 review $REPO 4 work-1 work $REPO 11 work-2 work $REPO 12 "
check "each job is claimed before its slot starts" grep -qx "$REPO issue 12" "$(state)/claims/work-2"
check "the lookup for 6 slots is one call" test "$(calls '^pr list .*owner_comment_waits')" -eq 1
rm "$case_dir/jobs.log"
for slot in fix-1 fix-2 review-1 review-2 work-1 work-2; do hold_slot "$slot"; done
: >"$case_dir/gh.log"
run agent-loop.sh
check "a round with no free slot looks for no work" test "$(calls 'owner_comment_waits|env.LABEL')" -eq 0
printf 'WORKERS=3\nFIXERS=3\nREVIEWERS=3\n' >>"$case_dir/machine.conf"
run agent-loop.sh
stop_holders
check "the next round hands out no job twice" \
  test "$(jobs_of)" = "fix-3 fix $REPO 5 review-3 review $REPO 6 work-3 work $REPO 13 "

# The free slots go to the project with the fewest running jobs first.
new_case fair-projects
many_jobs
mkdir -p "$(state)/claims"
other=$case_dir/remote/colla69/other.git
git clone -q --bare "$origin" "$other"
printf 'REPOS=(colla69/demo colla69/other)\nWORKERS=4\nFIXERS=0\nREVIEWERS=0\n' >"$case_dir/machine.conf"
echo "$REPO issue 11" >"$(state)/claims/work-1"
echo "$REPO issue 12" >"$(state)/claims/work-2"
hold_slot work-1
hold_slot work-2
run agent-loop.sh
stop_holders
check "a project with running jobs waits for the other project" \
  test "$(jobs_of)" = "work-3 work colla69/other 11 work-4 work colla69/other 12 "

# The rate limit of GitHub makes a call wait. The fake refuses the first 2 calls that set a label.
new_case rate-limit
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
cat >>"$case_dir/rules.sh" <<'EOF'
eval "other_$(declare -f respond)"
respond() {
  case "$*" in
    "api rate_limit"*) echo $(($(date +%s) + 1)) ;;
    "pr edit"*)
      echo x >>"$FAKE/refused"
      (($(wc -l <"$FAKE/refused") > 2)) || { echo "GraphQL: API rate limit exceeded for user ID 1." >&2; return 1; }
      ;;
    *) other_respond "$@" ;;
  esac
}
EOF
run work-next-issue.sh
status=$?
check "a run that meets the rate limit ends with exit code 0" test "$status" -eq 0
check "a call that the rate limit refused runs again" test "$(wc -l <"$case_dir/refused")" -eq 3
check "the log tells about the rate limit" grep -q "rate limit. Trying again" "$case_dir/out.log"
check "the rate limit brings no needs-input" not_logged "--add-label needs-input"
echo 'respond() { [[ "$*" != "api rate_limit"* ]] || date +%s; if [[ "$1" == pr ]]; then cat >>"$FAKE/body"; echo x >>"$FAKE/tries"; (($(wc -l <"$FAKE/tries") > 1)) || { echo "API rate limit exceeded" >&2; return 1; }; fi; }' >"$case_dir/rules.sh"
echo "made-up body" | FAKE=$case_dir PATH="$engine/scripts/bin:$case_dir/bin:$PATH" gh pr comment 1 --body-file - 2>/dev/null
check "a call that runs again gets its standard input again" test "$(grep -c "made-up body" "$case_dir/body")" -eq 2
echo 'respond() { echo "x $1"; echo "no such thing" >&2; return 4; }' >"$case_dir/rules.sh"
output=$(FAKE=$case_dir PATH="$engine/scripts/bin:$case_dir/bin:$PATH" gh issue view 1 2>&1)
check "another failure of gh passes through at once" test "$? $output" = "4 x issue
no such thing"

broken() { # arguments of gh; prints how often the fake gh ran when each connection breaks
  : >"$case_dir/tries"
  FAKE=$case_dir MINION_RETRY_PAUSE=0 PATH="$engine/scripts/bin:$case_dir/bin:$PATH" gh "$@" >/dev/null 2>&1
  wc -l <"$case_dir/tries"
}
echo 'respond() { echo x >>"$FAKE/tries"; echo "read: connection reset by peer" >&2; return 1; }' >"$case_dir/rules.sh"
check "a call whose connection broke runs 3 times at most" test "$(broken pr view 1)" -eq 3
check "a comment whose connection broke does not run again" test "$(broken pr comment 1 --body x)" -eq 1

new_case few-calls-left
many_jobs
sed -i.bak 's/  case "$\*" in/&\n    "api rate_limit"*) echo 299 ;;/' "$case_dir/rules.sh"
run agent-loop.sh
check "a round near the rate limit starts no slot" test -z "$(jobs_of)"
check "a round near the rate limit says so" grep -q "Only 299 GitHub calls are left" "$case_dir/out.log"

# A failed list of pull requests does not count as "no pull request".
new_case pull-list-fails
work_rules 104
sed -i.bak 's/"pr list"\*) .*/"pr list"*) return 1 ;;/' "$case_dir/rules.sh"
run work-next-issue.sh
check "a failed list of pull requests sets no needs-input" not_logged "--add-label needs-input"
check "a failed list of pull requests keeps the claim for the next round" test -n "$(ls "$(state)/claims")"
run agent-loop.sh
check "the next round puts the issue back in the queue" logged "issue edit 104 --repo $REPO --remove-label in-progress"

# The machine config sets how many slots start.
new_case slot-numbers
many_jobs
printf 'WORKERS=0\nFIXERS=1\nREVIEWERS=1\n' >>"$case_dir/machine.conf"
run agent-loop.sh
check "the machine config sets the number of slots" test "$(jobs_of)" = "fix-1 fix $REPO 1 review-1 review $REPO 2 "
check "without workers, no round looks for issues" not_logged "issue list"

# A whole round with the real slots: the worker and the reviewer run the job that the round gave them.
new_case round-to-slot
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
run agent-loop.sh
check "a slot works on the issue that the round gave it" claude_ran "/minion:work-issue 104"
check "a slot removes its claim at the end" test -z "$(ls "$(state)/claims")"

# A project without .minion/config.sh on dev takes no part.
new_case no-config bare
work_rules 104
run agent-loop.sh
check "a project without a config gets no housekeeping" not_logged "pr list"
check "a project without a config gets no worker" claude_never_ran
check "a project without a config gets no deploy" test ! -e "$case_dir/deploy.log"

# With ACCOUNT, the loop finds the projects itself: each source repository with a config on dev.
new_case discovery
echo "ACCOUNT=colla69" >"$case_dir/machine.conf"
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "repo list colla69"*) printf 'colla69/demo\ncolla69/other\n' ;;
    "api repos/colla69/demo/contents/.minion/config.sh?ref=dev"*) return 0 ;;
    "api repos/colla69/other/contents/.minion/config.sh?ref=dev"*) return 1 ;;
  esac
}
EOF
run agent-loop.sh
check "discovery takes a repository with a config on dev" logged "pr list --repo $REPO"
check "discovery leaves a repository without a config" not_logged "--repo colla69/other"
: >"$case_dir/gh.log"
run agent-loop.sh
check "discovery uses its cache in the next round" not_logged "repo list"
check "the cached project still takes part" logged "pr list --repo $REPO"

# EXCLUDE_REPOS leaves a project out on this machine, whether discovery found it or REPOS lists it.
new_case exclude
printf 'ACCOUNT=colla69\nREPOS=(colla69/listed)\nEXCLUDE_REPOS=(colla69/other colla69/listed)\n' >"$case_dir/machine.conf"
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "repo list colla69"*) printf 'colla69/demo\ncolla69/other\n' ;;
    "api repos/colla69/"*"/contents/.minion/config.sh?ref=dev"*) return 0 ;;
  esac
}
EOF
run agent-loop.sh
check "an excluded project found by discovery takes no part" not_logged "--repo colla69/other"
check "an excluded project of REPOS takes no part" not_logged "--repo colla69/listed"
check "the other found project still takes part" logged "pr list --repo $REPO"

# A failed listing keeps the last list, so a GitHub outage does not drop the projects for an hour.
new_case discovery-fails
echo "ACCOUNT=colla69" >"$case_dir/machine.conf"
echo "colla69/demo" >"$(state)/discovered-colla69"
touch -d "2 hours ago" "$(state)/discovered-colla69" 2>/dev/null ||
  touch -t "$(date -v-2H +%Y%m%d%H%M)" "$(state)/discovered-colla69" # the touch and date of macOS
echo 'respond() { case "$*" in "repo list"*) return 1 ;; esac; }' >"$case_dir/rules.sh"
run agent-loop.sh
check "a failed listing keeps the last list" logged "pr list --repo $REPO"

# init-project.sh creates the labels of the loop in a project.
new_case init
run init-project.sh "$REPO"
check "init creates the label agent-ready" logged "label create agent-ready --repo $REPO"
check "init creates the label needs-owner" logged "label create needs-owner --repo $REPO"

# A slot that still runs is not started again.
new_case busy-slot
many_jobs
hold_slot work-1
run agent-loop.sh
stop_holders
check "a slot that runs is not started again" \
  test "$(jobs_of)" = "fix-1 fix $REPO 1 fix-2 fix $REPO 3 review-1 review $REPO 2 review-2 review $REPO 4 work-2 work $REPO 11 "

# A pull request that another slot reviews is not taken. The next one is.
new_case claimed-pr
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "pr list"*) printf 'review\t116\ta\nreview\t117\tb\n' ;;
    "pr checks"*) echo pending ;;
  esac
}
EOF
mkdir -p "$(state)/claims"
echo "$REPO pr 116" >"$(state)/claims/review-9"
hold_slot review-9
run review-next-pr.sh
stop_holders
check "a review takes the pull request that no other slot has" logged "pr checks 117"
check "a review leaves the pull request of another slot" not_logged "pr checks 116"
check "a review removes its claim at the end" test "$(ls "$(state)/claims")" = review-9

# A claim still counts when grep stops before the last claim file is read. A pipe from cat into
# grep -q then failed under pipefail, and a second slot took the same pull request. The FIFO holds
# back the last file, so the old pipe failed each time.
new_case claimed-pr-slow-claims
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "pr list"*) printf 'review\t116\ta\nreview\t117\tb\n' ;;
    "pr checks"*) echo pending ;;
  esac
}
EOF
mkdir -p "$(state)/claims"
echo "$REPO pr 116" >"$(state)/claims/review-8"
mkfifo "$(state)/claims/review-9"
# For each reader, the writer waits a moment before it writes. stop_holders ends it.
bash -c "while :; do exec 3>'$(state)/claims/review-9'; sleep 0.5; echo '$REPO pr 1' >&3; exec 3>&-; done" 2>/dev/null &
holders+=($!)
hold_slot review-8
run review-next-pr.sh
stop_holders
check "a review leaves a claimed pull request when grep stops early" not_logged "pr checks 116"

# An issue that another slot works on is not taken.
new_case claimed-issue
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "issue list"*) printf '119\n120\n' ;;
    *dependencies/blocked_by*) echo 0 ;;
    "issue view 120"*) echo true ;;
    "pr list"*) printf 'issue-120\thttps://example.org/pull/130\n' ;;
  esac
}
EOF
mkdir -p "$(state)/claims"
echo "$REPO issue 119" >"$(state)/claims/work-9"
hold_slot work-9
run work-next-issue.sh
stop_holders
check "a worker takes the issue that no other slot has" claude_ran "/minion:work-issue 120"
check "a worker may wait for CI" claude_ran "Bash(gh pr checks:*)"
check "a worker may read the log of a failed CI run" claude_ran "Bash(gh run view:*)"
check "a worker may update the body of its pull request" claude_ran "Bash(gh pr edit:*)"

# A slot that stopped during its work leaves a claim. The next round removes it and its label.
new_case stale-claim
mkdir -p "$(state)/claims"
echo "$REPO issue 105" >"$(state)/claims/work-9"
echo "$REPO issue 106" >"$(state)/claims/work-8"
hold_slot work-8
run agent-loop.sh
stop_holders
check "the claim of a stopped slot goes" test ! -e "$(state)/claims/work-9"
check "the issue of a stopped slot loses in-progress" logged "issue edit 105 --repo $REPO --remove-label in-progress"
check "the claim of a slot that runs stays" test -e "$(state)/claims/work-8"

# The worker gets the skills of the engine, the tools and the rules of the project, and the hook runs.
new_case project-parts
echo "MADE-UP-RULE: say hello." >"$seed/.minion/work.md"
printf '#!/usr/bin/env bash\npwd >>"$FAKE/setup.log"\n' >"$seed/.minion/hooks/setup-worktree"
chmod +x "$seed/.minion/hooks/setup-worktree"
commit_seed "made-up project parts"
push_seed
echo "$sha" >"$project/dev-deployed"
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
run work-next-issue.sh
check "the worker gets the skills of the engine" claude_ran "--plugin-dir $engine/plugin"
check "the worker gets the tools of the project" claude_ran "Bash(make test)"
check "the worker gets the rules of the project" claude_ran "MADE-UP-RULE: say hello."
check "the hook setup-worktree runs in the worktree" grep -q "/issue-104$" "$case_dir/setup.log"

# Claude Code loads project plugins only in the folder where they were installed, never in a worktree
# of the engine. So the engine hands each plugin that the project enables to the agent itself.
new_case project-plugins
mkdir -p "$seed/.claude" "$case_dir/plugins/standard" "$case_dir/plugins/everywhere"
cat >"$seed/.claude/settings.json" <<'EOF'
{
  "enabledPlugins": {
    "standard@made-up": true,
    "everywhere@made-up": true,
    "switched-off@made-up": false,
    "not-installed@made-up": true
  }
}
EOF
cat >"$case_dir/installed.json" <<EOF
{"version": 2, "plugins": {
  "standard@made-up": [{"scope": "project", "projectPath": "/somewhere", "installPath": "$case_dir/plugins/standard", "lastUpdated": "2026-11-01T00:00:00Z"}],
  "everywhere@made-up": [{"scope": "user", "installPath": "$case_dir/plugins/everywhere", "lastUpdated": "2026-11-01T00:00:00Z"}],
  "switched-off@made-up": [{"scope": "project", "projectPath": "/somewhere", "installPath": "$case_dir/plugins/standard", "lastUpdated": "2026-11-01T00:00:00Z"}]
}}
EOF
commit_seed "made-up plugins"
push_seed
echo "$sha" >"$project/dev-deployed"
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
MINION_INSTALLED_PLUGINS=$case_dir/installed.json run work-next-issue.sh
check "the worker gets a plugin that the project enables" claude_ran "--plugin-dir $case_dir/plugins/standard"
check "the worker does not get a plugin at user scope twice" not_claude_ran "$case_dir/plugins/everywhere"
check "a missing plugin does not stop the worker" claude_ran "/minion:work-issue 104"
check "a shell command of the worker may run 20 minutes in the foreground" claude_ran "TIMEOUT=1200000/1200000"

# An issue that comes back after needs-input keeps the work that the worker pushed before.
new_case resume-branch
git -C "$seed" switch -q -c issue-104
commit_seed "made-up earlier work"
git -C "$seed" push -q origin issue-104
pushed=$(git -C "$seed" rev-parse issue-104)
git -C "$seed" switch -q dev
echo 'git rev-parse HEAD >"$FAKE/head.log"' >"$case_dir/claude-action.sh"
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
run work-next-issue.sh
check "an issue with a pushed branch issue-N starts from that branch" test "$(cat "$case_dir/head.log")" = "$pushed"
check "the worker may merge dev into its branch" claude_ran "Bash(git merge origin/dev:*)"
check "the worker may fetch dev" claude_ran "Bash(git fetch origin dev)"

new_case fresh-branch
echo 'git rev-parse HEAD >"$FAKE/head.log"' >"$case_dir/claude-action.sh"
work_rules 104 'issue-104\thttps://example.org/pull/116\n'
run work-next-issue.sh
check "an issue without a pushed branch starts from dev" test "$(cat "$case_dir/head.log")" = "$sha"

# The worker names its branch issue-104-annexes. The script still finds the pull request.
new_case branch-suffix
work_rules 104 'issue-10-old\thttps://example.org/pull/10\nissue-104-annexes\thttps://example.org/pull/116\n'
run work-next-issue.sh
status=$?
check "a worker branch issue-N-suffix ends with exit code 0" test "$status" -eq 0
check "a worker branch issue-N-suffix gets needs-review" logged "pr edit https://example.org/pull/116 --repo $REPO --add-label needs-review"
check "a worker branch issue-N-suffix sets no needs-input" not_logged "--add-label needs-input"
check "the issue loses in-progress after the run" logged "issue edit 104 --repo $REPO --remove-label in-progress"

# A pull request of another issue that starts with the same digits is not taken.
new_case other-issue
work_rules 10 'issue-104\thttps://example.org/pull/116\n'
run work-next-issue.sh
check "the pull request of issue 104 does not count for issue 10" not_logged "pull/116 --repo $REPO --add-label needs-review"
check "issue 10 without its own pull request gets needs-input" logged "issue edit 10 --repo $REPO --add-label needs-input"

# A blocked issue waits, and the next unblocked one runs.
new_case blocked
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "issue list"*) printf '107\n108\n' ;;
    *issues/107/dependencies/blocked_by*) echo 1 ;;
    *issues/108/dependencies/blocked_by*) echo 0 ;;
    "issue view 108"*) echo true ;;
    "pr list"*) printf 'issue-108\thttps://example.org/pull/120\n' ;;
  esac
}
EOF
run work-next-issue.sh
check "a blocked issue is skipped" claude_ran "/minion:work-issue 108"
check "a blocked issue gets no label" not_logged "issue edit 107"

# A failed lookup of the blockers counts as blocked.
new_case blocker-lookup-fails
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "issue list"*) echo 107 ;;
    *dependencies/blocked_by*) return 1 ;;
  esac
}
EOF
run work-next-issue.sh
check "a failed lookup of the blockers starts no worker" claude_never_ran

# The worker fails without a pull request. No label stays behind except needs-input.
new_case worker-fails
work_rules 105
echo "exit 1" >"$case_dir/claude-action.sh"
run work-next-issue.sh
status=$?
check "a failed worker ends with exit code 1" test "$status" -eq 1
check "a failed worker removes in-progress" logged "issue edit 105 --repo $REPO --remove-label in-progress"
check "a failed worker sets needs-input" logged "issue edit 105 --repo $REPO --add-label needs-input"
check "a failed worker comments on the issue" logged "issue comment 105"

# A change to the script during a run does not break the run.
new_case edit-during-run
work_rules 106 'issue-106\thttps://example.org/pull/121\n'
cat >"$case_dir/claude-action.sh" <<'EOF'
script=$FAKE/engine/scripts/work-next-issue.sh
{ echo '#!/usr/bin/env bash'; echo 'echo "the new version must not run"; exit 7'; } >"$script.new"
mv "$script.new" "$script"
printf '\n%.0s' {1..200} >>"$script"
echo 'if then fi ((' >>"$script"
EOF
run work-next-issue.sh
status=$?
check "a script changed during a run ends with exit code 0" test "$status" -eq 0
check "a script changed during a run still labels the pull request" logged "pull/121 --repo $REPO --add-label needs-review"

# The review merges only an approval of the exact commit.
review_rules() { # head commit, [changed file]
  cat >"$case_dir/rules.sh" <<EOF
respond() {
  case "\$*" in
    "pr list"*) printf "\${HELD_FILES:+none\t100\t\$HELD_FILES\n}\${FIRST:+review\t\$FIRST\tsrc/first.sh\n}review\t116\t${2:-src/example.sh}\n" ;;
    "pr checks \$FIRST "*) echo "\${FIRST_CHECKS:-}" ;;
    "pr view \$FIRST --repo $REPO --json commits"*) date -u -d "\${FIRST_AGE:-0} minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"\${FIRST_AGE:-0}"M +%Y-%m-%dT%H:%M:%SZ ;;
    "pr view 116 --repo $REPO --json author,"*) echo "\${OWN_PULL:-true}" ;;
    "pr view 116 --repo $REPO --json headRefOid,baseRefName"*) echo "dev $1" ;;
    "pr view 116 --repo $REPO --json headRefOid"*) echo $1 ;;
    "pr view 116 --repo $REPO --json mergeable"*) echo "\${MERGEABLE:-MERGEABLE}" ;;
    "pr view 116 --repo $REPO --json reviews,comments"*) echo 0 ;;
    "pr view 116 --repo $REPO --json labels"*) echo "\${LABELS:-needs-review}" ;;
    "pr checks"*) echo pass ;;
    "pr diff"*) echo ${2:-src/example.sh} ;;
  esac
}
EOF
}

approve() { echo "echo 'VERDICT: APPROVE $sha'" >"$case_dir/claude-action.sh"; }

new_case review-approves
review_rules "$sha"
echo "echo 'VERDICT: APPROVE $sha'" >"$case_dir/claude-action.sh"
run review-next-pr.sh
check "an approval of the exact commit merges" logged "pr merge 116 --repo $REPO --merge --match-head-commit $sha"
check "the review gets the skills of the engine" claude_ran "/minion:review-pr 116 $sha"
check "a shell command of the review may run 20 minutes in the foreground" claude_ran "TIMEOUT=1200000/1200000"

# The machine config sets how long a shell command of an agent may run before it goes to the background.
new_case command-minutes
review_rules "$sha"
echo "echo 'VERDICT: APPROVE $sha'" >"$case_dir/claude-action.sh"
echo "AGENT_COMMAND_MINUTES=30" >>"$case_dir/machine.conf"
run agent-slot.sh review "$REPO" 116
check "the machine config sets how long a shell command of an agent may run" claude_ran "TIMEOUT=1800000/1800000"

# A number never passes the guard: only a pull request of the owner, not from a fork, into dev.
new_case review-number-guard
review_rules "$sha"
approve
OWN_PULL=false run review-next-pr.sh 116
check "a number of another author's pull request gets no review" claude_never_ran
OWN_PULL=false run fix-next-pr.sh 116
check "a number of another author's pull request gets no fix agent" claude_never_ran

new_case review-approves-other-commit
review_rules "$sha"
echo "echo 'VERDICT: APPROVE 0000000000000000000000000000000000000000'" >"$case_dir/claude-action.sh"
run review-next-pr.sh
check "an approval of another commit does not merge" not_logged "pr merge"
check "an approval of another commit waits for the owner" logged "--add-label needs-input"
check "an approval of another commit does not add needs-owner" not_logged "--add-label needs-owner"

# A gate stops only the merge: the review still runs and posts its findings, and the owner merges.

new_case review-engine-guard
review_rules "$sha" .minion/config.sh
approve
run review-next-pr.sh
check "a change to .minion/ gets a review" claude_ran "/minion:review-pr 116 $sha"
check "an approved change to .minion/ is not merged" not_logged "pr merge"
check "an approved change to .minion/ gets needs-owner" logged "--add-label needs-owner"
check "the owner learns why the merge waits" grep -q "Only the owner merges.*\.minion/config.sh" "$case_dir/gh.log"

new_case review-guard-changes
review_rules "$sha" .minion/config.sh
echo "echo 'VERDICT: CHANGES'" >"$case_dir/claude-action.sh"
run review-next-pr.sh
check "a guarded change with findings goes to the fix agent" logged "--add-label changes-requested"
check "a guarded change with findings does not wait for the owner" not_logged "--add-label needs-owner"

new_case review-project-guard
echo "OWNER_ONLY_PATHS='^pom\.xml\$'" >>"$seed/.minion/config.sh"
commit_seed "made-up guard"
push_seed
echo "$sha" >"$project/dev-deployed"
review_rules "$sha" pom.xml
approve
run review-next-pr.sh
check "a change to an owner-only path of the project gets a review" claude_ran "/minion:review-pr"
check "an approved change to an owner-only path of the project is not merged" not_logged "pr merge"
check "an approved change to an owner-only path of the project gets needs-owner" logged "--add-label needs-owner"

new_case review-pre-review-fails
printf '#!/usr/bin/env bash\nexit 1\n' >"$seed/.minion/hooks/pre-review"
chmod +x "$seed/.minion/hooks/pre-review"
commit_seed "made-up check"
push_seed
echo "$sha" >"$project/dev-deployed"
review_rules "$sha"
approve
run review-next-pr.sh
check "a failed pre-review hook still gets a review" claude_ran "/minion:review-pr"
check "an approval after a failed pre-review hook is not merged" not_logged "pr merge"
check "an approval after a failed pre-review hook gets needs-owner" logged "--add-label needs-owner"

# A pull request with a merge conflict holds back the newer pull requests that change the same files,
# so dev does not move under it again while the fix agent merges dev. The hold ends after 3 hours.
new_case conflict-marks
review_rules "$sha"
MERGEABLE=CONFLICTING run review-next-pr.sh
check "a merge conflict sends the pull request back" logged "--add-label changes-requested"
check "a merge conflict starts a hold" test -e "$project/conflict-116"
MERGEABLE=CONFLICTING run review-next-pr.sh
check "the hold of a pull request does not hold the pull request itself" logged "--add-label changes-requested"

new_case conflict-ends
review_rules "$sha"
touch "$project/conflict-116"
approve
run review-next-pr.sh
check "a pull request without a conflict ends its hold" test ! -e "$project/conflict-116"

# A pull request that waits for CI keeps no place at the head of the queue: the review takes the next.
new_case ci-pending-first
review_rules "$sha"
approve
FIRST=115 FIRST_CHECKS=pending run review-next-pr.sh
check "a pull request that waits for CI lets the next one through" claude_ran "/minion:review-pr 116"
check "a pull request that waits for CI gets no review" not_claude_ran "/minion:review-pr 115"

# CI that never started: within the limit the pull request waits, past it the owner hears about it.
new_case ci-missing-recent
review_rules "$sha"
approve
FIRST=115 FIRST_AGE=5 run review-next-pr.sh
check "a pull request without checks waits a while" not_logged "pr edit 115"
check "the next pull request gets its review meanwhile" claude_ran "/minion:review-pr 116"

# GitHub runs no CI on a pull request with a conflict, so the missing checks are no reason to wait.
new_case ci-missing-conflict
review_rules "$sha"
sed -i.bak 's/"pr checks"\*) echo pass ;;/"pr checks"*) ;;/' "$case_dir/rules.sh"
MERGEABLE=CONFLICTING run review-next-pr.sh
check "a conflict without checks goes to the fix agent" logged "pr edit 116 --repo $REPO --add-label changes-requested"
check "a conflict without checks does not wait for the owner" not_logged "--add-label needs-input"

new_case ci-missing-old
review_rules "$sha"
approve
FIRST=115 FIRST_AGE=45 TELEGRAM_BOT_TOKEN=made-up-token TELEGRAM_CHAT_ID=42 run review-next-pr.sh
check "a pull request without checks past the limit goes to the owner" logged "pr edit 115 --repo $REPO --add-label needs-input"
check "a pull request without checks past the limit leaves the review queue" logged "pr edit 115 --repo $REPO --remove-label needs-review"
check "a pull request without checks past the limit gets a comment" logged "CI never ran"
check "a pull request without checks past the limit notifies the owner" grep -qF "115 needs you: CI never ran" "$case_dir/curl.log"
check "the next pull request still gets its review" claude_ran "/minion:review-pr 116"

new_case conflict-holds
review_rules "$sha"
touch "$project/conflict-100"
approve
HELD_FILES=src/example.sh run review-next-pr.sh
check "a newer pull request that changes the same files waits" claude_never_ran
check "the log names the hold" grep -qF "pull request 116 waits for pull request 100 (merge conflict)" "$case_dir/out.log"

new_case conflict-other-files
review_rules "$sha"
touch "$project/conflict-100"
approve
HELD_FILES=src/other.sh run review-next-pr.sh
check "a newer pull request that changes other files gets a review" claude_ran "/minion:review-pr 116"

new_case conflict-expires
review_rules "$sha"
touch -d "4 hours ago" "$project/conflict-100"
approve
HELD_FILES=src/example.sh run review-next-pr.sh
check "a hold older than 3 hours ends" claude_ran "/minion:review-pr 116"
check "an ended hold is removed" test ! -e "$project/conflict-100"

new_case conflict-closed
review_rules "$sha"
touch "$project/conflict-100"
approve
run review-next-pr.sh
check "a pull request that is no longer open holds nothing" claude_ran "/minion:review-pr 116"
check "the hold of a closed pull request is removed" test ! -e "$project/conflict-100"

# With a Telegram bot, the owner gets a message each time the loop stops and waits for them.
notified() { grep -qF -- "$1" "$case_dir/curl.log" 2>/dev/null; }
not_notified() { ! notified "$1"; }
telegram() { TELEGRAM_BOT_TOKEN=made-up-token TELEGRAM_CHAT_ID=42 run "$@"; }

# The fix agent takes requested changes, and each comment of the owner that has no answer yet, also
# on a pull request that waits for the owner. The fake keeps the head commit and the count of
# answers in files, so the fake claude can push a commit or answer.
fix_rules() { # labels, whether an owner comment waits
  git -C "$seed" push -q origin dev:issue-116
  echo 0 >"$case_dir/answers"
  cat >"$case_dir/rules.sh" <<EOF
respond() {
  case "\$*" in
    "pr list"*) printf 'fix\t116\ta\n' ;;
    "pr view 116 --repo $REPO --json headRefName"*) echo issue-116 ;;
    "pr view 116 --repo $REPO --json headRefOid"*) git --git-dir="$origin" rev-parse issue-116 ;;
    "pr view 116 --repo $REPO --json body"*) echo "made-up body" ;;
    "pr view 116 --repo $REPO --json labels"*) echo "$1" ;;
    "pr view 116 --repo $REPO --json comments"*owner_comment_waits*) echo $2 ;;
    "pr view 116 --repo $REPO --json comments"*) cat "\$FAKE/answers" ;;
  esac
}
EOF
}
# The fake claude runs in the worktree of the pull request, so it can commit and push for real.
fix_pushes() {
  cat >>"$case_dir/claude-action.sh" <<'EOF'
echo correction >>fixed.txt
git add fixed.txt
git -c user.email=test@example.org -c user.name=Test commit -q -m correction
git push -q origin HEAD:issue-116
EOF
}
# Brings a new commit of dev into the pull request, and changes nothing of its own.
fix_merges_dev() {
  echo "newer dev" >"$seed/dev.txt"
  commit_seed "made-up newer dev"
  push_seed
  cat >>"$case_dir/claude-action.sh" <<'EOF'
git fetch -q origin dev
git -c user.email=test@example.org -c user.name=Test merge -q --no-ff --no-edit origin/dev
git push -q origin HEAD:issue-116
EOF
}
fix_answers() { echo 'echo 1 >"$FAKE/answers"' >>"$case_dir/claude-action.sh"; }

new_case fix-findings
fix_rules changes-requested false
fix_pushes
run fix-next-pr.sh
check "a correction goes back to the review" logged "--add-label needs-review"
check "a correction removes changes-requested" logged "--remove-label changes-requested"
check "a correction posts no answer of the script" not_logged "**Fixer:** I pushed"
check "a shell command of the fixer may run 20 minutes in the foreground" claude_ran "TIMEOUT=1200000/1200000"
check "the fix agent may read the log of a failed CI run" claude_ran "Bash(gh run view:*)"
check "the fix agent may abort a merge" claude_ran "Bash(git merge --abort)"
check "the fix agent may set the mode of a file" claude_ran "Bash(git update-index --chmod:*)"

# Another push moves the branch while the fixer works, so the push of the fixer fails. The script
# merges the branch and pushes the commit of the fixer. $1 is the file that the other push changes.
fix_branch_moves() { # file
  cat >>"$case_dir/claude-action.sh" <<EOF
start=\$(git rev-parse HEAD)
echo other >$1
git add $1
git -c user.email=test@example.org -c user.name=Test commit -q -m other
git push -q origin HEAD:issue-116
git reset -q --hard "\$start"
echo correction >>fixed.txt
git add fixed.txt
git -c user.email=test@example.org -c user.name=Test commit -q -m correction
git push -q origin HEAD:issue-116 2>/dev/null || true
EOF
}
# The merge of the script needs a name, as on the machine of the owner.
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.org GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.org

new_case fix-branch-moved
fix_rules changes-requested false
fix_branch_moves other.txt
run fix-next-pr.sh
check "a fix on a branch that moved reaches the branch" git --git-dir="$origin" cat-file -e issue-116:fixed.txt
check "a fix on a branch that moved keeps the other push" git --git-dir="$origin" cat-file -e issue-116:other.txt
check "a fix on a branch that moved goes back to the review" logged "--add-label needs-review"
check "a fix on a branch that moved does not wait for the owner" not_logged "--add-label needs-input"

new_case fix-branch-moved-conflict
fix_rules changes-requested false
fix_branch_moves fixed.txt
run fix-next-pr.sh
test_identity
check "a fix with a conflict waits for the owner" logged "--add-label needs-input"
check "a fix with a conflict names the conflict" logged "the merge of it has a conflict"
check "a fix with a conflict keeps its commit in the worktree" git -C "$project/fix-116" log -1 --format=%s HEAD

# Adds a worktree to the clone of the project that holds a branch, as a fixer leaves it behind.
leave_worktree() { # folder, branch
  [[ -d "$project/clone/.git" ]] || git clone -q -b dev "$origin" "$project/clone"
  git -C "$project/clone" worktree add -q -b "$2" "$project/$1" origin/dev
}

# A worker left its worktree issue-N behind with the branch of the pull request checked out. The fix
# agent removes it when it holds nothing uncommitted, and starts.
new_case fix-leftover-worktree
fix_rules changes-requested false
leave_worktree issue-116 issue-116
run fix-next-pr.sh
check "a clean leftover worktree of the issue goes" test ! -e "$project/issue-116"
check "the fix agent starts after a leftover worktree" claude_ran "/minion:fix-pr 116"

new_case fix-leftover-worktree-dirty
fix_rules changes-requested false
leave_worktree issue-116 issue-116
echo "not committed" >"$project/issue-116/draft.txt"
telegram fix-next-pr.sh
check "a leftover worktree with changes stays" test -f "$project/issue-116/draft.txt"
check "a leftover worktree with changes stops the fix agent" not_claude_ran "/minion:fix-pr 116"
check "a leftover worktree with changes asks the owner" logged "--add-label needs-input"
check "a leftover worktree with changes notifies the owner" notified "needs you"
check "a leftover worktree with changes posts an answer" logged "The worker stopped: a leftover worktree"

new_case fix-owner-question
fix_rules needs-owner true
fix_answers
telegram fix-next-pr.sh
check "a comment of the owner on a pull request for the owner starts the fix agent" claude_ran "/minion:fix-pr 116"
check "the fix agent may answer on the pull request" claude_ran "Bash(gh pr comment 116:*)"
check "an owner review counts as a comment" logged "labels,comments,reviews"
check "an answer alone keeps needs-owner" not_logged "--remove-label needs-owner"
check "an answer alone does not go back to the review" not_logged "--add-label needs-review"
check "an answer notifies the owner" notified "text=$REPO pull request 116: the fix agent answered your comment"

new_case fix-owner-change
fix_rules needs-owner true
fix_pushes
run fix-next-pr.sh
check "a change for the owner goes back to the review" logged "--add-label needs-review"
check "a change for the owner keeps needs-owner" not_logged "--remove-label needs-owner"
check "a change without an answer gets one from the script" logged "**Fixer:** I pushed"

new_case fix-owner-nothing
fix_rules needs-owner true
telegram fix-next-pr.sh
check "a run with no answer and no change tells the owner" logged "The worker stopped"
check "a run with no answer and no change notifies the owner" notified "needs you"
check "a run with no answer and no change waits with needs-input" logged "--add-label needs-input"
check "a run with no answer and no change keeps needs-owner" not_logged "--remove-label needs-owner"

new_case fix-owner-merge-only
fix_rules needs-owner true
fix_merges_dev
run fix-next-pr.sh
check "a merge of dev alone gets no answer from the script" not_logged "**Fixer:** I pushed"
check "a merge of dev alone waits with needs-input" logged "--add-label needs-input"
check "a merge of dev alone does not go back to the review" not_logged "--add-label needs-review"

new_case fix-findings-merge-only
fix_rules changes-requested false
fix_merges_dev
run fix-next-pr.sh
check "a merge of dev alone is no correction" logged "**Fixer:** I made no change"
check "findings with no change go back to the review" logged "--add-label needs-review"
check "findings with no change do not wait for the owner" not_logged "--add-label needs-input"

new_case fix-findings-nothing
fix_rules changes-requested false
telegram fix-next-pr.sh
check "findings with no change at all go back to the review" logged "--add-label needs-review"
check "findings with no change at all do not notify the owner" not_notified "needs you"

new_case fix-findings-with-owner-label
fix_rules "changes-requested needs-owner" false
fix_pushes
run fix-next-pr.sh
check "the fix agent takes requested changes also with needs-owner" claude_ran "/minion:fix-pr 116"
check "the fix agent does not skip needs-owner" not_logged 'index("needs-owner")'
check "a correction with needs-owner keeps it" not_logged "--remove-label needs-owner"

new_case review-owner-label
review_rules "$sha"
approve
LABELS="needs-review needs-owner" run review-next-pr.sh
check "a pull request with needs-owner still gets a review" claude_ran "/minion:review-pr 116 $sha"
check "an approved pull request with needs-owner is not merged" not_logged "pr merge"
check "the review does not skip needs-owner" not_logged "-label:needs-owner"
removes_only_needs_review() { ! grep -o -- "--remove-label [a-z-]*" "$case_dir/gh.log" | grep -qv "needs-review$"; }
check "a gated approval removes no label but needs-review" removes_only_needs_review

new_case review-skips-owner-comment
review_rules "$sha"
approve
run review-next-pr.sh
check "the review leaves a pull request with an unanswered owner comment" logged 'or owner_comment_waits then "fix"'

new_case notify-needs-input
work_rules 105
echo "exit 1" >"$case_dir/claude-action.sh"
telegram work-next-issue.sh
check "a question of the worker notifies the owner" notified "text=$REPO issue 105 needs you"
check "the message links the issue" notified "https://github.com/$REPO/issues/105"
check "the message goes to the chat of the owner" notified "chat_id=42"
check "the token stays off the command line" grep -q 'url = ".*made-up-token' "$case_dir/curl.log"
check "the token is not an argument" not_notified "made-up-token/sendMessage --"

new_case notify-gate
review_rules "$sha" .minion/config.sh
approve
telegram review-next-pr.sh
check "an approval that the owner merges notifies the owner" notified "text=$REPO pull request 116 needs you"

new_case notify-no-bot
work_rules 105
echo "exit 1" >"$case_dir/claude-action.sh"
run work-next-issue.sh
check "without a bot, nothing is sent" test ! -e "$case_dir/curl.log"

new_case notify-merge
review_rules "$sha"
approve
telegram review-next-pr.sh
check "a merge does not notify by default" test ! -e "$case_dir/curl.log"
NOTIFY=all telegram review-next-pr.sh
check "with NOTIFY=all, a merge notifies the owner" notified "merged into dev"

new_case notify-on-dev
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "pr list"*) echo "116 79 79" ;;
    "issue list"*) echo "79" ;;
  esac
}
EOF
telegram label-merged-issues.sh
check "an issue that reaches dev gets on-dev" logged "issue edit 79 --repo $REPO --add-label on-dev"
check "an issue that reaches dev notifies the owner" notified "text=$REPO issue 79 is on dev"
check "the message links the issue" notified "https://github.com/$REPO/issues/79"
rm "$case_dir/curl.log"
telegram label-merged-issues.sh
check "an issue on dev notifies the owner once" test ! -e "$case_dir/curl.log"
check "an issue that its pull request closes gets no needs-input" not_logged "needs-input"

part_rules() { # whether the issue has none of the loop's labels
  cat >"$case_dir/rules.sh" <<EOF
respond() {
  case "\$*" in
    "pr list"*) echo "116 79 " ;;
    "issue view 79"*) echo "$1" ;;
  esac
}
EOF
}
new_case part-of-issue
part_rules true
telegram label-merged-issues.sh
check "an issue that is done in part gets needs-input" logged "issue edit 79 --repo $REPO --add-label needs-input"
check "an issue that is done in part does not get on-dev" not_logged "--add-label on-dev"
check "an issue that is done in part notifies the owner" notified "issue 79 needs you: pull request 116 did only a part of it"
rm "$case_dir/curl.log"
telegram label-merged-issues.sh
check "an issue that is done in part notifies the owner once" test ! -e "$case_dir/curl.log"

new_case part-of-queued-issue
part_rules false
telegram label-merged-issues.sh
check "an issue that the owner queued again keeps its labels" not_logged "issue edit 79"

# promote.sh does the next step of a release each time the owner runs it. The release branch is main.
promote_case() { # name, version on main, then commits for dev as "subject|version" pairs
  new_case "$1"
  echo "$2" >"$seed/VERSION"
  commit_seed "chore: version $2"
  git -C "$seed" push -q origin dev:main
  shift 2
  local pair
  for pair in "$@"; do
    echo "${pair#*|}" >"$seed/VERSION"
    commit_seed "${pair%|*}"
  done
  push_seed
  cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "repo view"*) echo main ;;
    "issue list"*"--state open"*) echo 7 ;;
    "issue list"*"--state closed"*) echo 5 ;;
  esac
}
EOF
}
origin_tags() { git -C "$origin" tag; }
origin_file() { git -C "$origin" show "$1:VERSION" 2>/dev/null; }

promote_case promote-version 1.0.0 "feat: made-up feature|1.0.0" "fix: made-up fix|1.0.0"
git -C "$origin" tag v1.0.0 main
run promote.sh "$REPO"
check "promote bumps the minor version for a feat" test "$(origin_file release/1.1.0)" = 1.1.0
check "promote opens the version pull request into dev" logged "pr create --repo $REPO --base dev --head release/1.1.0"

promote_case promote-major 1.4.2 "feat!: made-up break|1.4.2"
git -C "$origin" tag v1.4.2 main
run promote.sh "$REPO"
check "promote bumps the major version for a breaking change" test "$(origin_file release/2.0.0)" = 2.0.0

promote_case promote-first 0.1.0-SNAPSHOT "fix: made-up fix|0.1.0-SNAPSHOT"
run promote.sh "$REPO"
check "promote makes the first release from a snapshot" test "$(origin_file release/0.1.0)" = 0.1.0

promote_case promote-main 1.0.0 "feat: made-up feature|1.0.0" "chore(release): 1.1.0|1.1.0"
git -C "$origin" tag v1.0.0 main
run promote.sh "$REPO"
check "promote opens the pull request into main" logged "pr create --repo $REPO --base main --head dev --title release: 1.1.0"
check "the pull request into main closes the issues on dev" grep -q "Closes #7" "$case_dir/gh.log"
check "the pull request into main lists the features" grep -q "made-up feature" "$case_dir/gh.log"

promote_case promote-tag 1.1.0
run promote.sh "$REPO"
check "promote tags a release that has no tag" test "$(origin_tags)" = v1.1.0
check "promote removes on-dev from the closed issues" logged "issue edit 5 --repo $REPO --remove-label on-dev"

promote_case promote-nothing 1.0.0
git -C "$origin" tag v1.0.0 main
run promote.sh "$REPO"
check "promote with nothing new opens no pull request" not_logged "pr create"
check "promote with nothing new says so" grep -q "nothing new" "$case_dir/out.log"

# The owner merges a pull request by hand. The next round deploys the new dev once.
new_case owner-merge
run agent-loop.sh
commit_seed "made-up merge"
push_seed
run agent-loop.sh
check "a merge by the owner reaches the clone" test "$(git -C "$project/clone" rev-parse HEAD)" = "$sha"
check "a merge by the owner deploys dev once" test "$(wc -l <"$case_dir/deploy.log")" -eq 1
run agent-loop.sh
check "the next round does not deploy again" test "$(wc -l <"$case_dir/deploy.log")" -eq 1

# A fixer worktree stays after its run. Once its pull request is closed, the next round removes it,
# unless it holds changes that are not committed.
new_case stale-fix-worktree
printf 'WORKERS=0\nFIXERS=0\nREVIEWERS=0\n' >>"$case_dir/machine.conf"
leave_worktree fix-109 issue-103
leave_worktree fix-110 issue-110
leave_worktree fix-111 issue-111
echo "not committed" >"$project/fix-111/draft.txt"
echo 'respond() { case "$*" in "pr list"*) echo 110 ;; esac; }' >"$case_dir/rules.sh"
run agent-loop.sh
check "the worktree of a closed pull request goes" test ! -e "$project/fix-109"
check "the worktree of an open pull request stays" test -d "$project/fix-110"
check "a worktree with changes that are not committed stays" test -f "$project/fix-111/draft.txt"

# Another worktree holds the branch of the first issue. The slot skips it and starts the second issue.
new_case held-branch
leave_worktree fix-109 issue-103
echo "keeps the worktree" >"$project/fix-109/draft.txt"
cat >"$case_dir/rules.sh" <<'EOF'
respond() {
  case "$*" in
    "issue list"*) printf '103\n104\n' ;;
    *dependencies/blocked_by*) echo 0 ;;
    "issue view"*) echo true ;;
    "pr list"*) printf 'issue-104\thttps://example.org/pull/130\n' ;;
  esac
}
EOF
telegram work-next-issue.sh
status=$?
check "a slot skips an issue whose setup fails" not_claude_ran "/minion:work-issue 103"
check "a slot starts the next issue after a failed setup" claude_ran "/minion:work-issue 104"
check "a slot that skips an issue still ends with exit code 0" test "$status" -eq 0
check "a skipped issue gets no in-progress" not_logged "issue edit 103 --repo $REPO --add-label in-progress"
check "a slot logs the issue that it skipped" grep -q "issue 103" "$case_dir/out.log"
telegram work-next-issue.sh
telegram work-next-issue.sh
check "a skipped issue notifies the owner" notified "text=$REPO issue 103 needs you"
check "a skipped issue notifies the owner only once" test "$(grep -c "issue 103 needs you: no slot can start it" "$case_dir/curl.log")" -eq 1
rm "$project/fix-109/draft.txt"
git -C "$project/clone" worktree remove "$project/fix-109"
sed -i.bak "s/'103.n104.n'/'103\\\\n'/" "$case_dir/rules.sh" # the issue that failed before comes last
telegram work-next-issue.sh
git -C "$project/clone" worktree remove --force "$project/issue-103"
git -C "$project/clone" branch -q -D issue-103
leave_worktree fix-109 issue-103
telegram work-next-issue.sh
check "an issue that is skipped again after a good setup notifies again" \
  test "$(grep -c "issue 103 needs you: no slot can start it" "$case_dir/curl.log")" -eq 2

# Without systemd, as on macOS, run-detached.sh starts a slot in the background with the arguments of
# systemd-run, reads the environment file, and writes the output to a log of the unit.
new_case detached
printf 'SECRET_FROM_FILE=from-file\n' >"$case_dir/agent.env"
printf '#!/usr/bin/env bash\necho "$PWD $SECRET_FROM_FILE $AGENT_SLOT" >"$FAKE/detached.out"\n' >"$case_dir/bin/show-env"
chmod +x "$case_dir/bin/show-env"
FAKE=$case_dir MINION_LOGS=$case_dir/logs "$source_root/scripts/run-detached.sh" --user --quiet --collect \
  --unit=minion-army-work-1 --working-directory="$case_dir" \
  --property=EnvironmentFile=-"$case_dir/agent.env" --setenv=AGENT_SLOT=work-1 "$case_dir/bin/show-env"
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$case_dir/detached.out" ]] && break; sleep 0.2; done
check "a detached run gets its directory, its file and its variables" \
  test "$(cat "$case_dir/detached.out" 2>/dev/null)" == "$case_dir from-file work-1"
check "a detached run logs to the file of its unit" grep -q "minion-army-work-1 started" "$case_dir/logs/minion-army-work-1.log"
FAKE=$case_dir MINION_LOGS=$case_dir/logs "$source_root/scripts/run-detached.sh" \
  --property=EnvironmentFile="$case_dir/missing.env" true 2>/dev/null
check "a detached run stops when a required environment file is missing" test $? -ne 0
head -c 3000 /dev/zero >"$case_dir/logs/minion-army-work-1.log"
MINION_LOG_KB=2 MINION_LOGS=$case_dir/logs "$source_root/scripts/run-detached.sh" --unit=minion-army-work-1 true
for _ in 1 2 3 4 5 6 7 8 9 10; do grep -qs "work-1 ended" "$case_dir/logs/minion-army-work-1.log" && break; sleep 0.2; done
check "a detached run moves a big log to .1" test "$(wc -c <"$case_dir/logs/minion-army-work-1.log.1")" -eq 3000
check "a detached run starts a new log after the move" grep -q "work-1 ended" "$case_dir/logs/minion-army-work-1.log"
# run-forever.sh, the job of the launchd agent, runs a round, pauses, and runs the next. It reads
# settings/local.env and moves a big round log to .1.
new_case forever
mkdir -p "$case_dir/home" "$engine/settings" "$case_dir/logs"
printf 'SECRET_FROM_FILE=from-file\n' >"$engine/settings/local.env"
printf '#!/usr/bin/env bash\necho "round $SECRET_FROM_FILE"\n' >"$engine/scripts/agent-loop.sh"
head -c 3000 /dev/zero >"$case_dir/logs/minion-army-agent.log"
HOME=$case_dir/home MINION_LOGS=$case_dir/logs MINION_LOG_KB=2 MINION_ROUND_PAUSE=0.2 \
  "$engine/scripts/run-forever.sh" &
forever=$!
for _ in $(seq 1 25); do (($(grep -cs "round from-file" "$case_dir/logs/minion-army-agent.log") >= 2)) && break; sleep 0.2; done
kill "$forever"; wait "$forever" 2>/dev/null
check "the job runs one round after another, with settings/local.env" \
  test "$(grep -c "round from-file" "$case_dir/logs/minion-army-agent.log")" -ge 2
check "the job moves a big round log to .1" test "$(wc -c <"$case_dir/logs/minion-army-agent.log.1")" -eq 3000
rm -f "$engine/settings/local.env"

# The settings of a machine live in settings/ of the repository: MINION_MACHINE in the gitignored
# settings/local.env names settings/<machine>.conf. A machine that has not moved its
# settings yet still reads ~/.config/minion-army/.
new_case settings
settings_of() { # prints the config file and the environment file that the engine of the case reads
  (export HOME=$case_dir/home XDG_CACHE_HOME=$case_dir/cache; unset MINION_CONFIG MINION_ENV_FILE MINION_MACHINE
   source "$engine/scripts/lib.sh" && echo "$(machine_config_file) $(machine_env_file)")
}
mkdir -p "$case_dir/home/.config/minion-army" "$engine/settings"
touch "$case_dir/home/.config/minion-army/config" "$case_dir/home/.config/minion-army/agent.env"
check "a machine without settings/local.env still reads ~/.config/minion-army" \
  test "$(settings_of)" == "$case_dir/home/.config/minion-army/config $case_dir/home/.config/minion-army/agent.env"
printf 'MINION_MACHINE=mac\n' >"$engine/settings/local.env"
check "settings/local.env names the config of the machine" \
  test "$(settings_of)" == "$engine/settings/mac.conf $engine/settings/local.env"
rm -f "$engine/settings/local.env"

check "a GitHub time reads the same with GNU and BSD date" \
  test "$(export XDG_CACHE_HOME=$case_dir/cache && source "$source_root/scripts/lib.sh" && epoch_of 2026-12-14T09:34:00Z)" == 1797240840

# GitHub's search index lags behind labels and new pull requests by minutes. With --author, --label or
# --search, gh pr list and gh issue list use search, so the scripts filter in --jq instead.
search_calls() { grep -hE '^(pr|issue) list .*(--author|--label|--search)' "$work"/*/gh.log; }
check "no list call uses GitHub search" test -z "$(search_calls)"
# The lists that choose work keep only the owner's issues and pull requests.
unfiltered_choices() { grep -hE "^(pr list .*--state open --base dev|issue list .*env.LABEL)" "$work"/*/gh.log | grep -vF "author.login == env.OWNER" || true; }
check "each list that chooses work keeps only the owner's" test -z "$(unfiltered_choices)"
check "the issue list ran" logged_anywhere 'env.LABEL'
check "the next issue leaves out in-progress and needs-input" logged_anywhere 'index("in-progress")' 'index("needs-input")'

if [ "$failures" -ne 0 ]; then
  echo "loop-test: $failures failure(s)" >&2
  exit 1
fi
