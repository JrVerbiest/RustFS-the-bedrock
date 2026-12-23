#!/usr/bin/env bash
# Bedrock bootstrap — bring the object store to its declared state.
#
# Runs inside the mc container (the `bootstrap` service in compose.yaml),
# so it needs no tooling on the host. It is idempotent: re-running reconciles
# rather than fails, which makes it safe on every deploy and in CI.
#
# Every bucket in buckets.conf is one data product, named dp-<data-product-name>,
# laid out as internal/ (the team's own data) and external/<asset>/ (what is
# shared). For each it ensures:
#   1. the bucket exists
#   2. object versioning is on          (a bad write is recoverable)
#   3. anonymous access is off          (nothing is public-read, ever)
#   4. a lifecycle rule expires non-current versions after N days
#   5. the keys and policies the layout calls for:
#        producer          put/get/list under internal/ and external/, NO delete
#        consumer_<name>   list/get under external/ ONLY, one key per declared
#                          consumer; none declared means no reader key at all
#
# The root credentials are used here and nowhere else.
#
# Reconciling only ever ADDS, so the run finishes with a drift report: whatever
# the store carries that buckets.conf no longer declares. It reports rather
# than deletes — revoking a credential is an operator decision.
#
# The mc image has bash but no sed/awk/grep, so everything below is bash
# builtins on purpose.
set -euo pipefail

BOOTSTRAP_DIR=${BOOTSTRAP_DIR:-/bootstrap}
BUCKETS_CONF="$BOOTSTRAP_DIR/buckets.conf"
POLICY_DIR="$BOOTSTRAP_DIR/policies"
ALIAS=bedrock
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# mc writes its config (which contains the root secret) into $HOME/.mc. Keep it
# in scratch and remove it on exit rather than in a mounted volume.
export MC_CONFIG_DIR="$WORK/.mc"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
info()  { printf '  %s\n' "$*"; }
step()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*" >&2; exit 1; }

mc() { command mc --no-color "$@"; }

# Is $1 present in the remaining arguments? Used by the drift report.
contains() {
    local needle=$1 item
    shift
    for item in "$@"; do
        [[ $item != "$needle" ]] || return 0
    done
    return 1
}

