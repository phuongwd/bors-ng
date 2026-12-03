# GitHub App for a polling-mode bors-ng

`create-app.html` registers a private GitHub App from a manifest. The webhook is
created inactive, because this setup runs bors behind NAT and polls GitHub.

## Permissions and events

| Permission    | Access | Why                                                       |
|---------------|--------|-----------------------------------------------------------|
| Metadata      | read   | required by GitHub                                        |
| Contents      | write  | create `staging`, `staging.tmp`, merge commits, push main |
| Pull requests | write  | read PRs, post comments, close squashed PRs               |
| Issues        | write  | PR comments and labels go through the issues API          |
| Commit status | write  | post the `bors` status, read CI statuses                  |
| Checks        | read   | read check runs on the staging commit                     |

Events (only delivered when the webhook is active): `issue_comment`,
`pull_request`, `pull_request_review`, `pull_request_review_comment`, `status`,
`check_run`, `check_suite`, `repository`. Organization permissions and events
(`member`, `membership`, `team`, `organization`) are left out: the target repos
belong to a personal account.

## Owner steps (about 5 minutes)

1. Open `create-app.html` in the browser logged in as the repo owner and press
   "Create GitHub App". Check the permissions on the GitHub page, then confirm.
2. GitHub redirects to `http://localhost:4000/?code=XXXX`. The page will not
   load; copy the `code` value from the address bar.
3. Within one hour, exchange the code. This writes `app.json` and `bors.env`
   with mode 600 to `~/.config/bors-mq` (`BORS_MQ_DIR` changes it) and prints
   no secret:

   ```sh
   deploy/examples/github-app-manifest/exchange-code.sh XXXX
   ```

4. Install the App with the link the script prints: "Only select
   repositories", and pick the repos bors should manage.

`bors.env` holds the App's id, key and OAuth client, a webhook secret (bors
needs one even with the webhook inactive), `SECRET_KEY_BASE` and
`RELEASE_COOKIE`. The rest (`DATABASE_URL`, `PUBLIC_HOST=localhost`, the
polling settings) is in `deploy/examples/local-polling/compose.yaml`; see
`POLLING.md`.

## Sandbox repo for the end-to-end test

- Private repo on the same personal account, default branch `main`, no branch
  protection (matches the real repos).
- `bors.toml` on `main`:

  ```toml
  status = ["continuous-integration/jenkins/branch"]
  timeout_sec = 3600
  ```

- A CI stand-in that posts that status on pushes to `staging`, so the test does
  not touch the real Jenkins: `deploy/examples/local-polling/ci-standin.sh
  <owner/repo>` runs on the same machine, watches the `staging` head with the
  GitHub API, and posts failure when a file contains `FAIL`, else success.
- Three issues and three PRs with `Closes #N` in the body, one PR adding a file
  that contains `FAIL`, to prove batching, bisect, merge commit and issue close.
