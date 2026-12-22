# minion-army: plan

Status: phase 1 done, 2026-11-18.

## 1. Goal

`makeMyTaxes` has a working loop in which Claude Code agents take GitHub issues to merged pull
requests. minion-army is that loop as its own project, so that many repositories can use it.

For each repository of one GitHub account that opts in, the loop must:

- read the issues that the owner released for the agents
- decide open points of an issue itself, and ask the owner only when it cannot go on
- develop the change and open a pull request
- review the pull request with a separate agent, correct it, and merge it into the base branch
- deploy the base branch to a dev environment after each merge
- prepare a release, and deploy it when the owner promotes it

The owner decides what to build, tries the result and releases it. That does not change.

### Not in scope

- A second code host. The loop uses GitHub only.
- More than one account. The loop serves the repositories of one owner.
- Work on pull requests from forks or from other authors.
- A release without the owner. Promotion and the live deploy stay behind the owner.
- A project with only one branch. Each project needs a base branch, such as `dev`, and a separate
  release branch, such as `main`. A project with only `main` would need other rules for the review,
  the dev deploy and the promotion.

## 2. Where we start

The loop in `makeMyTaxes` is about 600 lines of Bash in `scripts/`, four skills in `.claude/skills/`,
and a test script with a fake `gh` and a fake `claude`. `makeMyTaxes/docs/agentic-workflow.md`
describes the flow, the labels and the guards. minion-army keeps that flow.

| Part today | File in `makeMyTaxes` | Generic? |
|---|---|---|
| Round and slots | `agent-loop.sh`, `agent-slot.sh`, `install-agent-timer.sh` | Yes, apart from the unit names |
| Locks, claims, worktrees, dev sync | `agent-lib.sh` | Yes, apart from `REPO`, `OWNER` and the worktree setup |
| Worker | `work-next-issue.sh`, skill `work-issue` | The flow is. The tool list and the build commands are not |
| Review and merge | `review-next-pr.sh`, skill `review-pr` | The flow is. The owner-only paths and the scans are not |
| Corrections | `fix-next-pr.sh`, skill `fix-pr` | The flow is. The tool list is not |
| Housekeeping | `label-merged-issues.sh`, `remove-closed-worktrees.sh` | Yes |
| Promotion | skill `promote` | The steps are. Reading and setting the version is Maven |
| Deploy | `deploy-dev.sh`, `deploy-live.sh` | No. Each project deploys in its own way |
| Project checks | `privacy-scan.sh`, `law.sh`, agent `tax-law-checker` | No. They stay in `makeMyTaxes` |

## 3. Design

### 3.1 Three places

| Place | Holds | Who changes it |
|---|---|---|
| minion-army (this repository) | The engine: scripts, generic skills, tests | The owner, by hand or through the loop itself later |
| `.minion/` in each project | What only that project knows: commands, paths, hooks, extra rules | The owner only |
| `settings/` in this repository | The account, the number of slots, the budgets; the token in the gitignored `settings/local.env` | The owner only |

The engine no longer lives inside the project that it works on. So a pull request cannot change the
scripts that review and merge it.

### 3.2 The project config

A repository takes part when its `dev` branch holds `.minion/config.sh`. A repository without the
file is ignored. `project.example/config.sh` lists every setting with its default.

```bash
OWNER_ONLY_PATHS='^(pom\.xml|app/src/main/resources/application\.properties)$'
WORKER_TOOLS=('Bash(scripts/build.sh ./mvnw -q -B test -Dtest=*)' 'Bash(scripts/law.sh:*)')
REVIEWER_TOOLS=('Bash(scripts/law.sh:*)')
```

- The config is a Bash file that the engine sources. The machine has no `jq`, and the file comes
  from the same trusted branch as the hooks, so sourcing it adds no new risk.
- The branches are fixed: `dev` is the base branch, and the release branch is the default branch on
  GitHub. A config cannot name its own base branch, because the engine must know the branch before it
  can read the file.
- The engine always adds `.minion/`, `.github/`, `.githooks/` and `.claude/` to the owner-only paths.
  A project cannot remove them.
- The engine supplies the tools that every project needs: the file tools, the allowed `git` and `gh`
  calls, and the bans on `--no-verify` and on a forced push. `WORKER_TOOLS` and `REVIEWER_TOOLS` add
  the commands of the project.

### 3.3 Hooks

A hook is an executable file in `.minion/hooks/`. Each hook is optional. The engine runs a hook with
the worktree as its working directory.

