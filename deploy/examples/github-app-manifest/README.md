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
3. Within one hour, exchange the code and save the result outside any repo:

   ```sh
   mkdir -p ~/.config/bors-mq && chmod 700 ~/.config/bors-mq
   gh api -X POST /app-manifests/XXXX/conversions > ~/.config/bors-mq/app.json
   chmod 600 ~/.config/bors-mq/app.json
   ```

4. On the App page (`https://github.com/settings/apps/<slug>`), "Install App",
   choose "Only select repositories" and pick the sandbox repo only.
5. Build the env file from `app.json` (never commit it):

   ```sh
   cd ~/.config/bors-mq
   jq -r '"GITHUB_INTEGRATION_ID=\(.id)\nGITHUB_CLIENT_ID=\(.client_id)\nGITHUB_CLIENT_SECRET=\(.client_secret)"' app.json > bors.env
   # webhook is inactive, so any random secret works; bors still requires one
   printf 'GITHUB_WEBHOOK_SECRET=%s\n' "$(openssl rand -hex 32)" >> bors.env
   printf 'GITHUB_INTEGRATION_PEM=%s\n' "$(jq -r .pem app.json | openssl base64 -A)" >> bors.env
   printf 'SECRET_KEY_BASE=%s\n' "$(openssl rand -base64 48 | tr -d '\n')" >> bors.env
   chmod 600 bors.env
   ```

The agent adds the remaining variables when it starts the container with
`--env-file`: `DATABASE_URL`, `DATABASE_USE_SSL=false`, `RELEASE_COOKIE` (random,
the release refuses to start without it), `PUBLIC_HOST=localhost`,
`PUBLIC_PORT=4000`, `PUBLIC_PROTOCOL=http`, `BORS_POLL_PERIOD`. bors calls
`GET /app` at boot and exits if the App id or key is wrong.

## Sandbox repo for the end-to-end test

- Private repo on the same personal account, default branch `main`, no branch
  protection (matches the real repos).
- `bors.toml` on `main`:

  ```toml
  status = ["continuous-integration/jenkins/branch"]
  timeout_sec = 3600
  ```

- A CI stand-in that posts that status on pushes to `staging`, so the test does
  not touch the real Jenkins. A GitHub Actions job on `push: branches: [staging]`
  that fails when any file contains `FAIL`, and posts the result with
  `gh api repos/{owner}/{repo}/statuses/{sha} -f context=continuous-integration/jenkins/branch -f state=...`.
- Three issues and three PRs with `Closes #N` in the body, one PR adding a file
  that contains `FAIL`, to prove batching, bisect, merge commit and issue close.
