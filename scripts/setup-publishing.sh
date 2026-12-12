#!/bin/sh
# setup-publishing.sh — configure GitHub publishing environment and Maven Central
# secrets for this repository, pulling credentials from macOS Keychain and GPG.
#
#   scripts/setup-publishing.sh [options]
#
# Invoked by `mise run publish:setup`. Idempotent: checks whether the GitHub
# environment, labels, and secrets already exist before creating them. Secrets
# are streamed directly into `gh secret set` via pipes — never written to disk
# or echoed to stdout.
#
# Options:
#   --dryrun                 Show what would be created/uploaded without changing GitHub.
#   --force                  Overwrite secrets that already exist in the environment.
#   --repo OWNER/REPO        Target GitHub repository (default: current repo from `gh`).
#   --env NAME               GitHub environment name (default: continuous-deployment).
#   --maven-keychain NAME    macOS Keychain item holding Maven Central username + password
#                            (default: tries 'maven_central.com' then 'Maven Central';
#                            or env MAVEN_KEYCHAIN_ITEM).
#   --gpg-key KEY_ID         GPG secret key ID to export (default: auto-detect if 1 key;
#                            or env GPG_KEY_ID).
#   --gpg-keychain NAME      macOS Keychain service holding the GPG passphrase (default:
#                            auto-lookup pinentry-mac `GnuPG` entry by keygrip, else prompt).
#   -h, --help               Show this help.

set -eu

DRYRUN="false"
FORCE="false"
REPO=""
ENV_NAME="continuous-deployment"
MAVEN_KEYCHAIN="${MAVEN_KEYCHAIN_ITEM:-}"
GPG_KEY="${GPG_KEY_ID:-}"
GPG_KEYCHAIN="${GPG_KEYCHAIN_SERVICE:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --dryrun) DRYRUN="true"; shift ;;
        --force) FORCE="true"; shift ;;
        --repo) REPO="${2:-}"; shift 2 ;;
        --repo=*) REPO="${1#--repo=}"; shift ;;
        --env) ENV_NAME="${2:-}"; shift 2 ;;
        --env=*) ENV_NAME="${1#--env=}"; shift ;;
        --maven-keychain) MAVEN_KEYCHAIN="${2:-}"; shift 2 ;;
        --maven-keychain=*) MAVEN_KEYCHAIN="${1#--maven-keychain=}"; shift ;;
        --gpg-key) GPG_KEY="${2:-}"; shift 2 ;;
        --gpg-key=*) GPG_KEY="${1#--gpg-key=}"; shift ;;
        --gpg-keychain) GPG_KEYCHAIN="${2:-}"; shift 2 ;;
        --gpg-keychain=*) GPG_KEYCHAIN="${1#--gpg-keychain=}"; shift ;;
        -h|--help)
            sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
            exit 0
            ;;
        *)
            echo "setup-publishing.sh: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

# --- Preflight --------------------------------------------------------------
for cmd in gh gpg; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: '$cmd' is required." >&2
        exit 1
    fi
done

if ! gh auth status >/dev/null 2>&1; then
    echo "error: gh is not authenticated. Run 'gh auth login' first." >&2
    exit 1
fi

EXPLICIT_REPO="false"
if [ -n "$REPO" ]; then
    EXPLICIT_REPO="true"
else
    REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
    if [ -z "$REPO" ]; then
        echo "error: could not detect GitHub repository. Pass --repo OWNER/REPO." >&2
        exit 1
    fi
fi

if [ "$REPO" = "happycodelucky/kmp-template" ] && [ "$EXPLICIT_REPO" = "false" ]; then
    echo "error: refusing to configure publishing secrets on the un-rendered template repo." >&2
    echo "       Run this from a rendered repository, or pass --repo OWNER/REPO explicitly." >&2
    exit 1
fi

IS_MACOS="false"
if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
    IS_MACOS="true"
fi

echo "Publishing setup for $REPO (environment: $ENV_NAME)"
[ "$DRYRUN" = "true" ] && echo "Mode: DRY RUN (no changes will be made on GitHub)"

# --- 1. GitHub environment --------------------------------------------------
if gh api "repos/$REPO/environments/$ENV_NAME" >/dev/null 2>&1; then
    echo "  [ok]   environment '$ENV_NAME' already exists"
else
    if [ "$DRYRUN" = "true" ]; then
        echo "  [plan] create environment '$ENV_NAME'"
    else
        gh api -X PUT "repos/$REPO/environments/$ENV_NAME" >/dev/null
        echo "  [new]  created environment '$ENV_NAME'"
    fi
fi

# --- 2. Actions workflow PR permission (for release-pr.yml) -----------------
CAN_APPROVE=$(gh api "repos/$REPO/actions/permissions/workflow" --jq '.can_approve_pull_request_reviews' 2>/dev/null || echo "unknown")
if [ "$CAN_APPROVE" = "true" ]; then
    echo "  [ok]   Actions allowed to create and approve pull requests"
