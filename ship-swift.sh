#!/usr/bin/env bash
# ship-swift.sh — full release pipeline for native Swift Presspeech.
#
# Designed for unattended agent operation: there's nothing to remember
# between invocations. Reads the current version out of
# swift/Info.plist, bumps it, builds a release-optimised binary, wraps
# it in a signed + notarised .app, tags the commit, creates the
# GitHub release, and updates + verifies the sibling Homebrew Cask in
# one shot.
#
#   ./ship-swift.sh                 # default: bump patch (0.2.0 -> 0.2.1)
#   ./ship-swift.sh --minor         # 0.2.x -> 0.3.0
#   ./ship-swift.sh --major         # 0.x.x -> 1.0.0
#   ./ship-swift.sh --version 0.2.5 # explicit
#   ./ship-swift.sh --qualify      # wait for hands-on checks of the signed archive before publication
#   ./ship-swift.sh --dry-run       # build everything, skip git/tag/release/cask
#   ./ship-swift.sh --no-cask       # ship binary + GitHub release, skip Cask bump
#   ./ship-swift.sh --skip-qa       # emergencies only: skip self-tests, smoke test, CI-green gate
#   ./ship-swift.sh --cask-only 0.2.5 # resume: redo only the Cask stage for a published release
#   ./ship-swift.sh --self-test     # exercise release helper checks, no build/release
#   ./ship-swift.sh --build-run ID # sign a verified hosted build without local compilation
#
# Pre-flight requires:
#   - clean working tree on `main`
#   - notary credentials stored (keychain profile "presspeech-notary")
#   - gh CLI authenticated for github.com
#   - brew CLI installed for post-release Cask verification
#   - clean sibling Homebrew tap on main with canonical fetch/push origin;
#     clean behind checkouts are fast-forwarded; ahead/diverged work is refused
#   - sibling Homebrew tap at ../homebrew-presspeech (override with
#     PRESSPEECH_HOMEBREW_TAP=/path/to/tap)
#
# Recovery: if anything after the build fails, swift/Info.plist and
# synced docs metadata may be locally mutated. Reset with `git checkout
# swift/Info.plist README.md docs/` and try again. Built artefacts in
# swift/dist/ are safe to delete. If the GitHub release published but
# the Cask stage failed, resume with `./ship-swift.sh --cask-only
# <version>` instead of re-running the full flow.

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
SWIFT_DIR="$PROJECT_DIR/swift"
INFO_PLIST="$SWIFT_DIR/Info.plist"
ENTITLEMENTS="$PROJECT_DIR/entitlements.plist"
APP="$SWIFT_DIR/dist/Presspeech.app"
ZIP_OUT="$SWIFT_DIR/dist/Presspeech.zip"
ZIP_CHECKSUM="$ZIP_OUT.sha256"
NOTARY_PROFILE="presspeech-notary"
CASK_TAP="${PRESSPEECH_HOMEBREW_TAP:-$PROJECT_DIR/../homebrew-presspeech}"
CASK_FILE="$CASK_TAP/Casks/presspeech.rb"
CASK_TOKEN="rcourtman/presspeech/presspeech"
# Directory-level superset of SYNCED_PATHS in scripts/sync-docs.py
# (synced files live at README.md and CHANGELOG.md, under docs/, and — for the
# release size caption inside designed artwork — under icon/). Deliberately
# coarse: a path added to SYNCED_PATHS alone is still committed and
# rolled back here without this list needing a matching edit. Pre-flight
# rejects untracked files under these paths so `git add docs` cannot
# sweep strays into the release commit.
DOC_SYNC_PATHS=(
    README.md
    CHANGELOG.md
    docs
    icon
)
NO_ATTRIBUTION_CHECKER="${NO_ATTRIBUTION_CHECKER:-/Users/rcourtman/.codex/skills/github-no-attribution/scripts/check_no_attribution.py}"
ROLLBACK_RELEASE_MUTATIONS=0