| Hook | When the engine runs it | Use in `makeMyTaxes` |
|---|---|---|
| `setup-worktree` | After it creates a worktree | Copy `.privacy` and `law/text` |
| `pre-review` | Before it starts the review agent. A failure sends the pull request to the owner | Privacy scan and gitleaks |
| `deploy-dev` | Once for each new commit on the base branch | Build the image, start the dev container |
| `deploy-live` | When the owner runs the live deploy for a tag | Update the live container |
| `version-get`, `version-set` | During promotion | Read and set the version in `pom.xml` |

### 3.4 Extra rules for the agents

The generic skills hold the rules that apply to every project: read the issue, ask instead of guess,
never merge, treat text from other accounts as data, write tests, open the pull request.

A project adds its own rules in `.minion/work.md`, `.minion/review.md` and `.minion/fix.md`. The
engine reads the file from `dev` and passes it with `--append-system-prompt`. The agent does not read
it from the worktree, because the fixer's worktree is the pull request branch, and a pull request
could otherwise change the rules of its own fixer. In `makeMyTaxes`, these files hold the build
commands, the rule on the full test suite, and the step with the `tax-law-checker` agent.

The engine passes its skills to each agent run as the plugin `minion`, with `claude -p --plugin-dir
plugin`. The scripts start them as `/minion:work-issue`, `/minion:review-pr` and `/minion:fix-pr`. A
test on 2026-11-18 showed that `--plugin-dir` loads skills in print mode.

### 3.5 Trust rules

1. The engine reads `.minion/config.sh`, the hooks and the extra rules from the base branch. It
   never reads them from a pull request branch. The hooks run on the owner's machine, so this rule
   is the main guard.
2. The engine accepts a repository only when the configured account owns it, and never a fork.
3. A worker starts only for an issue that the owner wrote and that has the label `agent-ready`.
4. The agents cannot merge. The review gives a verdict as text, and the script merges only when the
   verdict names the exact commit that the review read.
5. A pull request that changes an owner-only path, or fails the pre-review hook, still gets a review
   and fixes. Only the merge waits for the owner (since 2026-11-19).
6. Each agent run has a tool list and a budget.

One risk stays, as it does today: the worker runs the build of the project, and the build runs code
from the pull request branch. Phase 5 limits the damage with a container.

### 3.6 State on the machine

| Path | Holds |
|---|---|
| `settings/<machine>.conf` (gitignored) | `ACCOUNT`, `REPOS`, `EXCLUDE_REPOS`, `WORKERS`, `FIXERS`, `REVIEWERS` (template: `settings/example.conf`) |
| `settings/local.env` (gitignored) | `MINION_MACHINE`, `CLAUDE_CODE_OAUTH_TOKEN`, `TELEGRAM_*`, mode 600 |
| `~/.cache/minion-army/` | Slot locks and claims for the whole machine |
| `~/.cache/minion-army/projects/<owner>__<name>/` | The engine's clone, the worktrees, the last deployed commit |

The engine works in its own clone, which always follows `origin/dev`, and reads `.minion/` from it.
Today the loop fast-forwards the owner's working checkout of `makeMyTaxes`. minion-army no longer
touches that checkout. A claim names the project, such as `colla69/makeMyTaxes issue 104`.

### 3.7 Slots across projects

The slot counts stay global: `WORKERS`, `FIXERS` and `REVIEWERS` are for the whole machine, not for each
project. Two builds at the same time can crash the machine today, and more projects make that worse.

- The round looks for work once and hands each job to a free slot. The project with the fewest running
  jobs of that kind comes first, and inside a project the oldest job. A slot never looks for work.
- The engine offers one build lock for the whole machine, as a command that a project puts in front
  of its build. It replaces `scripts/build.sh`.

### 3.8 Labels

The labels stay as they are: `agent-ready`, `in-progress`, `needs-input`, `on-dev` on issues, and
`needs-review`, `changes-requested`, `needs-owner`, `needs-input` on pull requests. A command of the engine creates
them in a new project.

### 3.9 Commands

One entry point, `minion`, with these subcommands:

| Command | Does |
|---|---|
| `minion round` | One round over all projects. The timer runs it |
| `minion install` | Writes and starts the systemd timer |
| `minion init <repo>` | Creates the labels, and prints a starter `.minion/config.sh` |
| `minion status` | Shows the projects, the slots and their claims |
| `minion work <repo> <issue>`, `minion review <repo> <pr>` | One run by hand |
| `minion deploy-live <repo> <tag>` | Runs the `deploy-live` hook. Only the owner runs this |

## 4. Phases

Each phase ends with something that works. The old loop in `makeMyTaxes` stays until phase 2 ends.

### Phase 0: dock the repository — done

The standards are installed, and `CLAUDE.md` exists.

