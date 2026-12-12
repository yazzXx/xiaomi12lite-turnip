#!/usr/bin/env bash
# Create the public GitHub repository, push the source and (optionally) upload
# the packaged Magisk module as a release asset.
#
# Usage:
#   GITHUB_TOKEN=ghp_xxx scripts/publish.sh
#
# Optional env:
#   GITHUB_OWNER   account/org (defaults to the token owner)
#   GITHUB_REPO    repository name (default: xiaomi12lite-turnip)
#   VERSION        release version (default: 1.0.0)
#   PUBLISH_RELEASE=0  skip the GitHub release/asset upload
#
# The token is never written to .git/config or to disk.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOKEN="${GITHUB_TOKEN:-}"
OWNER="${GITHUB_OWNER:-}"
REPO="${GITHUB_REPO:-xiaomi12lite-turnip}"
VERSION="${VERSION:-1.0.0}"
API="${GITHUB_API_URL:-https://api.github.com}"
UPLOAD="${GITHUB_UPLOAD_URL:-https://uploads.github.com}"
DIST="$ROOT/dist"
ZIP="$DIST/xiaomi12lite-turnip-v$VERSION-magisk.zip"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[ -n "$TOKEN" ] || die "GITHUB_TOKEN is not set"

auth=(-H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json"
      -H "X-GitHub-Api-Version: 2022-11-28")

if [ -z "$OWNER" ]; then
  log "Resolving token owner"
  OWNER="$(curl -fsSL "${auth[@]}" "$API/user" | python3 -c 'import json,sys; print(json.load(sys.stdin)["login"])')" \
    || die "cannot read /user - is the token valid?"
fi
log "Target: github.com/$OWNER/$REPO"

# ---------------------------------------------------------------- create repo
log "Creating repository (public)"
tmp="$(mktemp)"
code="$(curl -sS -o "$tmp" -w '%{http_code}' "${auth[@]}" -X POST "$API/user/repos" \
  -d "$(python3 - "$REPO" <<'PY'
import json, sys
print(json.dumps({
    "name": sys.argv[1],
    "description": "Mesa Turnip (freedreno/KGSL) for the Xiaomi 12 Lite (taoyao, Snapdragon 778G / Adreno 642L), Android arm64.",
    "private": False,
    "has_issues": True,
    "has_wiki": False,
    "has_projects": False,
    "auto_init": False,
})) 
PY
)")"
case "$code" in
  201) log "Repository created" ;;
  422) warn "Repository already exists (or name unavailable) - continuing" ;;
  401|403) cat "$tmp" >&2; die "authentication/authorization failed" ;;
  *) cat "$tmp" >&2; die "GitHub API returned HTTP $code" ;;
esac
rm -f "$tmp"

# --------------------------------------------------------------------- commit
cd "$ROOT"
if [ ! -d .git ]; then
  log "Initialising git repository"
  git init -q -b main
fi

git add -A
if ! git diff --cached --quiet; then
  # GitHub links commits by email. If the repository has no identity yet, use
  # the authenticated account's noreply address, which works even when the
  # account keeps its real email private and still attributes the commit.
  if [ -z "$(git config user.email || true)" ]; then
    log "Configuring commit identity for $OWNER"
    uid="$(curl -fsSL "${auth[@]}" "$API/user" \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')" \
      || die "cannot read /user"
    git config user.name "$OWNER"
    git config user.email "${uid}+${OWNER}@users.noreply.github.com"
  fi
  commit_name="$(git config user.name)"
  commit_email="$(git config user.email)"
  log "Committing as $commit_name <$commit_email>"
  git commit -q -m "Turnip v$VERSION for Xiaomi 12 Lite"
  log "Committed working tree"
else
  log "Nothing to commit"
fi

# ----------------------------------------------------------------------- push
if git remote get-url origin >/dev/null 2>&1; then
  git remote set-url origin "https://github.com/$OWNER/$REPO.git"
else
  git remote add origin "https://github.com/$OWNER/$REPO.git"
fi

basic="$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')"
push_args=(-u origin main)
if [ "${FORCE_PUSH:-0}" = "1" ]; then
  warn "Force-pushing main (history rewrite)"
  push_args=(--force-with-lease -u origin main)
fi
log "Pushing main"
git -c http.extraHeader="AUTHORIZATION: basic $basic" push "${push_args[@]}"

# -------------------------------------------------------------------- release
if [ "${PUBLISH_RELEASE:-1}" = "1" ] && [ -f "$ZIP" ] && [ -f "$ZIP.sha256" ]; then
  log "Creating release v$VERSION"
  tmp="$(mktemp)"
  code="$(curl -sS -o "$tmp" -w '%{http_code}' "${auth[@]}" -X POST \
    "$API/repos/$OWNER/$REPO/releases" \
    -d "$(python3 - "$VERSION" <<'PY'
import json, sys
v = sys.argv[1]
print(json.dumps({
    "tag_name": f"v{v}",
    "target_commitish": "main",
    "name": f"Turnip v{v}",
    "body": (
        "Mesa Turnip (freedreno/KGSL) for the Xiaomi 12 Lite (taoyao).\n\n"
        "* Target: Android arm64, API 30+, 16 KB page aligned\n"
        "* Built from Mesa main (commit in README.txt inside the module)\n"
        "* Install the Magisk zip attached below\n\n"
        "See README.md and docs/INSTALL.md."
    ),
    "draft": False,
    "prerelease": False,
}))
PY
)")"
  release_id=""
  if [ "$code" = "201" ]; then
    release_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$tmp")"
  else
    # The tag usually already exists when re-running after a failure; attach the
    # assets to that release instead of giving up.
    warn "Release creation returned HTTP $code; looking for an existing v$VERSION release"
    release_id="$(curl -fsSL "${auth[@]}" \
      "$API/repos/$OWNER/$REPO/releases/tags/v$VERSION" 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' 2>/dev/null || true)"
    [ -n "$release_id" ] || cat "$tmp" >&2
  fi
  rm -f "$tmp"

  if [ -n "$release_id" ]; then
    assets=("$ZIP" "$ZIP.sha256")
    # Optional adrenotools (ADPKG) package for emulators.
    adreno="$DIST/xiaomi12lite-turnip-v$VERSION-adrenotools.zip"
    if [ -f "$adreno" ]; then
      assets+=("$adreno" "$adreno.sha256")
    fi

    for asset in "${assets[@]}"; do
      name="$(basename "$asset")"
      log "Uploading $name"
      curl -fsSL "${auth[@]}" -X POST \
        -H "Content-Type: application/octet-stream" \
        --data-binary "@$asset" \
        "$UPLOAD/repos/$OWNER/$REPO/releases/$release_id/assets?name=$name" \
        >/dev/null
    done
    log "Release: https://github.com/$OWNER/$REPO/releases/tag/v$VERSION"
  fi
else
  warn "No package at $ZIP - run scripts/package.sh to build it"
fi

log "Done: https://github.com/$OWNER/$REPO"
