# Spike: can this fork be our merge queue

Base: leanprover-community/bors-ng master (77b352c, 206 commits ahead of the
archived upstream, 12 behind; the 12 are dependabot bumps it already supersedes).
Licence: Apache-2.0, unchanged.

Target setup: private repo on a personal GitHub Free account, no branch
protection, Jenkins on one Mac posting plain commit statuses, no inbound
webhooks, PRs opened and approved by agents acting as the repo owner.

## Verdict

Workable base. Batching, bisect, merge commits and plain commit statuses work as
is. The one real gap is that commands (`bors r+`) arrive only by webhook. Polling
mode needs a comment and PR-head poller (about 200-300 lines of Elixir plus
tests). Without it, the fallback is a tunnel.

## The 7 cases

| # | Case | Status | Where / size |
|---|------|--------|--------------|
| 1 | Personal account, no protection | As is | bors pushes with the App token; needs only repo permissions. Nothing stops an agent merging by hand: that is policy. |
| 2 | Plain Jenkins commit status | Config | `bors.toml`: `status = ["continuous-integration/jenkins/branch"]`; optional `pr_status = ["continuous-integration/jenkins/pr-merge"]` |
| 3 | Batch, split on failure | As is | `lib/worker/batcher/divider.ex` bisects; `max_batch_size` in `bors.toml` |
| 4 | Queue branch Jenkins can tell apart | Config | branch `staging` (project setting); Jenkins needs `staging` in the job includes. `staging.tmp` carries `[ci skip]` and is not in the includes. |
| 5 | No inbound webhooks | Code change | see below |
| 6 | Agent approves as owner | As is | `gh pr comment N --body "bors r+"` by a user in the project reviewers list. No self-approval check. Do not set `required_approvals` (that reads GitHub reviews, which an author cannot give). |
| 7 | Merge commits, PR shown merged, `Closes #N` | As is | one merge commit per batch, parents = main + every PR head, then fast-forward of main. PR bodies go into the commit message, so `Closes #N` reaches main. |

Case 7 detail: a batch of 3 PRs gives one octopus merge commit, not 3 merge
commits. GitHub shows each PR as merged because its head is reachable from main.

## Case 5: events and polling

| Event | Used for | Polling fallback today |
|-------|----------|------------------------|
| `issue_comment`, `pull_request_review`, `pull_request_review_comment` | commands (`r+`, `r-`, `retry`, `try`) | none |
| `pull_request` (`synchronize`, `closed`, draft) | cancel approval on push, close patch | partial: a moved head is caught when the batch starts, as `:race`, which fails the whole batch |
| `status`, `check_run`, `check_suite` | wake the batcher on CI result | yes: `BORS_POLL_PERIOD` (default 30 min) and `projects.batch_poll_period_sec` (default 1800, not in the settings UI) |
| `installation`, `installation_repositories`, `repository` | add/remove projects | yes: admin "Sync installations" button |

Polling mode needs:
1. A per-project poller: `GET issues/comments?since=` (one call covers all PR
   comments) fed into `Command.run`, deduplicated by comment id; and
   `GET pulls?state=open` to compare heads and do what `synchronize` does.
   About 2 calls per tick per repo; at 30 s that is 240/h of the 5000/h limit.
2. Set `BORS_POLL_PERIOD` and `batch_poll_period_sec` to about 60 s (env var
   default or settings field: small change in `lib/database/project.ex` and the
   settings template).

The dashboard OAuth login works on localhost, so it needs no inbound access.

## GitHub API

- All repo calls use `/repositories/{id}/...`. The REST docs do not list this
  form. It answered `GET` requests on 2026-12-03, but it can break without notice.
- Webhook signature check uses only `X-Hub-Signature` (SHA-1). GitHub keeps it
  "for legacy purposes" and recommends `X-Hub-Signature-256`. Irrelevant in
  polling mode.
- Preview `Accept` headers (`machine-man-preview`, `hellcat-preview`) are no
  longer needed; GitHub ignores them.
- No endpoint in use is marked deprecated or removed.

## What was run

- `mix test` in `hexpm/elixir:1.20.4-erlang-29.1.2-debian-trixie-20261020-slim`
  with Postgres 16: 893 passed (7 doctests, 886 tests), 0 failed.
- `docker build` of the fork's Dockerfile on arm64: passed.
- Image boot with throwaway credentials: migrations run, then bors calls
  `GET /app` and exits on 404 (fake App id). It also refuses to start without
  `RELEASE_COOKIE`. The published GHCR image is amd64 only.

## Next steps

1. Owner creates the App and a sandbox repo
   (`deploy/examples/github-app-manifest/README.md`).
2. End-to-end run with a webhook tunnel, to prove cases 3, 4, 6, 7 against real
   GitHub before writing new code.
3. Build the comment and PR-head poller, with tests; then turn the tunnel off.
4. Add `staging` to the Jenkins job and decide the Sonar handling for the
   staging branch build.
5. Track leanprover master as upstream; keep our changes in small commits that
   could go back to them.