### Phase 1: the engine, for one project — done

1. Done: `tests/loop-test.sh`, ported with its fake `gh` and fake `claude`. It is the check command
   of this repository.
2. Done: the generic scripts, with `REPO`, `OWNER`, the tool lists, the owner-only paths and the
   worktree setup taken from the project config and the hooks.
3. Done: the config is sourced from the engine's clone at `origin/dev`.
4. Done: the skills `work-issue`, `review-pr` and `fix-pr` in `plugin/`, without the tax and Maven
   parts.
5. Done: `--plugin-dir` works in print mode.
6. Done: the repository list comes from the machine config. Discovery comes in phase 3.
7. Done: on 2026-11-18, issue 1 of `colla69/minion-army-sandbox` went to a merged pull request.

The `minion` entry point of section 3.9 is not built yet. The scripts keep their old names in
`scripts/`, so the port stays easy to compare with `makeMyTaxes`.

Done when: the tests pass, and a round against a test repository takes one issue to a merged pull
request.

### Phase 2: `makeMyTaxes` moves to the engine — switched, first issue open

1. Done: makeMyTaxes #171 added `.minion/config.sh` and four hooks, and removed the old loop in the
   same pull request. The only rule of the old skills that `CLAUDE.md` did not hold yet, the
   `tax-law-checker` step, moved into `CLAUDE.md`, so makeMyTaxes needs no rules files. The hook
   `setup-worktree` takes the private terms of the privacy scan from
   `~/.config/makemytaxes/privacy/`.
2. Done on 2026-11-18: the old timer is off, and `minion-army-agent.timer` runs both projects. The dev
   container runs from the engine's clone, with the test data copied over. The owner checked a
   deploy.
3. Open: run a few issues of makeMyTaxes through the new loop.

To go back: revert the merge of #171, stop `minion-army-agent.timer` and start
`makemytaxes-agent.timer`.

### Phase 3: many projects

1. Done: with `ACCOUNT` in the machine config, the engine lists the source repositories of the
   account, keeps the ones with `.minion/config.sh` on `dev`, and caches the list for an hour. A
   failed listing keeps the last list. On 2026-11-19 it checked 36 repositories in 18 seconds.
2. Done: `load_project` clones a new project into the engine's folder by itself.
3. Done: `scripts/init-project.sh owner/name` creates the labels.
4. Open, only when needed: the oldest work over all projects first, a build lock for the whole
   machine, and `minion status`. makeMyTaxes keeps its own build lock in `scripts/build.sh`.

Done when: a second project takes part after the owner merges a config file, with no change on the
machine.

### Phase 4: promotion and deploy — done, first release open

1. Done: `scripts/promote.sh owner/name` replaces the `promote` skill. Every step follows fixed
   rules, so a script does it without Claude, and the loop test covers it. The hooks `version-get`,
   `version-set` and `release-notes` adapt it to a project. Without them, it uses a `VERSION` file.
2. Dropped: `minion deploy-live`. The live deploy of makeMyTaxes must run in the checkout that holds
   the live data, not in the engine's clone. Each project keeps its own live deploy, and the owner
   starts it.
3. Done: makeMyTaxes #178 added the three hooks and removed its `promote` skill. Open: the first
   real release with `promote.sh`.
4. Done, found on the way: Claude Code loads project plugins only in the folder where they were
   installed. The engine now passes the plugins that a project enables on `dev` with
   `--plugin-dir`, so the agents in its worktrees get the project's standards and the
   `marketplace-base:reviewer` agent.

Done when: a release of `makeMyTaxes` and of one other project runs through the same steps.

### Phase 5: Docker

1. One base image with `bash`, `git`, `gh` and `claude`. A project adds its own toolchain in a
   small Dockerfile in `.minion/`.
2. Each agent run gets its own container, with only its worktree mounted.
3. The deploy hooks need Docker on the host. Decide here between the Docker socket in the engine's
   container, which gives up most of the isolation, and deploy hooks that stay on the host.

Done when: an agent run cannot read or write outside its worktree.

### Telegram messages — done on 2026-11-19

`notify` in `scripts/lib.sh` sends a message through a Telegram bot each time the loop stops and
waits for the owner. With `NOTIFY=all`, it also sends the progress. The token and the chat stay in
`settings/local.env`, and the token goes to curl in a config file, never on a command line.

### Owner comments get answers — done on 2026-11-19

Only the merge waits for the owner. The fix agent takes each comment of the owner that has no
answer yet, on any open pull request, also one with `needs-owner`. It answers with a comment that
starts with `**Fixer:**`. A change goes back to the review, and the review skips a pull request whose
owner comment waits, so a merge cannot pass over it.

