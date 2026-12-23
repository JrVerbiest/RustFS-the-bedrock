#!/usr/bin/env bash
# Bedrock smoke test — assert that least privilege actually holds.
#
# A policy file that *says* the producer cannot delete is worth nothing until
# something has tried to delete and been refused. This script does the trying.
# It runs inside the mc container (the `smoke` service in compose.yaml).
#
# For every data product bucket (dp-<data-product-name>) in bootstrap/buckets.conf:
#
#   producer    CAN  put, get, list under internal/ and external/<asset>/
#   producer    CANNOT delete an object, stop versioning or change the
#               lifecycle rule                   <- protects the archive
#   producer    CANNOT write outside internal/ and external/   <- the layout holds
#   producer    CANNOT create another bucket
#   producer    CANNOT reach another data product
#
#   each declared consumer:
#   consumer    CAN  list and get under external/
#   consumer    CANNOT put, or delete            <- read-only means read-only
#   consumer    CANNOT list or read internal/    <- the assertion that matters most
#   consumer    CANNOT list the bucket root
#   consumer    CANNOT list or read old versions <- a deleted file stays hidden
#
#   every consumer key of every OTHER data product CANNOT read this one
#   anonymous   CANNOT list or get, and no folder is public
#
# internal/ is the team's own data. If any credential a reader holds can reach
# it, the whole boundary is decoration.
#
# Exit status is non-zero if any of those does not hold.
set -uo pipefail

BOOTSTRAP_DIR=${BOOTSTRAP_DIR:-/bootstrap}
BUCKETS_CONF=${BUCKETS_CONF:-$BOOTSTRAP_DIR/buckets.conf}
ENDPOINT=${RUSTFS_INTERNAL_ENDPOINT:?set RUSTFS_INTERNAL_ENDPOINT}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export MC_CONFIG_DIR="$WORK/.mc"

PASSED=0
FAILED=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$*"; PASSED=$((PASSED + 1)); }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILED=$((FAILED + 1)); }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; }

mc() { command mc --no-color "$@"; }

# assert_allow / assert_deny wrap a command and check it succeeded / was
# refused. Output is captured and only shown when the expectation is violated,
# so a green run stays readable. Every line says which outcome was expected, so
# a green run cannot be misread as "deleting worked". assert_deny returns 1 if
# the command went through, so that the caller can undo what it did.
assert_allow() {
    local what=$1; shift
    if out=$("$@" 2>&1); then
        pass "allowed:  $what"
    else
        fail "allowed:  $what -- expected success, got: ${out##*$'\n'}"
    fi
}
assert_deny() {
    local what=$1; shift
    if out=$("$@" 2>&1); then
        fail "refused:  $what -- expected to be REFUSED, but it SUCCEEDED"
        return 1
    elif [[ $out == *Denied* || $out == *denied* || $out == *"Insufficient permissions"* ]]; then
        pass "refused:  $what"
    else
        # It failed, but not because the policy refused it. A connection error
        # counts as a failed assertion: this test exists to prove the policy
        # works, and an unreachable store proves nothing.
        fail "refused:  $what -- failed, but not with an authorization error: ${out##*$'\n'}"
    fi
}

# Log in under an mc alias with the key and secret the named variables hold. If
# that fails, skip the checks for this key: mc would use the alias's previous
# key, or take the path for a local file, and the results would mean nothing.
# An empty key counts as a failure, because mc accepts it as "no login".
login() {
    local alias=$1 key=$2 secret=$3
    if [[ -n ${!key-} && -n ${!secret-} ]] \
        && mc alias set "$alias" "$ENDPOINT" "${!key}" "${!secret}" >/dev/null 2>&1; then
        return 0
    fi
    fail "log in with $key -- is it in .env, and did 'make bootstrap' run?"
    return 1
}

# Read a file by name, as readers do. `mc cat` looks up the version id and asks
# for that instead. Readers may not do that, so it would be refused even for a
# file that is wide open, and a check that uses it would prove nothing.
read_by_name() { mc get "$1" "$WORK/got.txt"; }