# Pull a string field out of one line of mc's --json output. No jq in this
# image, so this is parameter expansion — good enough for the flat objects mc
# emits, not a general JSON parser.
json_field() {
    local line=$1 field=$2 rest
    rest=${line#*"\"$field\":\""}
    [[ $rest != "$line" ]] || return 1
    printf '%s' "${rest%%\"*}"
}

# ── Credential hygiene ───────────────────────────────────────────────────────
# This is the one place that sees every credential at once, so it is the only
# place that can check them against each other.
declare -a SEEN_SECRETS=()

# What the store SHOULD contain, compared against reality in the drift report.
declare -a WANT_POLICIES=()
declare -A WANT_USERS=()   # access key -> the one policy it should have

# Policies RustFS ships with. Not ours, not drift.
BUILTIN_POLICIES=(consoleAdmin readwrite readonly writeonly diagnostics
    KMSKeyAdministrator KMSAuditor KMSKeyUser)

check_credential() {
    local name=$1 value=${2-}
    [[ -n $value ]] || die "$name is not set. Copy .env.example to .env and run 'make secrets'."
    [[ $value != *CHANGE_ME* ]] || die "$name still holds the placeholder from .env.example. Run 'make secrets'."
    [[ $value != -* ]] || die "$name starts with '-', which mc would read as a flag. Blank it and run 'make secrets'."
    (( ${#value} >= 16 )) || die "$name is ${#value} characters; 16 is the minimum. Run 'make secrets'."
    local seen
    for seen in ${SEEN_SECRETS[@]+"${SEEN_SECRETS[@]}"}; do
        [[ $seen != "$value" ]] || die "$name repeats another credential. Every key and secret must be distinct."
    done
    SEEN_SECRETS+=("$value")
}

# ── Read the desired state ───────────────────────────────────────────────────
# buckets.conf is "<bucket> <noncurrent-expiry-days> [consumers]", one data
# product per line; '#' comments and blank lines ignored.
declare -a BUCKETS=() EXPIRY_DAYS=() CONSUMERS=()
declare -A seen=()
[[ -f $BUCKETS_CONF ]] || die "missing $BUCKETS_CONF"
# `|| [[ -n ${bucket-} ]]` keeps a last line that has no trailing newline.
while read -r bucket days consumers rest || [[ -n ${bucket-} ]]; do
    [[ -n ${bucket-} ]] || continue
    [[ ${bucket:0:1} != "#" ]] || continue
    # One bucket per data product, dp-<data-product-name>: lowercase letters, digits and
    # hyphens, 63 characters at most. Enforced here so a typo fails the
    # bootstrap instead of producing a bucket nobody expects.
    [[ $bucket =~ ^dp-[a-z0-9]([a-z0-9-]{0,58}[a-z0-9])?$ ]] \
        || die "buckets.conf: '$bucket' is not a data product bucket. Name it dp-<data-product-name>: lowercase letters, digits and hyphens, at most 63 characters"
    [[ -n ${days-} ]] || die "buckets.conf: '$bucket' has no expiry-days column"
    [[ $days =~ ^[1-9][0-9]{0,4}$ ]] || die "buckets.conf: '$bucket' expiry-days '$days' must be a whole number of days, 1 to 99999"
    [[ -z ${rest-} ]] || die "buckets.conf: '$bucket' has extra columns; separate consumers with commas, not spaces"
    ! contains "$bucket" ${BUCKETS[@]+"${BUCKETS[@]}"} || die "buckets.conf: '$bucket' is listed twice"
    if [[ -n ${consumers-} ]]; then
        [[ $consumers =~ ^[a-z0-9_]+(,[a-z0-9_]+)*$ ]] || die "buckets.conf: '$bucket' consumers '$consumers' must be comma-separated names of lowercase [a-z0-9_]"
        IFS=, read -ra names <<< "$consumers"
        seen=()
        for name in "${names[@]}"; do
            [[ -z ${seen[$name]-} ]] || die "buckets.conf: '$bucket' lists consumer '$name' twice"
            seen[$name]=1
        done
    fi
    BUCKETS+=("$bucket")
    EXPIRY_DAYS+=("$days")
    CONSUMERS+=("${consumers-}")
done < "$BUCKETS_CONF"
(( ${#BUCKETS[@]} > 0 )) || die "buckets.conf declares no buckets"

# env-var prefix for a bucket: dp-example -> DP_EXAMPLE
env_prefix() { local b=${1//-/_}; printf '%s' "${b^^}"; }

# The roles a data product needs: always a producer, then one consumer_<name>
# per name in the third column, each with a read-only key of its own. With no
# consumer declared there is no reader key at all — that absence IS the control
# for a bucket that shares nothing.
roles_for() {
    local consumers=${1-} role
    printf 'producer'
    [[ -n $consumers ]] || return 0
    local IFS=,
    for role in $consumers; do
        printf ' consumer_%s' "$role"
    done
}

# Which policy template a role uses.
template_for_role() {
    case $1 in
        consumer_*) printf 'consumer' ;;
        *)          printf '%s' "$1" ;;
    esac
}

step "Checking credentials"
check_credential RUSTFS_ROOT_USER "${RUSTFS_ROOT_USER-}"
check_credential RUSTFS_ROOT_PASSWORD "${RUSTFS_ROOT_PASSWORD-}"
for i in "${!BUCKETS[@]}"; do
    p=$(env_prefix "${BUCKETS[$i]}")
    for role in $(roles_for "${CONSUMERS[$i]}"); do
        upper=${role^^}
        for part in KEY SECRET; do
            var="${p}_${upper}_${part}"
            check_credential "$var" "${!var-}"
        done
    done
done
info "${#SEEN_SECRETS[@]} credentials present, distinct, and not placeholders"

# ── Connect ──────────────────────────────────────────────────────────────────
step "Connecting to ${RUSTFS_INTERNAL_ENDPOINT:?set RUSTFS_INTERNAL_ENDPOINT}"
mc alias set "$ALIAS" "$RUSTFS_INTERNAL_ENDPOINT" "$RUSTFS_ROOT_USER" "$RUSTFS_ROOT_PASSWORD" >/dev/null \
    || die "could not authenticate against $RUSTFS_INTERNAL_ENDPOINT with the root credentials"
info "connected"

# ── Reconcile each bucket ────────────────────────────────────────────────────
for i in "${!BUCKETS[@]}"; do
    bucket=${BUCKETS[$i]}
    days=${EXPIRY_DAYS[$i]}
    prefix=$(env_prefix "$bucket")

    step "Data product: $bucket"

    mc mb --ignore-existing "$ALIAS/$bucket" >/dev/null
    info "exists"

    mc version enable "$ALIAS/$bucket" >/dev/null
    info "versioning enabled — an overwriting write leaves the previous object recoverable"

    # Belt and braces: the default is private, but say so explicitly so a
    # bucket someone once opened up gets closed again on the next bootstrap.
    # An empty policy, not `mc anonymous set none`: that only closes the bucket
    # as a whole, and a single folder someone opened would stay public.
    printf '{"Version":"2012-10-17","Statement":[]}' > "$WORK/private.json"
    mc anonymous set-json "$WORK/private.json" "$ALIAS/$bucket" >/dev/null
    info "anonymous access: none"

    # `ilm rule import` REPLACES the lifecycle configuration, so this is
    # idempotent. `ilm rule add` would append a duplicate rule on every run.
    #
    # Unfinished uploads need no rule: RustFS discards their parts after 24
    # hours by itself, and a longer rule here would not change that.
    cat > "$WORK/ilm.json" <<JSON
{"Rules":[{"ID":"bedrock-noncurrent-expiry","Status":"Enabled","Filter":{"Prefix":""},"NoncurrentVersionExpiration":{"NoncurrentDays":$days}}]}
JSON
    mc ilm rule import "$ALIAS/$bucket" < "$WORK/ilm.json" >/dev/null
    info "lifecycle: non-current versions expire after $days days"

    for role in $(roles_for "${CONSUMERS[$i]}"); do
        upper=${role^^}
        key_var="${prefix}_${upper}_KEY"
        secret_var="${prefix}_${upper}_SECRET"
        key=${!key_var}
        secret=${!secret_var}
        policy="${bucket}-${role//_/-}"

        # Template the bucket name into the policy. No sed in this image; bash
        # substitution does the same job and cannot be fooled by shell quoting.
        template=$(cat "$POLICY_DIR/$(template_for_role "$role").json")
        printf '%s' "${template//__BUCKET__/$bucket}" > "$WORK/$policy.json"

        mc admin policy create "$ALIAS" "$policy" "$WORK/$policy.json" >/dev/null
        WANT_POLICIES+=("$policy")
        WANT_USERS[$key]=$policy
        # `user add` also re-enables, so it would quietly undo an operator who
        # disabled a leaked key. Go on only if the store says that the key is
        # enabled or does not exist yet. Any other answer, such as a timeout,
        # leaves that unknown, so stop.
        state=$(mc admin user info "$ALIAS" "$key" --json 2>&1) || true
        case $state in
            *'"userStatus":"disabled"'*)
                red "  $role key '$key' is disabled in the store; left disabled"
                continue
                ;;
            *'"userStatus":"enabled"'* | *'"Code":"NoSuchResource"'*) ;;
            *) die "could not find out whether the $role key '$key' is disabled, so stopped before changing it. Run 'make bootstrap' again. The answer was: $state" ;;
        esac
        mc admin user add "$ALIAS" "$key" "$secret" >/dev/null
        mc admin policy attach "$ALIAS" "$policy" --user "$key" >/dev/null
        info "$role key '$key' -> policy '$policy'"
    done
    [[ -n ${CONSUMERS[$i]} ]] || info "no consumer declared: no reader key exists, nothing here is shared"
done

# ── Drift ────────────────────────────────────────────────────────────────────
# Everything above only ADDS. Rename or retire a bucket and its keys stay
# behind, still enabled — and `make test` cannot see them, because it iterates
# buckets.conf and a retired key is precisely what is no longer in there.
step "Checking for drift"
DRIFT=0

# Capture each listing before reading it. `done < <(mc ...)` would swallow a
# failing mc, the loop would see nothing, and the report would claim there is
# no drift: the one result this section must never give by accident. After the
# reconcile above every listing holds at least one entry, so an empty one is an
# error too. Only the list of access keys is normally empty.
# The `die` stays at the top level: inside a $(...) it would only end that
# subshell and its message would be swallowed with the output.
BUCKET_LIST=$(mc ls "$ALIAS" --json) || die "could not list buckets for the drift report"
POLICY_LIST=$(mc admin policy list "$ALIAS" --json) || die "could not list policies for the drift report"
USER_LIST=$(mc admin user list "$ALIAS" --json) || die "could not list keys for the drift report"
ACCESS_KEY_LIST=$(mc admin accesskey list "$ALIAS" --all --svcacc-only --json) || die "could not list access keys for the drift report"
[[ -n $BUCKET_LIST && -n $POLICY_LIST && -n $USER_LIST ]] || die "a listing for the drift report came back empty"

while IFS= read -r line; do
    [[ -n $line ]] || continue
    bucket=$(json_field "$line" key) || continue
    bucket=${bucket%/}
    [[ -n $bucket ]] || continue
    contains "$bucket" "${BUCKETS[@]}" && continue
    red "  undeclared bucket:  $bucket"
    DRIFT=$((DRIFT + 1))
done <<< "$BUCKET_LIST"

while IFS= read -r line; do
    [[ -n $line ]] || continue
    user=$(json_field "$line" accessKey) || continue
    [[ -n $user ]] || continue
    want=${WANT_USERS[$user]-}
    have=$(json_field "$line" policyName) || have=""
    if [[ -z $want ]]; then
        red "  undeclared key:     $user"
    elif [[ $have != "$want" ]]; then
        red "  wrong access:       $user has '$have', should have '$want'"
    else
        continue
    fi
    DRIFT=$((DRIFT + 1))
done <<< "$USER_LIST"

# An access key is an extra login made under an existing one, for example in the
# web console. `user list` leaves these out and buckets.conf cannot declare
# them, so each one is drift. A line holds one owner and all of its access keys.
while IFS= read -r line; do
    owner=$(json_field "$line" user) || continue
    [[ $owner != "$RUSTFS_ROOT_USER" ]] || owner=root
    while key=$(json_field "$line" accessKey); do
        red "  extra access key:   $key, made under $owner"
        DRIFT=$((DRIFT + 1))
        line=${line#*"\"accessKey\":\"$key\""}
    done
done <<< "$ACCESS_KEY_LIST"

# After the keys: a policy can only be removed once no key uses it.
while IFS= read -r line; do
    [[ -n $line ]] || continue
    policy=$(json_field "$line" policy) || continue
    [[ -n $policy ]] || continue
    contains "$policy" "${BUILTIN_POLICIES[@]}" "${WANT_POLICIES[@]}" && continue
    red "  undeclared policy:  $policy"
    DRIFT=$((DRIFT + 1))
done <<< "$POLICY_LIST"

if (( DRIFT == 0 )); then
    info "none — the buckets, keys and policies match buckets.conf"
else
    red "
$DRIFT item(s) above do not match buckets.conf. Nothing was changed. An
undeclared or extra key may still work and 'make test' does not cover it. To
clean up, see 'Remove a data product or a reader' in docs/guide.md.
"
fi

step "Result"
mc ls "$ALIAS"

green "
Bootstrap complete. Every data product bucket is versioned, private, and has
only the keys its layout calls for: a no-delete producer for internal/ and
external/, and a read-only key for external/ per declared consumer.

Verify least privilege actually holds:   make test
"