### needs-owner is only a merge gate — done on 2026-11-19

The scripts add `needs-owner` without removing other labels, and never remove it. Only the owner
does. It stops only the merge: the review and the fix agent run as usual. A real
stop of the loop (the round limit, a review that asks a person or has no clear verdict, a fix agent
that did nothing) sets `needs-input` on the pull request instead, so the loop does not retry.

### An issue goes on from its own branch — done on 2026-12-02

A worker that stopped with `needs-input` after a push used to start again from `dev`, without its
work. Now the script starts the worktree from `origin/issue-N` when that branch exists. The worker
may fetch and merge `origin/dev`, as the fix agent may, and merges it first.

### A merge conflict holds back the pull requests that overlap — done on 2026-12-02

A pull request sent back for a merge conflict left the review queue while the fix agent merged `dev`
and CI ran. Newer pull requests that changed the same files merged in that time, so the conflict
came back. One pull request took five fixer runs for conflicts alone. Now the review skips each newer
pull request that changes a file of an older pull request in conflict. A file `conflict-N` in the
project folder of the cache marks the hold. The hold ends when the review finds no conflict, when the
pull request is closed, or after 3 hours, so one stuck pull request cannot stop the queue. A cap on
the rounds was not chosen: it stops the work until the owner can answer.

### The lists read GitHub without its search index — done on 2026-12-02

With `--author`, `--label` or `--search`, `gh pr list` and `gh issue list` ask GitHub's search
index, which lags minutes behind a new label or pull request. A slot then saw old labels and did
nothing, or the same work twice. Now each list asks for up to 500 items without those flags, and
`--jq` keeps only the items of the owner with the right labels. The guard that only the owner's
issues and pull requests are taken stays the same; it only moved into the filter.

### A leftover worktree no longer blocks the fix agent — done on 2026-12-02

A worker that found no pull request kept its worktree `issue-N`, with the branch checked out. When
the pull request appeared later, the fix agent failed every round, because git refuses a branch that
another worktree holds. Now the fix script removes that worktree first. A worktree with changes that
are not committed stays: the pull request gets `needs-input`, a comment and a message to the owner.

### A pull request that waits for CI no longer blocks the review queue — done on 2026-12-02

The review took the oldest pull request first and only then checked CI. When CI was pending or never
started, the slot stopped, so the pull requests behind it waited too. During an outage of GitHub
Actions, two pull requests without CI held back four others, two of them green. Now the review checks
CI while it chooses, and skips a pull request whose CI is pending. A pull request with no checks 30
minutes after its newest commit goes to the owner with `needs-input`, because that CI will not start
on its own.

### Two slots no longer take the same pull request — done on 2026-12-02

The check for a claim piped `cat` into `grep -q`. When grep found the claim and stopped before cat
was done, cat died of SIGPIPE, and under `pipefail` the check reported no claim. About one check in
250 failed this way. Then a second fix agent took a pull request that another fix agent was still
working on, in the same worktree. The same miss let `update-pr-branches.sh` merge dev into a branch
that a fix agent held. Now grep reads the claim files itself.

### The fix script pushes commits that the fix agent could not push — done on 2026-12-02

When the branch moved during a fix, the push of the fix agent failed, and its commits stayed in the
worktree. The run then ended with `needs-input`, as if the agent had done nothing. Now the script
fetches the branch after the run. If the worktree holds commits that the branch lacks, the script
merges the branch and pushes. Only a merge conflict gives `needs-input`, with a comment that names
the conflict.

### The agents decide, and the owner tests — done on 2026-12-10

A graph of the journal showed that about half of the pull requests stopped for the owner at least
once: the worker asked before it wrote code, or the review gave `OWNER` for a product or taste point.
The owner answers those questions by logic, and decides taste by testing `dev`. So the worker now
decides open points itself, lists them under "Decisions" in the pull request, and asks only when it
cannot go on. The review gives `OWNER` only for a change that is hard to undo, such as data that
leaves the machine or stored data that changes, and writes taste points as notes. The release branch
stays the owner's gate.

### A fixer with nothing to fix sends the pull request back — done on 2026-12-10

Eleven fix runs ended without a correction. Five of them had causes that are fixed above. In two,
the fix agent found nothing to fix, and the pull request still waited for the owner. Now such a pull
request goes back to the review, and `MAX_REVIEW_ROUNDS` stops a loop. Three runs lacked a tool, so
the fix agent may now run `git merge --abort` and `git update-index --chmod`.

The agents load the project plugins through `--plugin-dir`. The warning "enabled in project
settings but isn't installed" in the journal comes from the worktree path, which has no project
install of its own. A test run in a worktree listed all six plugins.