else
    if [ "$DRYRUN" = "true" ]; then
        echo "  [plan] enable Actions 'Allow GitHub Actions to create and approve pull requests'"
    else
        gh api -X PUT "repos/$REPO/actions/permissions/workflow" -F can_approve_pull_request_reviews=true >/dev/null
        echo "  [new]  enabled Actions 'Allow GitHub Actions to create and approve pull requests'"
    fi
fi

# --- 3. Standard labels (changeset opt-out + Dependabot) --------------------
EXISTING_LABELS=$(gh label list --repo "$REPO" --limit 200 --json name --jq '.[].name' 2>/dev/null || true)

ensure_label() {
    label_name="$1"
    label_color="$2"
    label_desc="$3"
    if printf '%s\n' "$EXISTING_LABELS" | grep -qxF "$label_name"; then
        echo "  [ok]   label '$label_name' already exists"
    elif [ "$DRYRUN" = "true" ]; then
        echo "  [plan] create label '$label_name'"
    else
        gh label create "$label_name" --repo "$REPO" --color "$label_color" --description "$label_desc" >/dev/null
        echo "  [new]  created label '$label_name'"
    fi
}

ensure_label "no-changeset" "ededed" "Nothing in this PR reaches consumers — skips the Changeset check"
ensure_label "dependencies" "0366d6" "Pull requests that update a dependency file"

# --- 4. Existing environment secrets (names only) ---------------------------
EXISTING_SECRETS=""
if gh api "repos/$REPO/environments/$ENV_NAME" >/dev/null 2>&1; then
    EXISTING_SECRETS=$(gh api "repos/$REPO/environments/$ENV_NAME/secrets" --jq '.secrets[].name' 2>/dev/null || true)
fi

needs_secret() {
    name="$1"
    if [ "$FORCE" = "true" ]; then
        return 0
    fi
    if printf '%s\n' "$EXISTING_SECRETS" | grep -qxF "$name"; then
        echo "  [ok]   secret '$name' already set (use --force to overwrite)"
        return 1
    fi
    return 0
}

# --- 5. Keychain lookup helpers (macOS) -------------------------------------
# Locate the Maven Central keychain entry as either an Internet Password or a
# Generic Password (matching server/service or label). Sets KEYCHAIN_KIND and
# KEYCHAIN_FLAG so both metadata (account/username) and password use the same
# lookup.
KEYCHAIN_KIND=""
KEYCHAIN_FLAG=""
KEYCHAIN_ITEM=""
KEYCHAIN_META=""

try_keychain_item() {
    item="$1"
    for kind in generic internet; do
        for flag in -s -l; do
            if meta=$(security "find-${kind}-password" "$flag" "$item" 2>/dev/null); then
                KEYCHAIN_KIND="$kind"
                KEYCHAIN_FLAG="$flag"
                KEYCHAIN_ITEM="$item"
                KEYCHAIN_META="$meta"
                return 0
            fi
        done
    done
    return 1
}

find_maven_keychain_entry() {
    if [ -n "$KEYCHAIN_KIND" ]; then
        return 0
    fi
    if [ "$IS_MACOS" != "true" ]; then
        return 1
    fi
    if [ -n "$MAVEN_KEYCHAIN" ]; then
        try_keychain_item "$MAVEN_KEYCHAIN" && return 0
        return 1
    fi
    for candidate in "maven_central.com" "Maven Central"; do
        try_keychain_item "$candidate" && return 0
    done
    return 1
}

read_keychain_account() {
    printf '%s\n' "$KEYCHAIN_META" | sed -n 's/^[[:space:]]*"acct"<blob>="\(.*\)"$/\1/p' | head -n 1
}

read_maven_keychain_password() {
    security "find-${KEYCHAIN_KIND}-password" "$KEYCHAIN_FLAG" "$KEYCHAIN_ITEM" -w
}

# --- 6. GPG key detection ---------------------------------------------------
resolve_gpg_key() {
    if [ -z "$GPG_KEY" ]; then
        keys=$(gpg --list-secret-keys --with-colons 2>/dev/null | awk -F: '$1 == "sec" { print $5 }')
        count=$(printf '%s\n' "$keys" | sed '/^$/d' | wc -l | tr -d ' ')
        if [ "$count" -eq 0 ]; then
            echo "error: no GPG secret keys found in keyring." >&2
            exit 1
        elif [ "$count" -eq 1 ]; then
            GPG_KEY=$(printf '%s\n' "$keys" | sed '/^$/d')
        else
            echo "error: multiple GPG secret keys found. Re-run with --gpg-key <KEY_ID>:" >&2
            gpg --list-secret-keys --keyid-format=long >&2
            exit 1
        fi
    fi

    # Resolve the keygrip (used by pinentry-mac in macOS Keychain under service "GnuPG").
    GPG_KEYGRIP=$(gpg --list-secret-keys --with-colons --with-keygrip "$GPG_KEY" 2>/dev/null \
        | awk -F: '$1 == "grp" { print $10; exit }')
}

find_gpg_passphrase_in_keychain() {
    if [ "$IS_MACOS" != "true" ]; then
        return 1
    fi
    if [ -n "$GPG_KEYCHAIN" ]; then
        security find-generic-password -s "$GPG_KEYCHAIN" -w 2>/dev/null && return 0
        security find-generic-password -l "$GPG_KEYCHAIN" -w 2>/dev/null && return 0
        return 1
    fi
    if [ -n "${GPG_KEYGRIP:-}" ]; then
        security find-generic-password -s "GnuPG" -a "$GPG_KEYGRIP" -w 2>/dev/null && return 0
    fi
    return 1
}

