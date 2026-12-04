#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf '%s\n' 'Usage: scripts/fork-build-install.sh [--sync [upstream-ref]] [--test] [--build] [--install] [--handoff] [--all]' \
        '  No arguments: --build --install.' \
        '  --sync defaults to origin/master and requires a clean local/solen checkout.' \
        '  --all runs sync, test, build and install. Only --handoff requests live handoff.' \
        '  Builds inherit optional HERDR_STABLE_MANIFEST_URL and HERDR_PREVIEW_MANIFEST_URL overrides.'
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

sync=0 test=0 build=0 install=0 handoff=0
upstream=origin/master
if (( $# == 0 )); then
    build=1 install=1
fi
while (( $# > 0 )); do
    case $1 in
        --sync)
            sync=1
            if [[ -n ${2:-} && $2 != -* ]]; then
                upstream=$2
                shift
            fi
            ;;
        --test) test=1 ;;
        --build) build=1 ;;
        --install) install=1 ;;
        --handoff) handoff=1 ;;
        --all) sync=1 test=1 build=1 install=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
    shift
done

find_zig() {
    local candidate version
    for candidate in "${ZIG:-}" zig "$HOME/.local/opt/zig-0.16.0/zig"; do
        [[ -n $candidate ]] || continue
        if [[ $candidate != */* ]]; then
            candidate=$(type -P -- "$candidate") || continue
        fi
        [[ $candidate == /* ]] || candidate=$PWD/$candidate
        if [[ -f $candidate && -x $candidate ]] &&
            version=$("$candidate" version 2>/dev/null) && [[ $version == 0.16.0 ]]; then
            printf '%s\n' "$candidate"
            return
        fi
    done
    die 'Zig 0.16.0 not found. Set ZIG, add it to PATH, or install it at ~/.local/opt/zig-0.16.0/zig.'
}

if (( test || build )); then
    ZIG=$(find_zig)
    export ZIG
fi
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

sync_branches() {
    local status state state_path old_feature new_feature target
    status=$(git --no-optional-locks status --porcelain --untracked-files=all)
    [[ -z $status ]] || die 'sync requires a clean worktree and index, including untracked files.'
    [[ $(git symbolic-ref --quiet --short HEAD) == local/solen ]] || die 'sync must start on local/solen.'
    for state in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD sequencer; do
        state_path=$(git rev-parse --git-path "$state")
        [[ ! -e $state_path ]] || die 'finish or abort the in-progress Git operation before syncing.'
    done

    old_feature=$(git rev-parse --verify refs/heads/feat/solen-agent)
    git merge-base --is-ancestor "$old_feature" HEAD || die 'local/solen must descend from feat/solen-agent before syncing.'

    git fetch origin --tags
    target=$(git rev-parse --verify --end-of-options "$upstream^{commit}")
    printf 'Syncing feat/solen-agent from %s onto %s.\n' "$old_feature" "$target"
    git rebase --no-autostash --no-update-refs "$target" feat/solen-agent
    new_feature=$(git rev-parse --verify refs/heads/feat/solen-agent)
    # Only replay the fork commits; the old feature commits now have new IDs.
    git rebase --no-autostash --no-update-refs --onto "$new_feature" "$old_feature" local/solen
}

run_tests() (
    local temp temp_base=/tmp scratch=${HERMES_SCRATCH_DIR:-}
    # Keep the absolute prefix short enough for the tests' nested Unix socket paths.
    if [[ $scratch == /* && -d $scratch && ${#scratch} -le 16 ]]; then
        temp_base=$scratch
    fi
    temp=$(mktemp -d "$temp_base/hf.XXXXXX")
    trap 'rm -rf -- "$temp"' EXIT
    export CARGO_HOME=${CARGO_HOME:-$HOME/.cargo} RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}
    export HOME=$temp/home TMPDIR=$temp
    export XDG_CONFIG_HOME=$temp/config XDG_CACHE_HOME=$temp/cache XDG_DATA_HOME=$temp/data
    export XDG_STATE_HOME=$temp/state XDG_RUNTIME_DIR=$temp/run
    unset HERDR_CONFIG_PATH HERDR_SOCKET_PATH HERDR_CLIENT_SOCKET_PATH HERDR_SESSION HERDR_ENV \
        HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_PANE_ID HERDR_PANE_RUNTIME_ID \
        HERDR_ACTIVE_WORKSPACE_ID HERDR_ACTIVE_TAB_ID HERDR_ACTIVE_PANE_ID HERDR_BIN_PATH
    mkdir -p -- "$HOME" "$XDG_RUNTIME_DIR"

    cargo fmt --all -- --check
    # Covers process detection, readiness, sound, release, resume, and the Solen restore regression.
    cargo test --bin herdr --locked solen
    cargo test --bin herdr --locked agent_resume::tests
    cargo test --bin herdr --locked update::tests -- --skip detect::manifest_update::tests --test-threads=1
    cargo test --bin herdr --locked remote::attach::tests::remote_update_manifest
    cargo test --bin herdr --locked remote::attach::tests::remote_preview_manifest
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.test_unix_installer
    cargo clippy --all-targets --locked -- -D warnings
)

build_release() {
    local build_date commit
    build_date=$(date +%Y%m%d)
    commit=$(git rev-parse --verify HEAD)
    HERDR_BUILD_CHANNEL=solen HERDR_BUILD_ID="$build_date-${commit:0:7}" \
        LIBGHOSTTY_VT_OPTIMIZE=ReleaseFast LIBGHOSTTY_VT_SIMD=true cargo build --release --locked
}

install_release() (
    local artifact=${CARGO_TARGET_DIR:-target}/release/herdr temp
    [[ -f $artifact && -x $artifact ]] || die "missing release binary: $artifact (run --build first)."
    [[ ! -d $installed ]] || die "install destination is a directory: $installed"
    mkdir -p -- "${installed%/*}"
    temp=$(mktemp "${installed%/*}/.herdr.XXXXXX")
    trap 'rm -f -- "$temp"' EXIT
    cp -- "$artifact" "$temp"
    chmod 755 -- "$temp"
    mv -f -- "$temp" "$installed"
    printf 'Installed %s\nTo hand off live panes explicitly:\n' "$installed"
    printf '  %q server live-handoff --import-exe %q\n' "$installed" "$installed"
)

installed=$HOME/.local/bin/herdr
if (( sync )); then sync_branches; fi
if (( test )); then run_tests; fi
if (( build )); then build_release; fi
if (( install )); then install_release; fi
if (( handoff )); then
    [[ -f $installed && -x $installed ]] || die "missing installed binary: $installed (run --install first)."
    "$installed" server live-handoff --import-exe "$installed"
fi
