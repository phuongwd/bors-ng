#!/bin/sh
# Owner steps 3 and 5 in one command: exchange the code GitHub gave after
# "Create GitHub App" for the App's credentials, and write them as an env file
# for bors. Prints no secret.
#
#   ./exchange-code.sh <code>
#
# Writes, each with mode 600, in $BORS_MQ_DIR (default ~/.config/bors-mq):
#   app.json  GitHub's answer, kept as the only copy of the private key
#   bors.env  GITHUB_INTEGRATION_ID, GITHUB_INTEGRATION_PEM, GITHUB_CLIENT_ID,
#             GITHUB_CLIENT_SECRET, GITHUB_WEBHOOK_SECRET, SECRET_KEY_BASE,
#             RELEASE_COOKIE
# Needs gh, jq and openssl. The code works once, for one hour.
set -eu

code="${1:-}"
case "$code" in
  "" | *[!A-Za-z0-9_-]*)
    echo "usage: $0 <code>   (the code= value from the redirect after creating the App)" >&2
    exit 2
    ;;
esac

dir="${BORS_MQ_DIR:-$HOME/.config/bors-mq}"
umask 077
mkdir -p "$dir"
chmod 700 "$dir"

for f in app.json bors.env; do
  if [ -e "$dir/$f" ]; then
    echo "$dir/$f exists; move it away first, this script does not overwrite it" >&2
    exit 1
  fi
done

tmp="$dir/.app.json.$$"
trap 'rm -f "$tmp" "$dir/.bors.env.$$"' EXIT

gh api -X POST "/app-manifests/$code/conversions" > "$tmp"
chmod 600 "$tmp"

{
  jq -r '"GITHUB_INTEGRATION_ID=\(.id)",
         "GITHUB_CLIENT_ID=\(.client_id)",
         "GITHUB_CLIENT_SECRET=\(.client_secret)"' "$tmp"
  # The webhook is inactive, but bors needs a secret to start.
  secret="$(jq -r '.webhook_secret // empty' "$tmp")"
  [ -n "$secret" ] || secret="$(openssl rand -hex 32)"
  printf 'GITHUB_WEBHOOK_SECRET=%s\n' "$secret"
  printf 'GITHUB_INTEGRATION_PEM=%s\n' "$(jq -r .pem "$tmp" | openssl base64 -A)"
  printf 'SECRET_KEY_BASE=%s\n' "$(openssl rand -base64 48 | tr -d '\n')"
  printf 'RELEASE_COOKIE=%s\n' "$(openssl rand -hex 32)"
} > "$dir/.bors.env.$$"
chmod 600 "$dir/.bors.env.$$"

mv "$tmp" "$dir/app.json"
mv "$dir/.bors.env.$$" "$dir/bors.env"

slug="$(jq -r .slug "$dir/app.json")"
echo "Wrote $dir/app.json and $dir/bors.env (mode 600)."
echo "App: $slug (id $(jq -r .id "$dir/app.json"))."
echo "Next: install it on the repos bors should manage: https://github.com/apps/$slug/installations/new"