# ---- 0. CLI ---------------------------------------------------------------
BUMP=patch
TARGET=""
DRY_RUN=0
QUALIFY=0
NO_CASK=0
SELF_TEST=0
SKIP_QA=0
CASK_ONLY=0
CASK_ONLY_VERSION=""
BUILD_RUN=""
PREBUILT_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --patch)   BUMP=patch; shift ;;
        --minor)   BUMP=minor; shift ;;
        --major)   BUMP=major; shift ;;
        --version) TARGET="$2"; BUMP=explicit; shift 2 ;;
        --qualify) QUALIFY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --no-cask) NO_CASK=1; shift ;;
        --skip-qa) SKIP_QA=1; shift ;;
        --build-run)
            [[ $# -ge 2 ]] || { echo "--build-run needs a workflow run ID" >&2; exit 1; }
            BUILD_RUN="$2"; shift 2 ;;
        --cask-only)
            [[ $# -ge 2 ]] || { echo "--cask-only needs a version argument (X.Y.Z)" >&2; exit 1; }
            CASK_ONLY=1; CASK_ONLY_VERSION="$2"; shift 2 ;;
        --self-test) SELF_TEST=1; shift ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's|^# \{0,1\}||'
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

if [[ "$QUALIFY" -eq 1 && ( "$DRY_RUN" -eq 1 || "$CASK_ONLY" -eq 1 || "$SKIP_QA" -eq 1 ) ]]; then
    echo "--qualify requires the full release checks and a notarised build" >&2
    exit 1
fi

if [[ -n "$BUILD_RUN" ]]; then
    [[ "$BUILD_RUN" =~ ^[0-9]+$ ]] || { echo "--build-run needs a workflow run ID" >&2; exit 1; }
    [[ "$SKIP_QA" -eq 0 && "$CASK_ONLY" -eq 0 ]] || { echo "--build-run cannot skip QA or use cask-only mode" >&2; exit 1; }
fi

if [[ "$CASK_ONLY" -eq 1 && ( "$DRY_RUN" -eq 1 || "$NO_CASK" -eq 1 ) ]]; then
    echo "--cask-only cannot be combined with --dry-run or --no-cask" >&2
    exit 1
fi

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }

SWIFTPM_CACHE_PATH="${PRESSPEECH_SWIFTPM_CACHE_PATH:-}"
if [[ -n "$SWIFTPM_CACHE_PATH" && "$SWIFTPM_CACHE_PATH" != /* ]]; then
    die "PRESSPEECH_SWIFTPM_CACHE_PATH must be absolute"
fi

invoke_swift() {
    local subcommand="$1"
    shift
    if [[ -n "$SWIFTPM_CACHE_PATH" ]]; then
        command swift "$subcommand" --cache-path "$SWIFTPM_CACHE_PATH" "$@"
    else
        command swift "$subcommand" "$@"
    fi
}

rollback_release_mutations_on_exit() {
    local status=$?
    if [[ "$status" -ne 0 && "$ROLLBACK_RELEASE_MUTATIONS" -eq 1 ]]; then
        warn "Release failed before commit completed; reverting Info.plist and synced docs."
        git -C "$PROJECT_DIR" checkout -- "$INFO_PLIST" "${DOC_SYNC_PATHS[@]}" >/dev/null 2>&1 || true
        rm -rf "$APP"
    fi
    if [[ -n "$PREBUILT_DIR" ]]; then rm -rf "$PREBUILT_DIR"; fi
}
trap rollback_release_mutations_on_exit EXIT

check_no_attribution_file() {
    local label="$1"
    local path="$2"
    if [[ -f "$NO_ATTRIBUTION_CHECKER" ]]; then
        /usr/bin/python3 "$NO_ATTRIBUTION_CHECKER" --label "$label" "$path"
    else
        /usr/bin/python3 - "$label" "$path" <<'PY'
import pathlib
import re
import sys

label, path = sys.argv[1], pathlib.Path(sys.argv[2])
text = path.read_text(encoding="utf-8")
patterns = [
    r"\b" + "chat" + r"\s*" + "gpt" + r"\b|\b" + "chat" + "gpt" + r"\b",
    r"\b" + "open" + "ai" + r"\b",
    r"\b" + "co" + "dex" + r"\b|\[" + "co" + "dex" + r"\]|" + "co" + "dex" + r"/",
    r"\b" + "ai" + r"[- ]" + "generated" + r"\b",
    r"\b" + "ai" + r"[- ]" + "assisted" + r"\b",
    r"\b" + "generated" + r"\s+" + "by" + r"\b",
    r"\b" + "generated" + r"\s+" + "with" + r"\b",
    r"\b" + "written" + r"\s+" + "by" + r"\b",
    r"\b" + "authored" + r"\s+" + "by" + r"\b",
    r"\b" + "created" + r"\s+" + "with" + r"\b",
    r"\b" + "powered" + r"\s+" + "by" + r"\b",
    r"^\s*" + "co" + r"-" + "authored" + r"-" + "by" + r"\s*:",
]
for pattern in patterns:
    if re.search(pattern, text, re.I | re.M):
        raise SystemExit(f"no-attribution preflight failed for {label}: {path}")
PY
    fi
}

check_no_attribution_text() {
    local label="$1"
    local text="$2"
    if [[ -f "$NO_ATTRIBUTION_CHECKER" ]]; then
        printf '%s\n' "$text" | /usr/bin/python3 "$NO_ATTRIBUTION_CHECKER" --label "$label"
    else
        /usr/bin/python3 - "$label" "$text" <<'PY'
import re
import sys

label, text = sys.argv[1], sys.argv[2]
patterns = [
    r"\b" + "chat" + r"\s*" + "gpt" + r"\b|\b" + "chat" + "gpt" + r"\b",
    r"\b" + "open" + "ai" + r"\b",
    r"\b" + "co" + "dex" + r"\b|\[" + "co" + "dex" + r"\]|" + "co" + "dex" + r"/",
    r"\b" + "ai" + r"[- ]" + "generated" + r"\b",
    r"\b" + "ai" + r"[- ]" + "assisted" + r"\b",
    r"\b" + "generated" + r"\s+" + "by" + r"\b",
    r"\b" + "generated" + r"\s+" + "with" + r"\b",
    r"\b" + "written" + r"\s+" + "by" + r"\b",
    r"\b" + "authored" + r"\s+" + "by" + r"\b",
    r"\b" + "created" + r"\s+" + "with" + r"\b",
    r"\b" + "powered" + r"\s+" + "by" + r"\b",
    r"^\s*" + "co" + r"-" + "authored" + r"-" + "by" + r"\s*:",
]
for pattern in patterns:
    if re.search(pattern, text, re.I | re.M):
        raise SystemExit(f"no-attribution preflight failed for {label}")
PY
    fi
}

is_release_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}

is_build_number() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

is_sha256() {
    [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

compute_target_version() {
    local current="$1"
    local bump="$2"
    local explicit_target="${3:-}"
    local major minor patch

    case "$bump" in
        explicit)
            is_release_version "$explicit_target" \
                || die "--version needs X.Y.Z without leading zeroes, got '$explicit_target'"
            printf '%s\n' "$explicit_target"
            ;;
        patch|minor|major)
            is_release_version "$current" \
                || die "current version must be X.Y.Z without leading zeroes, got '$current'"
            IFS=. read -r major minor patch <<<"$current"
            case "$bump" in
                patch) printf '%s.%s.%s\n' "$major" "$minor" "$((patch + 1))" ;;
                minor) printf '%s.%s.0\n' "$major" "$((minor + 1))" ;;
                major) printf '%s.0.0\n' "$((major + 1))" ;;
            esac
            ;;
        *)
            die "unknown version bump: $bump"
            ;;
    esac
}

increment_build_number() {
    local current_build="$1"
    is_build_number "$current_build" \
        || die "CFBundleVersion must be a non-negative integer without leading zeroes, got '$current_build'"
    printf '%s\n' "$((current_build + 1))"
}

validate_release_notes_file() {
    local notes_file="$1"
    local version="$2"
    local first_line=""

    [[ -f "$notes_file" ]] || die "release notes not found: $notes_file"
    IFS= read -r first_line <"$notes_file" || true
    [[ "$first_line" == "# Presspeech $version" ]] \
        || die "release notes must start with '# Presspeech $version': $notes_file"
    awk 'NR > 1 && /[^[:space:]]/ { found = 1 } END { exit !found }' "$notes_file" \
        || die "release notes have no content after the heading: $notes_file"
    check_no_attribution_file "release notes" "$notes_file"
    /usr/bin/python3 "$PROJECT_DIR/scripts/check-release-entry.py" \
        --platform macos --version "$version" --file "$notes_file" \
        || die "release notes lack a lead model-download privacy handoff: $notes_file"
}

rewrite_cask_file() {
    local cask_file="$1"
    local new_version="$2"
    local new_sha="$3"

    [[ -f "$cask_file" ]] || die "cask not found at $cask_file"
    is_release_version "$new_version" || die "invalid cask version: $new_version"
    is_sha256 "$new_sha" || die "invalid cask sha256: $new_sha"

    /usr/bin/python3 - "$cask_file" "$new_version" "$new_sha" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
new_version = sys.argv[2]
new_sha = sys.argv[3]
src = path.read_text()

src, version_count = re.subn(
    r'^(\s*version\s+")[^"]+("\s*)$',
    rf'\g<1>{new_version}\g<2>',
    src,
    count=0,
    flags=re.M,
)
src, sha_count = re.subn(
    r'^(\s*sha256\s+")[0-9a-f]{64}("\s*)$',
    rf'\g<1>{new_sha}\g<2>',
    src,
    count=0,
    flags=re.M,
)

if version_count != 1:
    raise SystemExit(f"expected exactly one cask version line, found {version_count}")
if sha_count != 1:
    raise SystemExit(f"expected exactly one cask sha256 line, found {sha_count}")

path.write_text(src)
PY
}

validate_main_check_runs() {
    local expected_sha="$1"
    local runs_file="$2"
    /usr/bin/python3 "$PROJECT_DIR/scripts/check-pages-deployment.py" \
        --expected-sha "$expected_sha" --runs-json "$runs_file"
}

# The release archive determines hashes, sizes, versioned links, and dates in
# the generated public surfaces, so these files necessarily change after the
# ordinary pre-build QA gate. Validate that final candidate before committing
# or publishing it; otherwise a bad generated link or metadata row can reach
# main and a GitHub release even though Pages later (correctly) refuses it.
# Callers use `validate_generated_release_surfaces || die`, which disables
# errexit inside the function; chain explicitly so any failing check fails it.
validate_generated_release_surfaces() {
    /usr/bin/python3 "$PROJECT_DIR/scripts/sync-docs.py" --check \
        && /usr/bin/python3 "$PROJECT_DIR/scripts/check-docs-links.py" \
        && /usr/bin/python3 "$PROJECT_DIR/scripts/check-docs-metadata.py" \
        && /usr/bin/python3 "$PROJECT_DIR/scripts/check-docs-accessibility.py" \
        && /usr/bin/python3 "$PROJECT_DIR/scripts/check-public-assets.py"
}

immutable_releases_enabled() {
    /usr/bin/python3 - "$1" <<'PY'
import json
import sys

try:
    enabled = json.loads(sys.argv[1]).get("enabled") is True
except (AttributeError, json.JSONDecodeError):
    enabled = False
raise SystemExit(0 if enabled else 1)
PY
}

# Parse the peeled commit for one annotated remote tag from `git ls-remote`.
# Refuse lightweight, missing, duplicate, or malformed results: releases are
# expected to use the annotated tag created by this script.
peeled_remote_tag_commit() {
    local refs="$1"
    local tag="$2"
    /usr/bin/python3 - "$refs" "$tag" <<'PY'
import re
import sys

refs, tag = sys.argv[1:]
expected = f"refs/tags/{tag}^{{}}"
commits = []
for line in refs.splitlines():
    fields = line.split()
    if len(fields) == 2 and fields[1] == expected:
        commits.append(fields[0])
if len(commits) != 1 or not re.fullmatch(r"[0-9a-f]{40}", commits[0]):
    raise SystemExit(f"expected one peeled commit for annotated tag {tag}")
print(commits[0])
PY
}

remote_tag_commit() {
    local remote="$1"
    local tag="$2"
    local refs
    refs="$(git -C "$PROJECT_DIR" ls-remote --tags "$remote" \
        "refs/tags/$tag" "refs/tags/$tag^{}")" \
        || die "could not read remote tag $tag"
    peeled_remote_tag_commit "$refs" "$tag"
}

# Validate the REST representation against the exact local artifacts. GitHub
# computes each asset digest at upload time; release immutability then locks
# those bytes and the associated tag before this function can succeed.
validate_published_macos_release() {
    local release_json="$1"
    local tag="$2"
    local zip_path="$3"
    local checksum_path="$4"
    /usr/bin/python3 - "$release_json" "$tag" "$zip_path" "$checksum_path" <<'PY'
import hashlib
import json
import pathlib
import sys

release = json.loads(sys.argv[1])
tag = sys.argv[2]
paths = [pathlib.Path(value) for value in sys.argv[3:]]

if release.get("tag_name") != tag:
    raise SystemExit("published release tag does not match")
if release.get("draft") is not False or release.get("prerelease") is not False:
    raise SystemExit("macOS release must be a published full release")
if release.get("immutable") is not True:
    raise SystemExit("published release is not immutable")
if not release.get("published_at"):
    raise SystemExit("published release has no publication timestamp")

expected = {}
for path in paths:
    data = path.read_bytes()
    expected[path.name] = {
        "size": len(data),
        "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
        "url": (
            "https://github.com/rcourtman/presspeech/releases/download/"
            f"{tag}/{path.name}"
        ),
    }

assets = release.get("assets")
if not isinstance(assets, list) or len(assets) != len(expected):
    raise SystemExit("published release does not contain the exact macOS asset set")
seen = set()
for asset in assets:
    if not isinstance(asset, dict):
        raise SystemExit("published release contains malformed asset metadata")
    name = asset.get("name")
    if name not in expected or name in seen:
        raise SystemExit("published release contains an unexpected or duplicate asset")
    seen.add(name)
    wanted = expected[name]
    if asset.get("state") != "uploaded":
        raise SystemExit(f"published asset is not uploaded: {name}")
    if asset.get("size") != wanted["size"]:
        raise SystemExit(f"published asset size does not match: {name}")
    if asset.get("digest") != wanted["digest"]:
        raise SystemExit(f"published asset digest does not match: {name}")
    if asset.get("browser_download_url") != wanted["url"]:
        raise SystemExit(f"published asset URL is not canonical: {name}")

zip_path, checksum_path = paths
zip_digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
expected_checksum = f"{zip_digest}  {zip_path.name}\n"
if checksum_path.read_text(encoding="ascii") != expected_checksum:
    raise SystemExit("checksum sidecar does not exactly name the release zip")
PY
}

# Only the canonical tap is a release destination. Check Git's effective URLs
# (including insteadOf/pushInsteadOf), every configured push URL, and mirror
# mode; a locally plausible fetch remote must not hide a different push target.
validate_cask_origin() {
    local url urls count direction mirror mirror_status
    # Some Git versions parse this boolean even during remote get-url. Check
    # it first and suppress raw configuration values in every refusal path.
    mirror_status=0
    mirror="$(git -C "$CASK_TAP" config --bool --get remote.origin.mirror 2>/dev/null)" || mirror_status=$?
    [[ "$mirror_status" -le 1 ]] || die "Homebrew tap origin has invalid mirror configuration"
    [[ "$mirror" != "true" ]] || die "Homebrew tap origin must not use mirror pushes"
    for direction in fetch push; do
        if [[ "$direction" == "push" ]]; then
            urls="$(git -C "$CASK_TAP" remote get-url --push --all origin 2>/dev/null)" \
                || die "cannot read Homebrew tap push remote"
        else
            urls="$(git -C "$CASK_TAP" remote get-url --all origin 2>/dev/null)" \
                || die "cannot read Homebrew tap fetch remote"
        fi
        count=0
        while IFS= read -r url; do
            count=$((count + 1))
            case "$url" in
                https://github.com/rcourtman/homebrew-presspeech|https://github.com/rcourtman/homebrew-presspeech.git|git@github.com:rcourtman/homebrew-presspeech|git@github.com:rcourtman/homebrew-presspeech.git|ssh://git@github.com/rcourtman/homebrew-presspeech|ssh://git@github.com/rcourtman/homebrew-presspeech.git) ;;
                *) die "Homebrew tap $direction remote is not the canonical rcourtman/homebrew-presspeech repository; inspect origin without discarding local work" ;;
            esac
        done <<<"$urls"
        [[ "$count" -eq 1 ]] || die "Homebrew tap must have exactly one $direction destination"
    done
}

# Kept separate from URL validation so real temporary Git remotes can exercise
# the state transitions without a GitHub connection or a transport override.
synchronize_cask_main() {
    local top state marker local_head remote_head
    top="$(git -C "$CASK_TAP" rev-parse --show-toplevel)" \
        || die "Homebrew tap is not a Git checkout"
    [[ "$top" == "$(cd "$CASK_TAP" && pwd -P)" ]] \
        || die "Homebrew tap path must name the checkout root"
    tap_branch="$(git -C "$CASK_TAP" symbolic-ref --quiet --short HEAD)" \
        || die "Homebrew tap must be on main, not detached HEAD"
    [[ "$tap_branch" == "main" ]] || die "Homebrew tap must be on main"
    state="$(git -C "$CASK_TAP" status --porcelain --untracked-files=all)" \
        || die "cannot inspect Homebrew tap worktree"
    [[ -z "$state" ]] \
        || die "Homebrew tap has local changes or untracked files; preserve and reconcile them before shipping or --cask-only recovery"
    for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
        [[ ! -e "$(git -C "$CASK_TAP" rev-parse --path-format=absolute --git-path "$marker")" ]] \
            || die "Homebrew tap has an unfinished Git operation; resolve it before shipping"
    done
    say "Synchronizing Homebrew tap main before publication"
    git -C "$CASK_TAP" fetch --no-tags origin refs/heads/main:refs/remotes/origin/main \
        || die "cannot fetch Homebrew tap main; no publication should proceed"
    local_head="$(git -C "$CASK_TAP" rev-parse HEAD)"
    remote_head="$(git -C "$CASK_TAP" rev-parse --verify refs/remotes/origin/main)" \
        || die "Homebrew tap origin/main is missing"
    if [[ "$local_head" != "$remote_head" ]]; then
        if git -C "$CASK_TAP" merge-base --is-ancestor "$local_head" "$remote_head"; then
            git -C "$CASK_TAP" merge --ff-only --no-edit "$remote_head" \
                || die "cannot fast-forward Homebrew tap; local work was not reset"
        else
            die "Homebrew tap main is ahead of or diverged from origin/main; inspect and reconcile local commits before shipping or --cask-only recovery (no commits were discarded or pushed)"
        fi
    fi
    [[ "$(git -C "$CASK_TAP" rev-parse HEAD)" == "$remote_head" && \
       -z "$(git -C "$CASK_TAP" status --porcelain --untracked-files=all)" ]] \
        || die "Homebrew tap changed during synchronization"
}

# Shared by the full release flow and --cask-only. Runs before expensive
# signing/notarization and before any GitHub release publication.
cask_preflight() {
    command -v brew >/dev/null || die "'brew' CLI not installed (needed to verify the published Cask)"
    validate_cask_origin
    synchronize_cask_main
    [[ -f "$CASK_FILE" && ! -L "$CASK_FILE" ]] \
        || die "Homebrew cask must be a regular file in the synchronized tap"
    git -C "$CASK_TAP" ls-files --error-unmatch Casks/presspeech.rb >/dev/null \
        || die "Homebrew cask must be tracked in the synchronized tap"
}

# Cask update + verification against an already-published GitHub release.
# Used by the tail of the full release flow and by --cask-only resume.
# Requires cask_preflight to have set $tap_branch.
run_cask_stage() {
    local version="$1"
    local zip_sha="$2"
    local resume_hint="fix the issue, then resume with: ./ship-swift.sh --cask-only $version"

    say "Updating Homebrew Cask at $CASK_FILE"
    rewrite_cask_file "$CASK_FILE" "$version" "$zip_sha"
    grep -q "version \"$version\"" "$CASK_FILE" || die "cask rewrite failed (version) -- $resume_hint"
    grep -q "sha256 \"$zip_sha\""  "$CASK_FILE" || die "cask rewrite failed (sha256) -- $resume_hint"

    git -C "$CASK_TAP" add Casks/presspeech.rb
    local cask_commit_message="presspeech $version"
    check_no_attribution_text "cask commit message" "$cask_commit_message"
    if git -C "$CASK_TAP" diff --cached --quiet; then
        # Resume case: a previous run already committed this rewrite.
        say "Cask file already at v$version; nothing new to commit"
    else
        git -C "$CASK_TAP" commit -m "$cask_commit_message" \
            || die "tap commit failed -- $resume_hint"
    fi
    git -C "$CASK_TAP" push origin "$tap_branch" \
        || die "tap push failed -- $resume_hint"

    say "Verifying published Homebrew Cask"
    local remote_tap_head local_tap_head
    remote_tap_head="$(git -C "$CASK_TAP" ls-remote origin "refs/heads/$tap_branch" | awk '{print $1}')"
    local_tap_head="$(git -C "$CASK_TAP" rev-parse HEAD)"
    [[ "$remote_tap_head" == "$local_tap_head" ]] \
        || die "tap push did not publish HEAD ($local_tap_head) -- $resume_hint"

    brew tap rcourtman/presspeech >/dev/null || die "brew tap rcourtman/presspeech failed -- $resume_hint"
    brew update >/dev/null || die "brew update failed after Cask push -- $resume_hint"

    local published_version
    published_version="$(brew info --cask "$CASK_TOKEN" 2>/dev/null | awk 'NR == 1 { print $NF; exit }')"
    [[ "$published_version" == "$version" ]] \
        || die "Homebrew sees $CASK_TOKEN as '$published_version', expected '$version' -- $resume_hint"

    brew fetch --cask --force "$CASK_TOKEN" \
        || die "brew fetch failed for $CASK_TOKEN v$version -- $resume_hint"
    say "Homebrew Cask OK ($CASK_TOKEN v$version)"
}

assert_self_test_equals() {
    local actual="$1"
    local expected="$2"
    local message="$3"
    [[ "$actual" == "$expected" ]] || die "$message: got '$actual', expected '$expected'"
}

assert_self_test_fails() {
    local message="$1"
    shift
    if ( "$@" ) >/dev/null 2>&1; then
        die "$message"
    fi
}

run_release_script_self_test() {
    say "Release script self-test"

    check_no_attribution_text "self-test clean release message" "Release v9.8.7"

    local banned_sample
    banned_sample="$(printf '%s%s %s %s%s' "Gen" "erated" "by" "Chat" "GPT")"
    if check_no_attribution_text "self-test banned release message" "$banned_sample" >/dev/null 2>&1; then
        die "no-attribution checker accepted banned release text"
    fi

    local tmpdir
    tmpdir="$(mktemp -d)"
    local notes_file="$tmpdir/notes.md"
    printf '%s\n\n%s\n' "# Presspeech 9.8.7" \
        'Before opening 9.8.7, decide whether to launch for a missing model download. Read https://rcourtman.github.io/presspeech/install.html#model-download-privacy first.' >"$notes_file"
    validate_release_notes_file "$notes_file" "9.8.7"
    assert_self_test_fails "accepted a release-note heading for another version" \
        validate_release_notes_file "$notes_file" "9.8.8"
    printf '%s\n' "# Presspeech 9.8.7" >"$notes_file"
    assert_self_test_fails "accepted empty release notes" \
        validate_release_notes_file "$notes_file" "9.8.7"

    assert_self_test_equals "$(compute_target_version "1.2.3" patch)" "1.2.4" \
        "patch version bump failed"
    assert_self_test_equals "$(compute_target_version "1.2.3" minor)" "1.3.0" \
        "minor version bump failed"
    assert_self_test_equals "$(compute_target_version "1.2.3" major)" "2.0.0" \
        "major version bump failed"
    assert_self_test_equals "$(compute_target_version "1.2.3" explicit "4.5.6")" "4.5.6" \
        "explicit version selection failed"
    assert_self_test_equals "$(increment_build_number "42")" "43" \
        "build number increment failed"
    assert_self_test_fails "accepted malformed current version" \
        compute_target_version "1.02.3" patch
    assert_self_test_fails "accepted malformed explicit version" \
        compute_target_version "1.2.3" explicit "1.2"
    assert_self_test_fails "accepted malformed build number" \
        increment_build_number "04"

    local sync_line validation_line commit_line
    sync_line="$(grep -n 'scripts/sync-docs.py.*--release-zip' "$PROJECT_DIR/ship-swift.sh" | tail -1 | cut -d: -f1)"
    validation_line="$(grep -n '^validate_generated_release_surfaces ' "$PROJECT_DIR/ship-swift.sh" | tail -1 | cut -d: -f1)"
    commit_line="$(grep -n '^git -C "\$PROJECT_DIR" commit -m "\$release_commit_message"' "$PROJECT_DIR/ship-swift.sh" | tail -1 | cut -d: -f1)"
    [[ -n "$sync_line" && -n "$validation_line" && -n "$commit_line" &&
       "$sync_line" -lt "$validation_line" && "$validation_line" -lt "$commit_line" ]] \
        || die "generated release surfaces must be validated after sync and before commit"

    local approved_sha workflow_runs_file
    approved_sha="$(printf 'e%.0s' {1..40})"
    workflow_runs_file="$tmpdir/check-runs.json"
    /usr/bin/python3 - "$workflow_runs_file" "$approved_sha" <<'PY'
import json
import pathlib
import sys

path, sha = pathlib.Path(sys.argv[1]), sys.argv[2]
run = {
    "id": 100,
    "head_sha": sha,
    "head_branch": "main",
    "event": "push",
    "path": ".github/workflows/check.yml",
    "status": "completed",
    "conclusion": "success",
    "repository": {"full_name": "rcourtman/presspeech"},
    "head_repository": {"full_name": "rcourtman/presspeech"},
}
path.write_text(json.dumps({"total_count": 1, "workflow_runs": [run]}))
PY
    validate_main_check_runs "$approved_sha" "$workflow_runs_file" >/dev/null
    /usr/bin/python3 - "$workflow_runs_file" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
payload = json.loads(path.read_text())
payload["workflow_runs"][0]["path"] = ".github/workflows/unrelated.yml"
path.write_text(json.dumps(payload))
PY
    assert_self_test_fails "accepted a successful unrelated check workflow" \
        validate_main_check_runs "$approved_sha" "$workflow_runs_file"
    grep -Fq -- '--hostname github.com --method GET' "$PROJECT_DIR/ship-swift.sh" \
        || die "release CI query is not pinned to github.com"
    grep -Fq 'actions/workflows/check.yml/runs?branch=main&event=push&head_sha=$head_sha&per_page=100' \
        "$PROJECT_DIR/ship-swift.sh" \
        || die "release CI query is not scoped to the exact main push workflow"
    local generic_ci_path
    generic_ci_path='commits/$head_sha/'"check-runs"
    if grep -Fq "$generic_ci_path" "$PROJECT_DIR/ship-swift.sh"; then
        die "release CI query still accepts generic commit checks"
    fi

    immutable_releases_enabled '{"enabled": true, "enforced_by_owner": false}'
    assert_self_test_fails "accepted disabled immutable releases" \
        immutable_releases_enabled '{"enabled": false}'
    assert_self_test_fails "accepted malformed immutable-release state" \
        immutable_releases_enabled 'not-json'

    local tag_sha
    tag_sha="$(printf 'c%.0s' {1..40})"
    assert_self_test_equals \
        "$(peeled_remote_tag_commit "$(printf '%s\trefs/tags/v9.8.7\n%s\trefs/tags/v9.8.7^{}\n' "$(printf 'd%.0s' {1..40})" "$tag_sha")" "v9.8.7")" \
        "$tag_sha" "annotated remote tag parsing failed"
    assert_self_test_fails "accepted a lightweight release tag" \
        peeled_remote_tag_commit "$(printf '%s\trefs/tags/v9.8.7\n' "$tag_sha")" "v9.8.7"

    local release_zip release_checksum release_zip_sha release_checksum_sha bad_release_sha
    release_zip="$tmpdir/Presspeech.zip"
    release_checksum="$release_zip.sha256"
    printf 'signed app bytes\n' >"$release_zip"
    release_zip_sha="$(shasum -a 256 "$release_zip" | awk '{print $1}')"
    printf '%s  Presspeech.zip\n' "$release_zip_sha" >"$release_checksum"
    release_checksum_sha="$(shasum -a 256 "$release_checksum" | awk '{print $1}')"
    bad_release_sha="$(printf 'a%.0s' {1..64})"
    local release_json
    release_json="$(/usr/bin/python3 - "$release_zip" "$release_checksum" "$release_zip_sha" "$release_checksum_sha" <<'PY'
import json
import pathlib
import sys

zip_path, checksum_path = map(pathlib.Path, sys.argv[1:3])
zip_sha, checksum_sha = sys.argv[3:]
tag = "v9.8.7"
base = f"https://github.com/rcourtman/presspeech/releases/download/{tag}/"
print(json.dumps({
    "tag_name": tag,
    "draft": False,
    "prerelease": False,
    "immutable": True,
    "published_at": "2026-09-01T12:00:00Z",
    "assets": [
        {"name": zip_path.name, "state": "uploaded", "size": zip_path.stat().st_size,
         "digest": f"sha256:{zip_sha}", "browser_download_url": base + zip_path.name},
        {"name": checksum_path.name, "state": "uploaded", "size": checksum_path.stat().st_size,
         "digest": f"sha256:{checksum_sha}", "browser_download_url": base + checksum_path.name},
    ],
}))
PY
)"
    validate_published_macos_release \
        "$release_json" "v9.8.7" "$release_zip" "$release_checksum"
    assert_self_test_fails "accepted a mutable published release" \
        validate_published_macos_release \
        "${release_json/\"immutable\": true/\"immutable\": false}" \
        "v9.8.7" "$release_zip" "$release_checksum"
    assert_self_test_fails "accepted a changed published digest" \
        validate_published_macos_release \
        "${release_json/sha256:$release_zip_sha/sha256:$bad_release_sha}" \
        "v9.8.7" "$release_zip" "$release_checksum"

    local cask_file
    cask_file="$tmpdir/presspeech.rb"
    local old_sha new_sha
    old_sha="$(printf 'a%.0s' {1..64})"
    new_sha="$(printf 'b%.0s' {1..64})"
    cat >"$cask_file" <<EOF
cask "presspeech" do
  version "1.2.3"
  sha256 "$old_sha"
end
EOF
    rewrite_cask_file "$cask_file" "4.5.6" "$new_sha"
    grep -qx '  version "4.5.6"' "$cask_file" \
        || die "self-test cask rewrite missed version"
    grep -qx "  sha256 \"$new_sha\"" "$cask_file" \
        || die "self-test cask rewrite missed sha256"

    cat >"$cask_file" <<EOF
cask "presspeech" do
  version "1.2.3"
  version "1.2.4"
  sha256 "$old_sha"
end
EOF
    assert_self_test_fails "accepted duplicate cask version lines" \
        rewrite_cask_file "$cask_file" "4.5.6" "$new_sha"
    assert_self_test_fails "accepted malformed cask sha256" \
        rewrite_cask_file "$cask_file" "4.5.6" "not-a-sha"

    /usr/bin/python3 "$PROJECT_DIR/scripts/test-cask-preflight.py"
    /usr/bin/python3 "$PROJECT_DIR/scripts/test-macos-build-artifact.py"
    rm -rf "$tmpdir"
    say "Release script self-test passed"
}

if [[ "$SELF_TEST" -eq 1 ]]; then
    run_release_script_self_test
    exit 0
fi

# ---- 0.5 Cask-only resume ---------------------------------------------------
# Recovers a half-released state: the GitHub release published but the
# Cask stage failed. Verifies the immutable release, both attested assets, and
# their checksum, then re-runs only the Cask stage.
if [[ "$CASK_ONLY" -eq 1 ]]; then
    is_release_version "$CASK_ONLY_VERSION" \
        || die "--cask-only needs X.Y.Z without leading zeroes, got '$CASK_ONLY_VERSION'"
    command -v gh >/dev/null || die "'gh' CLI not installed (brew install gh)"
    gh auth status >/dev/null 2>&1 || die "'gh' is not authenticated (gh auth login)"
    gh release verify --help >/dev/null 2>&1 \
        || die "'gh' is too old for immutable release verification — upgrade GitHub CLI"
    gh release verify-asset --help >/dev/null 2>&1 \
        || die "'gh' is too old for immutable asset verification — upgrade GitHub CLI"

    say "Requiring immutable GitHub releases"
    immutable_json="$(gh api \
        -H "X-GitHub-Api-Version: 2026-03-10" \
        repos/rcourtman/presspeech/immutable-releases 2>/dev/null)" \
        || die "GitHub release immutability is not enabled (or cannot be read) — enable it in repository Settings before shipping"
    immutable_releases_enabled "$immutable_json" \
        || die "GitHub release immutability is disabled — enable it in repository Settings before shipping"
    cask_preflight

    say "Validating published release v$CASK_ONLY_VERSION"
    release_assets="$(gh release view "v$CASK_ONLY_VERSION" --repo rcourtman/presspeech \
        --json assets --jq '.assets[].name')" \
        || die "release v$CASK_ONLY_VERSION not found on GitHub -- --cask-only resumes an already-published release"
    expected_release_assets="$(printf '%s\n' Presspeech.zip Presspeech.zip.sha256)"
    [[ "$(sort <<<"$release_assets")" == "$expected_release_assets" ]] \
        || die "release v$CASK_ONLY_VERSION does not have the exact zip + checksum asset pair"

    say "Downloading and verifying published release assets"
    cask_only_tmp="$(mktemp -d)"
    gh release download "v$CASK_ONLY_VERSION" --repo rcourtman/presspeech \
        --pattern Presspeech.zip --pattern Presspeech.zip.sha256 \
        --dir "$cask_only_tmp" \
        || die "could not download release assets for v$CASK_ONLY_VERSION"
    ( cd "$cask_only_tmp" && shasum -a 256 -c Presspeech.zip.sha256 ) \
        || die "published checksum does not match Presspeech.zip"
    release_json="$(gh api \
        -H "X-GitHub-Api-Version: 2026-03-10" \
        "repos/rcourtman/presspeech/releases/tags/v$CASK_ONLY_VERSION")" \
        || die "could not read published release v$CASK_ONLY_VERSION"
    validate_published_macos_release \
        "$release_json" "v$CASK_ONLY_VERSION" \
        "$cask_only_tmp/Presspeech.zip" "$cask_only_tmp/Presspeech.zip.sha256" \
        || die "published release is mutable or does not match its exact assets"
    gh release verify "v$CASK_ONLY_VERSION" --repo rcourtman/presspeech \
        || die "GitHub could not verify the immutable release attestation"
    gh release verify-asset "v$CASK_ONLY_VERSION" \
        "$cask_only_tmp/Presspeech.zip" --repo rcourtman/presspeech \
        || die "GitHub could not verify Presspeech.zip against the release attestation"
    gh release verify-asset "v$CASK_ONLY_VERSION" \
        "$cask_only_tmp/Presspeech.zip.sha256" --repo rcourtman/presspeech \
        || die "GitHub could not verify the checksum against the release attestation"
    cask_only_sha="$(shasum -a 256 "$cask_only_tmp/Presspeech.zip" | awk '{print $1}')"
    rm -rf "$cask_only_tmp"

    run_cask_stage "$CASK_ONLY_VERSION" "$cask_only_sha"
    say "Cask resume complete for v$CASK_ONLY_VERSION"
    echo
    echo "  Cask:     brew update && brew upgrade --cask $CASK_TOKEN"
    echo
    exit 0
fi

# ---- 1. Pre-flight --------------------------------------------------------
say "Pre-flight checks"

command -v swift >/dev/null || die "swift not on PATH — install Xcode command line tools"
command -v plutil >/dev/null || die "plutil missing (macOS only)"

current_branch="$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD)"
[[ "$current_branch" == "main" ]] || die "not on main (currently '$current_branch')"

git -C "$PROJECT_DIR" update-index --refresh >/dev/null 2>&1 || true
if ! git -C "$PROJECT_DIR" diff-index --quiet HEAD --; then
    die "working tree has uncommitted changes — commit or stash before shipping"
fi

# The release `git add` below is directory-level (README.md, docs/), so
# refuse untracked strays there that would get swept into the commit.
untracked_synced="$(git -C "$PROJECT_DIR" ls-files --others --exclude-standard -- "${DOC_SYNC_PATHS[@]}")"
[[ -z "$untracked_synced" ]] \
    || die "untracked files under synced-docs paths would be committed by the release: $untracked_synced"

head_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

if [[ "$DRY_RUN" -eq 0 ]]; then
    command -v gh >/dev/null || die "'gh' CLI not installed (brew install gh)"
    gh auth status >/dev/null 2>&1 || die "'gh' is not authenticated (gh auth login)"
    gh release verify --help >/dev/null 2>&1 \
        || die "'gh' is too old for immutable release verification — upgrade GitHub CLI"
    gh release verify-asset --help >/dev/null 2>&1 \
        || die "'gh' is too old for immutable asset verification — upgrade GitHub CLI"

    say "Requiring immutable GitHub releases"
    immutable_json="$(gh api \
        -H "X-GitHub-Api-Version: 2026-03-10" \
        repos/rcourtman/presspeech/immutable-releases 2>/dev/null)" \
        || die "GitHub release immutability is not enabled (or cannot be read) — enable it in repository Settings before shipping"
    immutable_releases_enabled "$immutable_json" \
        || die "GitHub release immutability is disabled — enable it in repository Settings before shipping"

    say "Fetching origin to verify branch + tag state"
    git -C "$PROJECT_DIR" fetch origin || die "git fetch origin failed"
    remote_main="$(git -C "$PROJECT_DIR" rev-parse origin/main)"
    if [[ "$head_sha" != "$remote_main" ]]; then
        die "local main ($head_sha) != origin/main ($remote_main) -- push (or pull/rebase) so they match before shipping"
    fi
fi

if [[ "$NO_CASK" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
    cask_preflight
fi

# ---- 2. Compute target version --------------------------------------------
current_version="$(plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")"
current_build="$(plutil -extract CFBundleVersion raw "$INFO_PLIST")"
[[ -n "$current_version" ]] || die "could not read CFBundleShortVersionString from $INFO_PLIST"
[[ -n "$current_build"   ]] || die "could not read CFBundleVersion from $INFO_PLIST"

new_version="$(compute_target_version "$current_version" "$BUMP" "$TARGET")"
new_build="$(increment_build_number "$current_build")"

say "Version: $current_version (build $current_build) -> $new_version (build $new_build)"

NOTES_FILE="$SWIFT_DIR/release-notes/v$new_version.md"
# Every GitHub release is a standalone download entry point. Reject a missing
# or privacy-silent hand-written notice before QA, signing, or notarisation.
validate_release_notes_file "$NOTES_FILE" "$new_version"

if git -C "$PROJECT_DIR" rev-parse -q --verify "refs/tags/v$new_version" >/dev/null; then
    die "tag v$new_version already exists locally -- pick a different version (or delete the stale local tag first)"
fi
if [[ "$DRY_RUN" -eq 0 ]]; then
    remote_tag_ref="$(git -C "$PROJECT_DIR" ls-remote --tags origin "refs/tags/v$new_version")" \
        || die "git ls-remote failed while checking origin for tag v$new_version"
    [[ -z "$remote_tag_ref" ]] \
        || die "tag v$new_version already exists on origin -- pick a different version"
fi

# ---- 2.5 QA gates -----------------------------------------------------------
# Cheap-to-medium checks before the expensive notarisation round-trip:
# CI must be green for HEAD, the debug self-test suite must pass (same
# invocation as .github/workflows/check.yml), and the packaging contract
# must hold (scripts/smoke-packaged-app.sh builds + checks its own
# throwaway debug bundle, so it needs no input from this script).
if [[ "$SKIP_QA" -eq 1 ]]; then
    warn "Skipping QA gates (--skip-qa): CI status, self-test suite, packaged smoke test"
else
    if [[ "$DRY_RUN" -eq 0 ]]; then
        say "Checking the main push workflow for HEAD ($head_sha)"
        ci_runs_file="$(mktemp)"
        if ! gh api --hostname github.com --method GET \
            "repos/rcourtman/presspeech/actions/workflows/check.yml/runs?branch=main&event=push&head_sha=$head_sha&per_page=100" \
            >"$ci_runs_file"; then
            rm -f "$ci_runs_file"
            die "could not query the check workflow for $head_sha"
        fi
        if ! validate_main_check_runs "$head_sha" "$ci_runs_file"; then
            rm -f "$ci_runs_file"
            die "the latest main push check workflow is not green for HEAD ($head_sha) -- wait for CI or fix it before shipping, or --skip-qa in an emergency"
        fi
        rm -f "$ci_runs_file"
        say "Main push check workflow is green for HEAD"
    fi

    if [[ -n "$BUILD_RUN" ]]; then
        say "Downloading approved hosted Mac build $BUILD_RUN"
        PREBUILT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/presspeech-release-build.XXXXXX")"
        gh api --hostname github.com --method GET \
            "repos/rcourtman/presspeech/actions/runs/$BUILD_RUN" >"$PREBUILT_DIR/run.json"
        gh run download "$BUILD_RUN" --repo rcourtman/presspeech \
            --name macos-release-build --dir "$PREBUILT_DIR/payload"
        /usr/bin/python3 "$PROJECT_DIR/scripts/macos-build-artifact.py" verify \
            --root "$PROJECT_DIR" --directory "$PREBUILT_DIR/payload" \
            --run-json "$PREBUILT_DIR/run.json" --sha "$head_sha" \
            --version "$new_version" --build "$new_build" >/dev/null \
            || die "hosted build provenance verification failed"
        say "Hosted self-tests, packaged smoke and release build verified for approved source"
    else
    say "Running debug self-test suite (same as CI)"
    ( cd "$SWIFT_DIR" && invoke_swift run -c debug Presspeech --self-test all ) \
        || die "swift self-test suite failed -- fix before shipping, or --skip-qa in an emergency"

    say "Running packaged-app smoke test"
    "$PROJECT_DIR/scripts/smoke-packaged-app.sh" \
        || die "packaged-app smoke test failed -- fix before shipping, or --skip-qa in an emergency"
    fi
fi

# ---- 3. Build release-optimised binary ------------------------------------
if [[ -n "$BUILD_RUN" ]]; then
    BIN="$PREBUILT_DIR/payload/Presspeech"
else
say "Building (release)"
( cd "$SWIFT_DIR" && invoke_swift build -c release 2>&1 | tail -5 ) \
    || die "swift build failed"

BIN="$SWIFT_DIR/.build/release/Presspeech"
fi
[[ -f "$BIN" ]] || die "release build produced no $BIN"

# ---- 4. Bump Info.plist (before wrapping, so the .app carries new version)
say "Updating Info.plist version + build numbers"
ROLLBACK_RELEASE_MUTATIONS=1
plutil -replace CFBundleShortVersionString -string "$new_version" "$INFO_PLIST"
plutil -replace CFBundleVersion            -string "$new_build"  "$INFO_PLIST"
plutil -lint "$INFO_PLIST" >/dev/null || {
    git -C "$PROJECT_DIR" checkout -- "$INFO_PLIST"
    die "Info.plist invalid after rewrite (reverted)"
}

# ---- 5. Wrap binary in a fresh .app ---------------------------------------
say "Wrapping in $APP"
rm -rf "$APP" "$ZIP_OUT" "$ZIP_CHECKSUM" "$SWIFT_DIR/dist"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Presspeech"
if [[ -n "$BUILD_RUN" ]]; then
    cp "$PREBUILT_DIR/run.json" "$SWIFT_DIR/dist/hosted-build-run.json"
    cp "$PREBUILT_DIR/payload/build-manifest.json" "$SWIFT_DIR/dist/hosted-build-manifest.json"
fi
cp "$INFO_PLIST" "$APP/Contents/Info.plist"
cp "$SWIFT_DIR/Resources/presspeech-menubar.png"    "$APP/Contents/Resources/"
cp "$SWIFT_DIR/Resources/presspeech-menubar@2x.png" "$APP/Contents/Resources/"
# Hard requirement: scripts/smoke-packaged-app.sh fails CI on a missing
# icon, so the release packaging must hold the same contract.
[[ -f "$PROJECT_DIR/icon/Presspeech.icns" ]] \
    || die "icon/Presspeech.icns missing -- the packaged app must ship with an icon"
cp "$PROJECT_DIR/icon/Presspeech.icns" "$APP/Contents/Resources/Presspeech.icns"

# ---- 6. Codesign ----------------------------------------------------------
CODESIGN_IDENTITY="${PRESSPEECH_CODESIGN_IDENTITY:-}"
if [[ -n "$CODESIGN_IDENTITY" ]]; then
    CERT="$CODESIGN_IDENTITY"
else
    CERT="$(security find-identity -v -p codesigning 2>/dev/null \
            | awk '/Developer ID Application:/ { print $2; exit }')"
fi
[[ -n "$CERT" ]] || die "No Developer ID Application cert in keychain"

say "Signing bundle (cert $CERT)"
codesign --force --deep --sign "$CERT" \
    --options runtime \
    --entitlements "$ENTITLEMENTS" \
    --timestamp "$APP"
codesign --verify --deep --strict "$APP" >/dev/null
say "Signature OK ($(codesign --display --verbose=2 "$APP" 2>&1 | awk -F= '/^Authority/ {print $2; exit}'))"

# ---- 6.5 Entitlement assertion --------------------------------------------
say "Asserting required entitlements are present"
EMBEDDED_ENTITLEMENTS="$(codesign -d --entitlements - "$APP" 2>&1)"
REQUIRED_ENTITLEMENTS=(
    # The two microphone keys (Tahoe Hardened Runtime + sandbox
    # legacy). Executable-memory and library-validation exceptions are
    # intentionally absent from this native application.
    "com.apple.security.device.audio-input"
    "com.apple.security.device.microphone"
)
for key in "${REQUIRED_ENTITLEMENTS[@]}"; do
    if ! grep -q "$key" <<<"$EMBEDDED_ENTITLEMENTS"; then
        printf '%s\n' "$EMBEDDED_ENTITLEMENTS" >&2
        die "missing required entitlement: $key"
    fi
done
say "All required entitlements present"

# ---- 7. Notarise ----------------------------------------------------------
if [[ "$DRY_RUN" -eq 0 ]]; then
    if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        say "Notarising (typically 1-3 minutes)"
        NOTARIZE_ZIP="$(mktemp -d)/presspeech-notarize.zip"
        /usr/bin/ditto -c -k --keepParent "$APP" "$NOTARIZE_ZIP"
        xcrun notarytool submit "$NOTARIZE_ZIP" \
            --keychain-profile "$NOTARY_PROFILE" --wait
        rm -f "$NOTARIZE_ZIP"
        say "Stapling notarisation ticket"
        xcrun stapler staple "$APP"
        xcrun stapler validate "$APP"
        spctl --assess --type execute --verbose=2 "$APP"
    else
        die "no notary credentials -- run xcrun notarytool store-credentials presspeech-notary first"
    fi
else
    warn "Dry run: skipping notarisation"
fi

# ---- 8. Zip ---------------------------------------------------------------
say "Packaging Presspeech.zip"
/usr/bin/ditto -c -k --keepParent "$APP" "$ZIP_OUT"
ZIP_SHA="$(shasum -a 256 "$ZIP_OUT" | awk '{print $1}')"
printf '%s  %s\n' "$ZIP_SHA" "$(basename "$ZIP_OUT")" >"$ZIP_CHECKSUM"
ZIP_SIZE="$(du -h "$ZIP_OUT" | cut -f1)"
say "Built $ZIP_OUT ($ZIP_SIZE, sha256 $ZIP_SHA)"
say "Wrote $ZIP_CHECKSUM"

say "Syncing release docs metadata"
/usr/bin/python3 "$PROJECT_DIR/scripts/sync-docs.py" --release-zip "$ZIP_OUT" \
    || die "docs metadata sync failed"

say "Validating generated release surfaces"
validate_generated_release_surfaces \
    || die "generated release surfaces failed validation"

# Tidy up the unzipped .app so Spotlight / Launch Services don't
# accidentally favour it over /Applications/Presspeech.app.
rm -rf "$APP"

if [[ "$DRY_RUN" -eq 1 ]]; then
    say "Dry run -- stopping before git/tag/release/cask. Reverting Info.plist and synced docs."
    git -C "$PROJECT_DIR" checkout -- "$INFO_PLIST" "${DOC_SYNC_PATHS[@]}"
    say "Done (dry run)."
    exit 0
fi

if [[ "$QUALIFY" -eq 1 ]]; then
    qualified_diff="$(git -C "$PROJECT_DIR" diff --binary HEAD | shasum -a 256)"
    # Preserve any edits made while the operator tests the archive.
    ROLLBACK_RELEASE_MUTATIONS=0
    say "Test the notarised archive at $ZIP_OUT (SHA-256 $ZIP_SHA)."
    printf 'After the packaged checks pass, enter the archive SHA-256 to publish: '
    IFS= read -r confirmed_sha || die "qualification did not complete"
    [[ "$confirmed_sha" == "$ZIP_SHA" ]] || die "qualification digest does not match"
    (cd "$SWIFT_DIR/dist" && shasum -a 256 -c Presspeech.zip.sha256) \
        || die "qualified archive changed"
    [[ "$(shasum -a 256 "$ZIP_OUT" | awk '{print $1}')" == "$ZIP_SHA" ]] \
        || die "qualified archive no longer matches its original digest"
    [[ "$(git -C "$PROJECT_DIR" rev-parse HEAD)" == "$head_sha" ]] \
        || die "source changed during qualification"
    if [[ "$(git -C "$PROJECT_DIR" diff --binary HEAD | shasum -a 256)" != "$qualified_diff" ||
          -n "$(git -C "$PROJECT_DIR" ls-files --others --exclude-standard -- "${DOC_SYNC_PATHS[@]}")" ]]; then
        die "release inputs changed during qualification"
    fi
    validate_generated_release_surfaces || die "release surfaces changed during qualification"
fi

# ---- 9. Commit, tag, push -------------------------------------------------
say "Committing version bump"
release_commit_message="Release v$new_version"
release_title="v$new_version"
check_no_attribution_text "release commit message" "$release_commit_message"
check_no_attribution_text "release title" "$release_title"

# Recheck immediately before the first public mutation; a missing or replaced
# note must not silently fall back to a commit list.
validate_release_notes_file "$NOTES_FILE" "$new_version"

git -C "$PROJECT_DIR" add "$INFO_PLIST" "${DOC_SYNC_PATHS[@]}"
git -C "$PROJECT_DIR" commit -m "$release_commit_message"
ROLLBACK_RELEASE_MUTATIONS=0
release_commit_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
# Annotated, not lightweight: `git push --follow-tags` only pushes
# annotated tags, and we push the tag ref explicitly anyway so the
# remote tag exists before `gh release create` references it.
git -C "$PROJECT_DIR" tag -a "v$new_version" -m "$release_commit_message"

say "Atomically pushing main + tag"
git -C "$PROJECT_DIR" push --atomic origin main "refs/tags/v$new_version" \
    || die "atomic main + tag push failed; neither ref should have moved"
published_tag_sha="$(remote_tag_commit origin "v$new_version")"
[[ "$published_tag_sha" == "$release_commit_sha" ]] \
    || die "remote tag v$new_version points to $published_tag_sha, expected $release_commit_sha"

# ---- 10. GitHub release ---------------------------------------------------
say "Creating GitHub release v$new_version"

# At this point main and the tag are already on origin. GitHub CLI stages both
# assets in a private draft and publishes only after the uploads complete. A
# failed command can therefore leave a resumable draft that must be inspected,
# rather than replaced, before any manual recovery.
release_failure_msg="gh release create failed -- commit and tag v$new_version ARE pushed to origin. The CLI stages assets in a private draft before publication, so inspect that draft before retrying; do not replace any existing asset. Publish only the exact $ZIP_OUT and $ZIP_CHECKSUM bytes, verify the immutable release, then finish with ./ship-swift.sh --cask-only $new_version"

say "Using hand-written release notes from $NOTES_FILE"
gh release create "v$new_version" "$ZIP_OUT" "$ZIP_CHECKSUM" \
    --repo rcourtman/presspeech \
    --verify-tag \
    --title "$release_title" \
    --notes-file "$NOTES_FILE" \
    || die "$release_failure_msg"

say "Verifying immutable GitHub release and exact assets"
release_json="$(gh api \
    -H "X-GitHub-Api-Version: 2026-03-10" \
    "repos/rcourtman/presspeech/releases/tags/v$new_version")" \
    || die "could not read published release v$new_version"
validate_published_macos_release \
    "$release_json" "v$new_version" "$ZIP_OUT" "$ZIP_CHECKSUM" \
    || die "published release metadata does not match the local notarised artifacts"
published_tag_sha="$(remote_tag_commit origin "v$new_version")"
[[ "$published_tag_sha" == "$release_commit_sha" ]] \
    || die "immutable release tag moved to $published_tag_sha, expected $release_commit_sha"
gh release verify "v$new_version" --repo rcourtman/presspeech \
    || die "GitHub could not verify the immutable release attestation"
gh release verify-asset "v$new_version" "$ZIP_OUT" --repo rcourtman/presspeech \
    || die "GitHub could not verify Presspeech.zip against the release attestation"
gh release verify-asset "v$new_version" "$ZIP_CHECKSUM" --repo rcourtman/presspeech \
    || die "GitHub could not verify the checksum against the release attestation"

# ---- 11. Homebrew Cask bump -----------------------------------------------
if [[ "$NO_CASK" -eq 1 ]]; then
    say "Skipping Cask bump (--no-cask)"
else
    run_cask_stage "$new_version" "$ZIP_SHA"
fi

# ---- 12. Done -------------------------------------------------------------
say "Shipped v$new_version"
echo
echo "  GitHub:   https://github.com/rcourtman/presspeech/releases/tag/v$new_version"
echo "  Cask:     brew update && brew upgrade --cask $CASK_TOKEN"
echo
