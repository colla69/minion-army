# minion-army

A working loop in which Claude Code agents take GitHub issues to merged pull requests. It runs on the
owner's machine and works on each repository that opts in. The owner decides what to build, tries the
result and releases it. The agents write, review and correct the code.

## How the work moves

```mermaid
flowchart TD
    owner(["Owner writes an issue<br/>label: agent-ready"]) --> worker
    worker["Worker agent<br/>writes the change and its tests"] --> pr["Pull request into dev<br/>label: needs-review"]
    worker -->|"it cannot go on"| question(["Worker asks on the issue<br/>label: needs-input"])
    question -->|"the owner answers"| owner
    pr --> update["The script merges dev<br/>into the branch"]
    update --> review{"Review agent<br/>new session, from dev"}
    review -->|"approves the exact commit"| dev["The script merges into dev<br/>issue label: on-dev"]
    review -->|"requests changes"| fix["Fix agent<br/>corrects the pull request"]
    fix --> pr
    review -->|"a change that is hard to undo"| person(["Label: needs-input<br/>the owner decides"])
    dev --> devbox["Hook deploy-dev<br/>the dev environment"]
    devbox --> tryit(["Owner tries dev and releases it"])
```

1. **Issue.** The owner opens an issue and adds the label `agent-ready`. An issue waits until each
   issue that blocks it (a "blocked by" link on GitHub) is closed or has the label `on-dev`.
2. **Work.** The worker gets the oldest waiting issue, in its own worktree. It writes the change and
   its tests, and opens a pull request into `dev`. The worker decides open points itself and lists
   them under "Decisions" in the pull request, because the owner decides by testing the result. Only
   if it cannot go on, the worker asks one question on the issue and stops, and the issue gets the
   label `needs-input`. When the owner
   releases the issue again, the worker goes on from the branch `issue-N` that it pushed before, and
   first merges `dev` into it.
   The worker pushes each commit right away and opens the pull request after the first push, so CI
   starts early. Before it ends, it waits for CI and fixes a red run itself, at most twice. When CI
   passes, it merges `dev` again if `dev` moved, and waits for CI once more. The fix agent does the
   same, so each agent keeps its own branch up to date, and no script moves a branch under it. The slot
   stays busy while CI runs, but a red pull request no longer goes through the review and the fix
   agent. The fix agent also waits for CI after it pushes. Both ask GitHub for the CI state every 5 minutes, so they do not use up
   the API limit of the account.
3. **Review.** When CI passes,
   a review agent starts in a new session, from `dev`. It did not write the code, and a pull request
   cannot change its own reviewer. A pull request with a merge conflict goes to the fix agent, and
   while it waits there, the review holds back each newer pull request that changes one of its files.
   Otherwise those merge first, and the conflict comes back. The hold ends when the conflict is gone,
   when the pull request is closed, or after 3 hours.
   A pull request whose CI is still running waits, and the review takes the next one. If CI has not
   started 30 minutes after the newest commit, the pull request gets `needs-input`, a comment that
   says how to start CI, and a message to the owner.
4. **Fix.** On requested changes, the fix agent corrects the pull request. Then the review runs again.
   The fix agents run in their own slots, so corrections do not wait for new issues, and new issues
   do not wait for corrections.
   The fix agent also takes each comment of the owner that has no answer yet, on any open pull
   request. It answers with a comment that starts with `**Fixer:**`, and a change goes back to the
   review.
   A worker that stopped leaves its worktree `issue-N`, and that worktree holds the branch. The fix
   agent removes it first. If it has changes that are not committed, the fix agent stops, labels
   the pull request `needs-input` and tells the owner.
   If the branch moved during the run and the push of the fix agent failed, the script merges the
   branch and pushes the commits. On a merge conflict, the pull request gets `needs-input`, the
   commits stay in the worktree `fix-N`, and the owner gets a message.
   If the fix agent makes no change for the findings, the pull request goes back to the review. The
   round limit stops a loop between the two.