prompt_secret() {
    prompt_label="$1"
    printf '%s: ' "$prompt_label" >&2
    stty -echo 2>/dev/null || true
    IFS= read -r val
    stty echo 2>/dev/null || true
    printf '\n' >&2
    printf '%s' "$val"
}

# --- 7. Upload secrets ------------------------------------------------------
# MAVEN_CENTRAL_USERNAME
if needs_secret "MAVEN_CENTRAL_USERNAME"; then
    if find_maven_keychain_entry; then
        username=$(read_keychain_account)
        if [ -z "$username" ]; then
            echo "error: keychain entry '$KEYCHAIN_ITEM' has no account/username field." >&2
            exit 1
        fi
        if [ "$DRYRUN" = "true" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_USERNAME' from Keychain '$KEYCHAIN_ITEM' ($KEYCHAIN_KIND)"
        else
            printf '%s' "$username" | gh secret set MAVEN_CENTRAL_USERNAME --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_USERNAME' (from Keychain '$KEYCHAIN_ITEM')"
        fi
    else
        label="${MAVEN_KEYCHAIN:-maven_central.com / Maven Central}"
        if [ "$DRYRUN" = "true" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_USERNAME' (Keychain '$label' not found — would prompt)"
        else
            val=$(prompt_secret "Maven Central token username (Keychain '$label' not found)")
            printf '%s' "$val" | gh secret set MAVEN_CENTRAL_USERNAME --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_USERNAME'"
        fi
    fi
fi

# MAVEN_CENTRAL_PASSWORD
if needs_secret "MAVEN_CENTRAL_PASSWORD"; then
    if find_maven_keychain_entry; then
        if [ "$DRYRUN" = "true" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_PASSWORD' from Keychain '$KEYCHAIN_ITEM' ($KEYCHAIN_KIND)"
        else
            read_maven_keychain_password | tr -d '\r\n' | gh secret set MAVEN_CENTRAL_PASSWORD --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_PASSWORD' (from Keychain '$KEYCHAIN_ITEM')"
        fi
    else
        label="${MAVEN_KEYCHAIN:-maven_central.com / Maven Central}"
        if [ "$DRYRUN" = "true" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_PASSWORD' (Keychain '$label' not found — would prompt)"
        else
            val=$(prompt_secret "Maven Central token password")
            printf '%s' "$val" | gh secret set MAVEN_CENTRAL_PASSWORD --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_PASSWORD'"
        fi
    fi
fi

# MAVEN_CENTRAL_SIGNING_KEY
if needs_secret "MAVEN_CENTRAL_SIGNING_KEY"; then
    resolve_gpg_key
    if [ "$DRYRUN" = "true" ]; then
        echo "  [plan] set secret 'MAVEN_CENTRAL_SIGNING_KEY' from GPG key $GPG_KEY"
    else
        gpg --armor --export-secret-keys "$GPG_KEY" \
            | gh secret set MAVEN_CENTRAL_SIGNING_KEY --repo "$REPO" --env "$ENV_NAME"
        echo "  [set]  secret 'MAVEN_CENTRAL_SIGNING_KEY' (from GPG key $GPG_KEY)"
    fi
fi

# MAVEN_CENTRAL_SIGNING_KEY_PASSWORD
if needs_secret "MAVEN_CENTRAL_SIGNING_KEY_PASSWORD"; then
    resolve_gpg_key
    if [ "$DRYRUN" = "true" ]; then
        if [ "$IS_MACOS" = "true" ] && [ -n "${GPG_KEYCHAIN:-}" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_SIGNING_KEY_PASSWORD' from Keychain '$GPG_KEYCHAIN' (or prompt)"
        elif [ "$IS_MACOS" = "true" ] && [ -n "${GPG_KEYGRIP:-}" ]; then
            echo "  [plan] set secret 'MAVEN_CENTRAL_SIGNING_KEY_PASSWORD' from Keychain 'GnuPG' (keygrip $GPG_KEYGRIP) or prompt"
        else
            echo "  [plan] set secret 'MAVEN_CENTRAL_SIGNING_KEY_PASSWORD' (interactive prompt)"
        fi
    else
        if pass=$(find_gpg_passphrase_in_keychain); then
            printf '%s' "$pass" | gh secret set MAVEN_CENTRAL_SIGNING_KEY_PASSWORD --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_SIGNING_KEY_PASSWORD' (from Keychain)"
        else
            val=$(prompt_secret "GPG signing key passphrase (for key $GPG_KEY)")
            printf '%s' "$val" | gh secret set MAVEN_CENTRAL_SIGNING_KEY_PASSWORD --repo "$REPO" --env "$ENV_NAME"
            echo "  [set]  secret 'MAVEN_CENTRAL_SIGNING_KEY_PASSWORD'"
        fi
    fi
fi

echo ""
echo "Done."
