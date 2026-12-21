#!/bin/sh
#
# Local regression tests for getabusix.sh.
#
# The script is run against synthetic local feeds. A stand-in `rsync` in
# front of the real one only redirects the `user@pool::module/` source to a
# local directory; every option the script passes is handed to the real
# rsync unchanged, so the tests exercise the options in RSYNCOPTS.
#
# Needs rsync. Run as root as well to cover ownership and device nodes:
#   sh tests/test_getabusix.sh
#   sudo sh tests/test_getabusix.sh

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")

REAL_RSYNC=$(command -v rsync) || {
    echo "rsync is required to run these tests" >&2
    exit 1
}
export REAL_RSYNC

for cfg in /etc/getabusix.conf /usr/local/etc/getabusix.conf; do
    if [ -e "$cfg" ]; then
        echo "$cfg exists and would override the test configuration" >&2
        exit 1
    fi
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/getabusix-test.XXXXXX") || exit 1
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

WORLD="$TMP/world"
FAKEBIN="$TMP/fakebin"
RSYNC_FAKE_LOG="$TMP/rsync.log"
export RSYNC_FAKE_LOG

# The two feeds the script mirrors. The module name is also the name of the
# directory the test serves it from and the name of its destination.
FEEDS="lists beta-lists"

FAILS=0
CHECKS=0

ok() {
    CHECKS=$((CHECKS + 1))
    printf 'ok   - %s\n' "$1"
}

bad() {
    CHECKS=$((CHECKS + 1))
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s\n' "$1"
}

check() {
    desc=$1
    shift
    if "$@"; then
        ok "$desc"
    else
        bad "$desc"
    fi
}

absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
content_is() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }
owner_is() { [ "$(ls -ldn "$1" | awk '{print $3 ":" $4}')" = "$2" ]; }
is_root() { [ "$(id -u)" -eq 0 ]; }
log_count_is() { [ "$(grep -cF -- "$1" "$RSYNC_FAKE_LOG")" -eq "$2" ]; }
list_is() { [ "$(ls -A "$1")" = "$2" ]; }

# A stand-in rsync that points the module URL at a local directory.
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/rsync" <<'EOF'
#!/bin/sh
echo "$*" >> "$RSYNC_FAKE_LOG"
n=$#
for arg in "$@"; do
    case "$arg" in
        *::*) arg="$RSYNC_FAKE_ROOT/${arg##*::}" ;;
    esac
    set -- "$@" "$arg"
done
shift "$n"
exec "$REAL_RSYNC" "$@"
EOF
chmod +x "$FAKEBIN/rsync"

src_of() { echo "$WORLD/src/$1"; }
dest_of() { echo "$WORLD/dest/$1"; }

# Start from an empty world: empty feeds, a copy of the script with its own
# configuration, and a directory outside of both feeds.
new_world() {
    rm -rf "$WORLD"
    : > "$RSYNC_FAKE_LOG"
    mkdir -p "$WORLD/bin" "$WORLD/dest" "$WORLD/outside"
    for feed in $FEEDS; do
        mkdir -p "$(src_of "$feed")"
    done
    echo "secret" > "$WORLD/outside/secret"
    cp "$REPO/getabusix.sh" "$WORLD/bin/getabusix.sh"
    cat > "$WORLD/bin/getabusix.conf" <<EOF
USERNAME='test'
USERPASS='test'
DESTPATH='$(dest_of lists)'
BETA_DESTPATH='$(dest_of beta-lists)'
LOGFILE='$WORLD/run.log'
RSYNCPOOL='rsync.invalid'
EOF
}

run_script() {
    (
        cd "$WORLD" || exit 1
        PATH="$FAKEBIN:$PATH" RSYNC_FAKE_ROOT="$WORLD/src" sh bin/getabusix.sh --debug
    ) > "$WORLD/run.out" 2>&1
    status=$?
    if [ "$status" -eq 0 ]; then
        ok "getabusix.sh exits successfully"
    else
        bad "getabusix.sh exits successfully (status $status)"
        sed 's/^/       /' "$WORLD/run.out" "$WORLD/run.log" 2>/dev/null
    fi
}

#################################################################
echo "# regular files are updated and obsolete files are removed"
new_world
for feed in $FEEDS; do
    src=$(src_of "$feed")
    dest=$(dest_of "$feed")
    mkdir -p "$dest/sub" "$src/sub"
    echo "version-one" > "$dest/zone1"
    echo "old" > "$dest/old.zone"
    echo "gone" > "$dest/sub/gone"
    echo "version-two-updated" > "$src/zone1"
    echo "new" > "$src/new.zone"
    echo "inner" > "$src/sub/inner"
done
run_script
for feed in $FEEDS; do
    dest=$(dest_of "$feed")
    check "$feed: changed file is updated" content_is "$dest/zone1" "version-two-updated"
    check "$feed: new file is published" content_is "$dest/new.zone" "new"
    check "$feed: file in a subdirectory is published" content_is "$dest/sub/inner" "inner"
    check "$feed: obsolete file is removed" absent "$dest/old.zone"
    check "$feed: obsolete file in a subdirectory is removed" absent "$dest/sub/gone"
