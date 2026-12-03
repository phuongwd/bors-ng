# Polling mode

Polling mode runs bors where GitHub cannot reach it: behind NAT, with no
public endpoint and no tunnel. bors reads from the GitHub REST API what the
webhooks would have sent. It is off by default; with it off, nothing changes.

```sh
BORS_POLLING=true              # start the poller
BORS_POLLING_PERIOD=30000      # ms between ticks (default 60000)
BORS_POLL_PERIOD=30000         # ms between batcher and attemptor polls (default 1800000)
BORS_BATCH_POLL_PERIOD_SEC=30  # s before a running batch or try checks CI again;
                               # replaces each project's batch_poll_period_sec (1800)
BORS_POLLING_INSTALLATIONS_PERIOD=3600000  # ms between installation syncs
```

Create the GitHub App with its webhook inactive
(`deploy/examples/github-app-manifest/`). With the webhook active as well,
every comment and PR event is handled twice. `deploy/examples/local-polling/`
runs bors and PostgreSQL with these settings.

## What the poller does

Each tick, for every project, one project after the other:

1. `GET /repositories/{id}/pulls?state=open&per_page=100`. Each change goes
   to the same handler as the `pull_request` webhook, as the payload GitHub
   would send:

   | Change since bors last saw the PR | Action |
   |-----------------------------------|--------|
   | PR bors has no patch for | `opened` (a command in the body runs) |
   | closed patch, open PR | `reopened` |
   | new title, body or base | `edited` |
   | draft changed | `converted_to_draft` / `ready_for_review` |
   | new head sha | `synchronize` (cancels the approval and any try) |
   | open patch, PR not in the list | `GET pulls/{n}`, then `closed` |

2. `GET /repositories/{id}/issues/comments?sort=created&direction=desc&since=...`,
   page by page until it reaches the newest comment already handled. Each new
   comment on a PR goes, oldest first, to the `issue_comment` webhook handler
   as `created`. Command parsing and permission checks are the webhook's.

The newest comment handled (its id and time) is stored on the project, so a
restart does not replay commands. It moves after each comment: a bors killed
while handling a comment handles that comment again after the restart.

On its first read of a repository, the poller stores the newest comment and
syncs the open PRs, but runs no command: old comments and PR bodies are not
replayed when polling is switched on.

An edited comment keeps its id, which the mark has already passed, so an edit
is not a command, as with webhooks. A comment created and edited between two
ticks is read once, with its edited text.

CI statuses are not read by the poller. The batcher and the attemptor already
poll them every `BORS_POLL_PERIOD`; `BORS_BATCH_POLL_PERIOD_SEC` sets how long
a running batch waits between status checks. Installations and their
repositories are synced every `BORS_POLLING_INSTALLATIONS_PERIOD`, as the
admin page's "Sync installations" button does.

## API calls

Per repository, per tick:

| Call | Count |
|------|-------|
| open PRs | 1 per 100 open PRs |
| new comments | 1, plus 1 per 100 new comments |
| a PR that closed since the last tick | 1 each |

At a 30 s tick that is about 240 calls an hour for a repository with fewer
than 100 open PRs, of the 5000 an hour an installation gets. Add the handlers'
own calls (a comment bors posts, a merge), the batcher's status checks while
a batch runs (`BORS_POLL_PERIOD`), and the hourly installation sync. bors asks
for a new installation token when the cached one is a minute old; that request
counts against the App, not the installation.

## Rate limits

When GitHub answers 403 or 429 for a rate limit, the poller ends the tick for
all projects and waits as long as GitHub asks: `retry-after` if it is given,
else until `x-ratelimit-reset` when `x-ratelimit-remaining` is 0, else one
minute. Each further tick in a row that hits a limit doubles the wait, up to
an hour. Other failures are logged and the next tick tries again. A tick
never starts before the previous one has ended.

## Not covered

- Commands in pull request reviews and review comments: those arrive only by
  the `pull_request_review` and `pull_request_review_comment` webhooks. Use a
  PR comment.
- `check_suite` and `check_run` events: CI results come from status polling,
  at most `BORS_POLL_PERIOD` plus `BORS_BATCH_POLL_PERIOD_SEC` late.
- One bors instance only. Two pollers on one database handle each comment
  twice.