### The worker waits for CI — done on 2026-12-11

A red CI run cost a full round: the review skipped the pull request, then the fix agent read the
log and pushed, then the review ran again. Now the worker pushes each commit right away and opens
the pull request after the first push, so CI starts early. The script adds `needs-review` only when
the worker ends, so the review does not take the pull request too soon. Before it ends, the worker
waits with `gh pr checks --watch --interval 60` and fixes a red run itself, at most twice. The fix agent waits
for CI the same way after it pushes.

### Fixers get their own slots — done on 2026-12-11

A work slot took corrections first and new issues after. When many pull requests waited for
corrections, no new issue started, and when the workers were busy with long issues, the corrections
waited. Now `WORKERS` slots take only new issues, and `FIXERS` slots take only corrections and the
owner's comments on pull requests. A fixer never takes an issue. The machine config sets both
counts. The default is 2 each.

### The CI wait polls once a minute — done on 2026-12-11

`gh pr checks --watch` asks GitHub every 10 seconds. With several workers waiting for CI at once,
the account ran out of its GitHub API limit, and every slot failed until the limit reset. The
agents now wait with `--interval 60`. CI takes minutes, so the agent learns the result at most a
minute later.

### The CI wait polls every 5 minutes — done on 2026-12-14

With 5 workers and 5 fixers on one machine, polling once a minute still used up the GitHub API
limit. The agents now wait with `--interval 300`. CI takes 8 to 30 minutes, so the agent learns the
result at most 5 minutes later.

### The CI wait polls once a minute again — done on 2026-12-22

The round's lookup is now the main use of the API limit, and 5 agents polling once a minute add only
about 300 calls an hour. The owner chose to learn the CI result sooner, so the agents wait with
`--interval 60` again.

### The agents keep their own branch up to date — done on 2026-12-14

`update-pr-branches.sh` merged `dev` into each pull request branch on GitHub, once a round, from
outside the agents. A branch then moved while a worker or a fix agent still had its own copy, CI ran
again for each move, and a conflict was sent back by two scripts. Now the script is gone. The worker
and the fix agent merge `origin/dev` when they start, and again after CI passes if `dev` moved, then
wait for CI once more, at most twice. The review still sends a pull request with a conflict to the fix
agent. A pull request that is only behind `dev`, with no conflict, is reviewed and merged as it is.

### One lookup for each round, and the rate limit only makes the loop wait — done on 2026-12-16

Each free slot looked for its own work in each project, so 15 slots and 3 projects made about 45
lookups a round, also with no work. That used up the GitHub API limit. A script then died between two
labels, after its agent had finished, and the issue or the pull request stood still without a message.

Now `agent-loop.sh` is the only one that looks. It makes one call for the pull requests and one for
the issues of each project, plus a check of the blockers or of CI for each candidate. It writes the
claim, and then starts one slot for each job with its project and its number. A round with no free
slot does not look, and a round with no work starts no slot. The functions are in `scripts/jobs.sh`.
The scripts still find their own work when the owner runs them by hand without a number.

`scripts/bin/gh` comes before the real `gh` on `PATH`, for the scripts and for the agents. When GitHub
refuses a call because of the rate limit, it waits for the reset and runs the call again. It also
repeats a call whose connection broke, unless that could post a comment twice. Below 300
calls left, a round starts nothing, so the agents that run can finish. One limit stays: an agent's
call that waits longer than `AGENT_COMMAND_MINUTES` goes to the background of that agent.

### A conflict without CI goes to the fix agent at once — done on 2026-12-16

GitHub runs no CI on a pull request with a merge conflict. The review waited 30 minutes for the checks
and then told the owner that CI never ran. Now it looks for a conflict before it looks at CI.

### An issue that is done in part goes to the owner — done on 2026-12-16

A worker can do only a part of an issue. Its pull request then does not name `Closes #N`, so after the
merge the issue had no label, and nobody heard of the rest. Now `label-merged-issues.sh` finds such an
issue by the branch `issue-N`, adds `needs-input` and a comment, and tells the owner.

## 5. Open questions

1. **Closing pull requests.** Today nothing closes a pull request without a merge. Not decided yet.
   Possible triggers: the owner closes the issue, or the owner adds a label.
2. **A label for promotion.** The owner runs `/promote` by hand today. A label on an issue or a
   comment could start the same steps. Is that wanted?
3. **The name of the config folder.** This plan uses `.minion/`.
4. **Who works on minion-army itself.** The loop could take issues of this repository too, once
   phase 3 is done. Every path here is then owner-only, so the gain may be small.