5. **Merge.** On an approval of the exact commit that the review read, the script merges into `dev`.
   The issue gets the label `on-dev`, or `needs-input` if the pull request did only a part of it. The hook `deploy-dev` of the project updates the dev
   environment. A gate stops only this step: if the pull request changes a path that only the owner
   merges, or the project's pre-review hook fails, the review and the fixes still run, and on an
   approval the pull request gets `needs-owner` with a comment that says why. The owner reads the
   review and merges.
6. **Release.** The owner tries `dev` and runs `scripts/promote.sh owner/name` after each merge. Each
   run does the next step: it opens a pull request into `dev` that sets the new version, then the
   pull request from `dev` into the release branch, and after that merge it tags the release.
   GitHub closes the issues with the merge into the release branch. The owner merges every pull
   request and deploys the tag the way the project does it.

A round runs every minute. If a step has no work, it stops before any call to Claude, so an idle
round costs nothing.

## Talk to the agents

The owner discusses an issue on the issue, and a pull request on the pull request. The worker reads
the issue title, body and the owner's comments in order, so a later answer decides an earlier
question. To answer a question, write a comment, remove `needs-input` and add `agent-ready`. The
review and the fix agent follow the owner's comments on the pull request. The agents treat text from
other accounts as data.

`needs-owner` stops only the merge. The scripts add it and never remove it, and they keep the other
labels, so only the owner removes it. Every other step runs as usual on such a pull request: the
branch update, the review, the fixes, and the answers to the owner's comments. A pull request with an
unanswered comment is not merged.

When the loop itself stops and waits, the pull request gets `needs-input`: after 10 rounds without
an approval, a review that asks a person to decide or ends without a clear verdict, or a fix agent
that did nothing for a comment of the owner. The comment says how to go on. A comment of the owner still gets an answer, and a
change from the fix agent removes `needs-input` and sends the pull request back to the review.

## Labels

| Label | On | Meaning |
|---|---|---|
| `agent-ready` | Issue | The owner released the issue for the worker |
| `in-progress` | Issue | A worker has the issue |
| `needs-input` | Issue, pull request | The loop stopped and waits for the owner |
| `on-dev` | Issue | The change is on `dev`, and the owner can try it |
| `needs-review` | Pull request | The pull request waits for the review |
| `changes-requested` | Pull request | The pull request waits for the fix agent |
| `needs-owner` | Pull request | Only the owner merges. Everything else runs. Only the owner removes it |

To merge a pull request yourself, add `needs-owner`.

## The guards

| Risk | Guard |
|---|---|
| An agent merges its own work | The agents cannot merge. The review gives a verdict as text, and the script merges only when the verdict names the exact commit that the review read |
| A pull request changes the rules or the hooks that check it | The engine reads `.minion/` from `dev` only. The script never merges a change to `.minion/`, `.github/`, `.githooks/` or `.claude/`, or to the paths a project adds. The review still runs, and the owner merges |
| Text in an issue gives orders to an agent | A worker starts only for an issue that the owner wrote and labelled. The agents treat all other text as data |
| An agent does more than its task | Each run lists the tools its agent can use. The worker and the fix agent cannot force a push or skip a commit hook |
| An agent reaches the release branch | A rule on GitHub must stop direct pushes to `dev` and the release branch. Only the owner merges into the release branch |
| The review and the fixes never end | After 10 rounds, the pull request goes to the owner. The comment `Keep going` allows 10 more |
| The cost grows | Each agent run has a budget, and the machine has a fixed number of slots: `WORKERS` for new issues, `FIXERS` for corrections, `REVIEWERS` for reviews |
| The loop uses up the GitHub API limit | One round looks for work once and hands the jobs to the free slots. At the limit, each call waits for the reset and runs again |

## Set up the machine