env_prefix() { local b=${1//-/_}; printf '%s' "${b^^}"; }

declare -a BUCKETS=() CONSUMERS=()
# bootstrap.sh is the authority on what buckets.conf may hold. This only refuses
# a line the test would misread, and sends you there for the explanation.
BUCKET_RE='^dp-[a-z0-9]([a-z0-9-]{0,58}[a-z0-9])?$'
CONSUMERS_RE='^([a-z0-9_]+(,[a-z0-9_]+)*)?$'
# `|| [[ -n ${bucket-} ]]` keeps a last line that has no trailing newline.
while read -r bucket _days consumers rest || [[ -n ${bucket-} ]]; do
    [[ -n ${bucket-} && ${bucket:0:1} != "#" ]] || continue
    if [[ ! $bucket =~ $BUCKET_RE || ! ${consumers-} =~ $CONSUMERS_RE || -n ${rest-} ]]; then
        echo "buckets.conf: '$bucket' is not '<dp-name> <days> [consumers]'. Run 'make bootstrap' for the explanation."
        exit 1
    fi
    BUCKETS+=("$bucket")
    CONSUMERS+=("${consumers-}")
done < "$BUCKETS_CONF"
(( ${#BUCKETS[@]} > 0 )) || { echo "no buckets declared in $BUCKETS_CONF"; exit 1; }

# The consumer roles of one data product, as the upper-case suffixes its .env
# variables use: CONSUMER_REPORTING CONSUMER_NOTEBOOKS. Every one must be
# tested, or an extra key could silently carry more privilege than the ones
# that are checked. Prints nothing for a data product with no consumers.
consumer_roles() {
    local consumers=${1-} name
    [[ -n $consumers ]] || return 0
    local IFS=,
    for name in $consumers; do
        printf 'CONSUMER_%s ' "${name^^}"
    done
}

printf 'hello from the bedrock smoke test\n' > "$WORK/probe.txt"

mc alias set anon "$ENDPOINT" "" "" >/dev/null 2>&1
# Only root can remove the test files again, so do not start without it.
login root RUSTFS_ROOT_USER RUSTFS_ROOT_PASSWORD || exit 1

for i in "${!BUCKETS[@]}"; do
    bucket=${BUCKETS[$i]}
    prefix=$(env_prefix "$bucket")

    # Every data product that is NOT this one, to prove cross-bucket isolation.
    # With a single one declared there is nothing to cross into, so the checks
    # are skipped.
    others=()
    for candidate in "${BUCKETS[@]}"; do
        [[ $candidate == "$bucket" ]] || others+=("$candidate")
    done

    step "$bucket — producer (write + read, no delete)"
    # All checks for this data product use the files this key writes.
    login pro "${prefix}_PRODUCER_KEY" "${prefix}_PRODUCER_SECRET" || continue

    assert_allow "put internal/ object"        mc cp "$WORK/probe.txt" "pro/$bucket/internal/_smoke/probe.txt"
    assert_allow "put external/ object"        mc cp "$WORK/probe.txt" "pro/$bucket/external/_smoke/probe.txt"
    # Note the id of this version, then replace it: an old version to try below.
    old=$(mc stat --json "root/$bucket/external/_smoke/probe.txt" 2>/dev/null)
    old=${old#*'"versionID":"'}
    old=${old%%'"'*}
    assert_allow "overwrite external/ object"  mc cp "$WORK/probe.txt" "pro/$bucket/external/_smoke/probe.txt"
    assert_allow "list bucket"                 mc ls "pro/$bucket"
    assert_allow "read back internal/ object"  mc cat "pro/$bucket/internal/_smoke/probe.txt"
    assert_allow "read back external/ object"  mc cat "pro/$bucket/external/_smoke/probe.txt"
    assert_allow "read the old version by id"  mc cat --version-id "$old" "pro/$bucket/external/_smoke/probe.txt"
    assert_deny  "delete internal/ object"     mc rm "pro/$bucket/internal/_smoke/probe.txt"
    assert_deny  "delete external/ object"     mc rm "pro/$bucket/external/_smoke/probe.txt"
    # These two try to change the real bucket. If one ever works, put the
    # setting back as root: a failed test must not leave the data less safe.
    mc ilm rule export "root/$bucket" > "$WORK/ilm.json" 2>/dev/null
    assert_deny  "suspend versioning"          mc version suspend "pro/$bucket" \
        || mc version enable "root/$bucket" >/dev/null 2>&1 \
        || fail "turn versioning back on -- run 'make bootstrap'"
    assert_deny  "change the lifecycle rule"   mc ilm rule add --expire-days 3650 "pro/$bucket" \
        || mc ilm rule import "root/$bucket" < "$WORK/ilm.json" >/dev/null 2>&1 \
        || fail "put the lifecycle rule back -- run 'make bootstrap'"
    assert_deny  "write outside internal/ and external/" mc cp "$WORK/probe.txt" "pro/$bucket/stray.txt"
    assert_deny  "create another bucket"       mc mb "pro/bedrock-smoke-should-not-exist"
    for other in ${others[@]+"${others[@]}"}; do
        assert_deny "list $other (cross-bucket isolation)"  mc ls "pro/$other"
        assert_deny "write $other (cross-bucket isolation)" mc cp "$WORK/probe.txt" "pro/$other/internal/_smoke/nope.txt"
    done

    roles=$(consumer_roles "${CONSUMERS[$i]}")
    if [[ -z $roles ]]; then
        step "$bucket — no consumer declared"
        printf '  no reader key exists for this data product: nothing to hand out, nothing to test\n'
    fi
    for role in $roles; do
        step "$bucket — ${role,,} (read external/ only)"
        login con "${prefix}_${role}_KEY" "${prefix}_${role}_SECRET" || continue

        assert_allow "list external/"            mc ls "con/$bucket/external/"
        assert_allow "read external/ object"     read_by_name "con/$bucket/external/_smoke/probe.txt"
        assert_deny  "write external/ object"    mc cp "$WORK/probe.txt" "con/$bucket/external/_smoke/nope.txt"
        assert_deny  "delete external/ object"   mc rm "con/$bucket/external/_smoke/probe.txt"
        assert_deny  "list external/ versions"   mc ls --versions "con/$bucket/external/"
        assert_deny  "read an old version by id" mc cat --version-id "$old" "con/$bucket/external/_smoke/probe.txt"
        assert_deny  "list internal/"            mc ls "con/$bucket/internal/"
        assert_deny  "list internal/ versions"   mc ls --versions "con/$bucket/internal/"
        assert_deny  "read internal/ object"     read_by_name "con/$bucket/internal/_smoke/probe.txt"
        assert_deny  "write internal/ object"    mc cp "$WORK/probe.txt" "con/$bucket/internal/_smoke/nope.txt"
        assert_deny  "list the bucket root"      mc ls "con/$bucket"
    done

    # THE assertion. Every consumer key that exists anywhere else in this store
    # must be unable to see this data product, internal/ or external/.
    for j in "${!BUCKETS[@]}"; do
        [[ $j != "$i" ]] || continue
        other_prefix=$(env_prefix "${BUCKETS[$j]}")
        for role in $(consumer_roles "${CONSUMERS[$j]}"); do
            step "$bucket — ${BUCKETS[$j]} ${role,,} key (foreign)"
            login foreign "${other_prefix}_${role}_KEY" "${other_prefix}_${role}_SECRET" || continue
            assert_deny "list external/"        mc ls "foreign/$bucket/external/"
            assert_deny "read external/ object" read_by_name "foreign/$bucket/external/_smoke/probe.txt"
            assert_deny "list internal/"        mc ls "foreign/$bucket/internal/"
            assert_deny "read internal/ object" read_by_name "foreign/$bucket/internal/_smoke/probe.txt"
        done
    done

    step "$bucket — anonymous (nothing)"
    assert_deny "list bucket without credentials"       mc ls "anon/$bucket"
    assert_deny "read external/ without credentials"    read_by_name "anon/$bucket/external/_smoke/probe.txt"
    assert_deny "read internal/ without credentials"    read_by_name "anon/$bucket/internal/_smoke/probe.txt"
    # Those only try _smoke/. Any other folder someone opened shows up in the
    # bucket policy, which is "{}" or has no statements when all is private.
    policy=$(mc anonymous get-json "root/$bucket" 2>&1)
    policy=${policy//[[:space:]]/}
    if [[ $policy == "{}" || $policy == *'"Statement":[]'* ]]; then
        pass "no folder is public"
    else
        fail "no folder is public -- the bucket policy lets others in. Run 'make bootstrap' to close it"
    fi

    # Clean up with the root credentials — deliberately the only identity that
    # can, which is the point of the cannot-delete assertions above.
    for folder in internal external; do
        mc rm --recursive --force --versions "root/$bucket/$folder/_smoke/" >/dev/null 2>&1 \
            || fail "clean up $folder/_smoke/"
    done
    # Only left behind if "write outside internal/ and external/" ever regresses.
    mc rm --force --versions "root/$bucket/stray.txt" >/dev/null 2>&1
done

step "Summary"
printf '  %d passed, %d failed\n' "$PASSED" "$FAILED"
if (( FAILED > 0 )); then
    printf '\n\033[31mSMOKE TEST FAILED — the store is not enforcing least privilege.\033[0m\n'
    exit 1
fi
printf '\n\033[32mAll access-control assertions hold.\033[0m\n'