done

#################################################################
echo "# delayed publication and the exclusions are still requested"
for opt in --delay-updates --delete-delay --partial-dir=.incomplete \
    --exclude=.incomplete/ '--exclude=.*' '--exclude=*.tmp'; do
    check "rsync is called with $opt for both feeds" log_count_is "$opt" 2
done

#################################################################
echo "# ownership stays local"
if is_root; then
    new_world
    for feed in $FEEDS; do
        src=$(src_of "$feed")
        dest=$(dest_of "$feed")
        mkdir -p "$src/sub" "$dest"
        echo "zone" > "$src/zone"
        echo "inner" > "$src/sub/inner"
        chown 12345:12345 "$src" "$src/zone" "$src/sub" "$src/sub/inner"
        chown 4242:4242 "$dest"
    done
    run_script
    local_owner="$(id -u):$(id -g)"
    for feed in $FEEDS; do
        dest=$(dest_of "$feed")
        check "$feed: destination directory keeps its owner" owner_is "$dest" "4242:4242"
        check "$feed: published file is owned by the local user" owner_is "$dest/zone" "$local_owner"
        check "$feed: published directory is owned by the local user" owner_is "$dest/sub" "$local_owner"
        check "$feed: file in a published directory is owned by the local user" owner_is "$dest/sub/inner" "$local_owner"
    done
else
    echo "skip - ownership checks need root (run with sudo)"
fi

#################################################################
echo "# nonregular entries are neither published nor followed"
new_world
for feed in $FEEDS; do
    src=$(src_of "$feed")
    dest=$(dest_of "$feed")
    mkdir -p "$src/sub" "$dest"
    echo "real" > "$src/real.zone"
    echo "inner" > "$src/sub/inner"
    ln -s real.zone "$src/link.zone"
    ln -s "$WORLD/outside" "$src/dirlink"
    ln -s /nonexistent/target "$src/dangling"
    ln -s ../real.zone "$src/sub/link"
    mkfifo "$src/pipe"
    # A symbolic link that is only on the destination side must be removed
    # as a link, without touching what it points to.
    ln -s "$WORLD/outside" "$dest/old-link"
done
HAVE_DEVICE=""
if is_root; then
    for feed in $FEEDS; do
        mknod "$(src_of "$feed")/null" c 1 3 && HAVE_DEVICE=1
    done
fi
run_script
for feed in $FEEDS; do
    dest=$(dest_of "$feed")
    check "$feed: regular file is still published" content_is "$dest/real.zone" "real"
    check "$feed: file in a subdirectory is still published" content_is "$dest/sub/inner" "inner"
    check "$feed: symbolic link to a file is not published" absent "$dest/link.zone"
    check "$feed: symbolic link to a directory is not published" absent "$dest/dirlink"
    check "$feed: dangling symbolic link is not published" absent "$dest/dangling"
    check "$feed: symbolic link in a subdirectory is not published" absent "$dest/sub/link"
    check "$feed: FIFO is not published" absent "$dest/pipe"
    if [ -n "$HAVE_DEVICE" ]; then
        check "$feed: device node is not published" absent "$dest/null"
    fi
    check "$feed: obsolete symbolic link is removed" absent "$dest/old-link"
done
check "files outside of the feeds are untouched" list_is "$WORLD/outside" "secret"
check "file behind a symbolic link is intact" content_is "$WORLD/outside/secret" "secret"
if [ -z "$HAVE_DEVICE" ]; then
    echo "skip - device node checks need root (run with sudo)"
fi

#################################################################
echo "# lock and temporary files stay excluded"
new_world
for feed in $FEEDS; do
    src=$(src_of "$feed")
    dest=$(dest_of "$feed")
    mkdir -p "$src/.incomplete" "$dest"
    echo "zone" > "$src/keep.zone"
    echo "foreign" > "$src/.lock"
    echo "hidden" > "$src/.hidden"
    echo "tmp" > "$src/stale.tmp"
    echo "partial" > "$src/.incomplete/x"
    echo "local" > "$dest/local.tmp"
    echo "local" > "$dest/.local-hidden"
done
run_script
for feed in $FEEDS; do
    dest=$(dest_of "$feed")
    check "$feed: regular file is published" content_is "$dest/keep.zone" "zone"
    check "$feed: server lock file is not published" absent "$dest/.lock"
    check "$feed: hidden file is not published" absent "$dest/.hidden"
    check "$feed: temporary file is not published" absent "$dest/stale.tmp"
    check "$feed: partial directory content is not published" absent "$dest/.incomplete/x"
    check "$feed: local temporary file is kept" content_is "$dest/local.tmp" "local"
    check "$feed: local hidden file is kept" content_is "$dest/.local-hidden" "local"
done
check "the script's own lock file is released" absent "$(dest_of lists)/.lock"

#################################################################
echo
if [ "$FAILS" -eq 0 ]; then
    echo "All $CHECKS checks passed"
    exit 0
fi
echo "$FAILS of $CHECKS checks failed"
exit 1