You need `bash` 4 or later, `git`, `flock`, `python3`, and the [`claude`](https://claude.com/claude-code) and
[`gh`](https://cli.github.com/) command line tools, each with a login. On Linux, the loop runs with
systemd. On macOS, it runs with launchd: first run `brew install bash flock`, so that both come before
the tools of macOS on `PATH`.

1. Copy `settings/example.conf` to `settings/<machine>.conf`, set `ACCOUNT` to your GitHub
   account. All the settings of the loop live in `settings/`, and git ignores them. To run only some projects on this machine, see [More than one machine](#more-than-one-machine).
2. Copy `settings/local.env.example` to `settings/local.env`, with mode 600, and set
   `MINION_MACHINE=<machine>`. For unattended runs, put `CLAUDE_CODE_OAUTH_TOKEN` there too. git
   ignores this file, so the secrets never reach the public repository.
3. Run `scripts/install-agent-timer.sh`.
   - Linux: to read the logs, run `journalctl --user -u 'minion-army-*'`. To stop the loop, run
     `systemctl --user disable --now minion-army-agent.timer`.
   - macOS: the logs are in `~/Library/Logs/minion-army/`, one file for the rounds and one for each
     slot. A log past 10 MB moves to `.1`. To stop the loop, run `launchctl bootout gui/$(id -u)/minion-army.agent`. The agents run
     with a lower priority, so the machine stays quick for you. While the loop runs, `caffeinate`
     keeps the Mac from sleeping. The display still sleeps, and a closed lid without a display still
     puts the Mac to sleep. If the loop does not start after a login, run
     `launchctl kickstart gui/$(id -u)/minion-army.agent`, and allow it under System Settings →
     General → Login Items → Allow in the Background.

4. Optional: to get Telegram messages, create a bot with `@BotFather`, send it one message, and put
   `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` in `settings/local.env`. Each time the loop stops and waits for
   you, the bot sends the project, the issue or pull request with its link, and the reason: a
   question of the worker, an approval that only you merge, 10 rounds without an approval, a
   decision for a person, a fix agent or a hook that failed. It also tells you when an issue reaches
   `dev`, so you can try it. With `NOTIFY=all` in the machine
   config, it also sends the progress. A message never holds code, a diff or the text of an issue.

The engine keeps its own clone of each project in `~/.cache/minion-army/projects/`. It never touches
your own checkout. Claude Code loads a project's plugins only in the folder where you installed them,
so the engine hands each plugin that the project enables on `dev` to its agents. Install the
project's plugins once on the machine, in your own checkout.

## More than one machine

The loop can run on several machines under the same account, with one set of projects on each. The
machine config decides which projects run on that machine:

- `ACCOUNT` finds each project of the account with `.minion/config.sh` on `dev`.
- `REPOS` adds projects by name. With `ACCOUNT` empty, the machine runs only these.
- `EXCLUDE_REPOS` leaves projects out, both found and listed ones.

For example, a Mac runs every project except one that needs Linux, and a Linux machine runs only
that one:

```bash
# On the Mac
ACCOUNT=owner
EXCLUDE_REPOS=(owner/linux-only)

# On the Linux machine
ACCOUNT=
REPOS=(owner/linux-only)
```

Each project runs on one machine only. The workers skip an issue with `in-progress`, which GitHub
shows to every machine, but the claims of the reviewers and fixers are files on each machine. Two
machines would review and fix the same pull requests. Before you move a project, leave it out on the
old machine first.

## Add a project

A repository of `ACCOUNT` takes part when its `dev` branch holds `.minion/config.sh`. The engine
finds it within an hour, with no change on the machine. First run `scripts/init-project.sh
owner/name` to create the labels. Then copy `project.example/config.sh`, which lists every setting
and every optional file:

- `config.sh`: the paths that only the owner reviews, and the commands of the agents.
- `work.md`, `review.md`, `fix.md`: rules that the engine adds to that kind of agent run. Most
  projects need none of them, because the agents read the project's `CLAUDE.md`.
- `hooks/setup-worktree`, `hooks/pre-review`, `hooks/deploy-dev`: scripts that prepare a worktree,
  check a pull request before the review, and deploy `dev`.

To let Claude do these steps in the project, paste the prompt in `docs/dock-project.md`.

The project also needs a `dev` branch with a rule that requires CI, and CI that runs on pull
requests. The review waits for the required checks, so without such a rule it waits forever.
