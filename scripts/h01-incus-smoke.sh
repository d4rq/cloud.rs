#!/usr/bin/env bash
# Standalone Cloud.rs H01 smoke test. Never targets a remote Incus daemon.
set -Eeuo pipefail

usage() {
    cat <<'HELP'
Usage: bash scripts/h01-incus-smoke.sh --image REMOTE:ALIAS --network NAME --pool NAME [--project NAME] [--wait SECONDS] [--create-timeout SECONDS] [--reconcile-timeout SECONDS] [--run]
Without --run this only prints the plan; it makes no Incus calls.
--run creates, checks and deletes one disposable Ubuntu VM on local:.
Create timeout (including image import): 600s by default. Ownership reconciliation after an uncertain create: 60s.
HELP
}
fail() { printf 'H01: %s\n' "$*" >&2; exit 1; }

image='' network='' pool='' project=default wait_seconds=240 create_timeout=600 reconcile_timeout=60 run=0
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --run) run=1; shift ;;
        --image|--network|--pool|--project|--wait|--create-timeout|--reconcile-timeout)
            arg=$1
            if (($# < 2)) || [[ "$2" == -* ]]; then fail "missing value for $arg"; fi
            case "$arg" in
                --image) image=$2 ;;
                --network) network=$2 ;;
                --pool) pool=$2 ;;
                --project) project=$2 ;;
                --wait) wait_seconds=$2 ;;
                --create-timeout) create_timeout=$2 ;;
                --reconcile-timeout) reconcile_timeout=$2 ;;
            esac
            shift 2 ;;
        *) fail "unknown flag: $1" ;;
    esac
done

[[ "$image" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*:[a-zA-Z0-9][a-zA-Z0-9_./-]*$ ]] ||
    fail '--image must be an explicit Incus REMOTE:ALIAS for Ubuntu cloud'
for item in "$network" "$pool" "$project"; do
    [[ "$item" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] ||
        fail 'provide valid --network, --pool and --project names'
done
[[ "$wait_seconds" =~ ^[1-9][0-9]{0,3}$ ]] && ((wait_seconds <= 1800)) ||
    fail '--wait must be 1–1800 seconds'

[[ "$create_timeout" =~ ^[1-9][0-9]{0,3}$ ]] && ((create_timeout <= 3600)) ||
    fail '--create-timeout must be 1–3600 seconds'
[[ "$reconcile_timeout" =~ ^[1-9][0-9]{0,3}$ ]] && ((reconcile_timeout <= 1800)) ||
    fail '--reconcile-timeout must be 1–1800 seconds'

printf 'H01 plan: daemon=local: project=%s image=%s network=%s pool=%s ssh-wait=%ss create-timeout=%ss reconcile-timeout=%ss\n' \
    "$project" "$image" "$network" "$pool" "$wait_seconds" "$create_timeout" "$reconcile_timeout"
if (( ! run )); then
    printf 'DRY RUN: no Incus calls; add --run only on the intended test host.\n'
    exit 0
fi

for bin in incus jq ssh ssh-keygen timeout mktemp readlink; do
    command -v "$bin" >/dev/null || fail "missing executable: $bin"
done
[[ -c /dev/kvm ]] || fail '/dev/kvm missing; real KVM is required'
read -r token </proc/sys/kernel/random/uuid
[[ "$token" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || fail 'could not generate run ID'
name="cloudrs-h01-$token"
vm="local:$name"
marker='user.cloud-rs.h01-token'
tmp=$(mktemp -d)
attempted=0
create_pending=0
stage='preflight'

ic_for() {
    local limit=$1
    shift
    timeout --kill-after=1s "${limit}s" incus --force-local --project "$project" "$@"
}
ic() { ic_for 90 "$@"; }

probe_owner() {
    local deadline=$((SECONDS + reconcile_timeout)) left limit owned
    if (( ! create_pending )); then
        if ic_for 5 config get "$vm" "$marker" 2>>"$tmp/cleanup.log"; then return 0; fi
        return 1
    fi

    printf 'H01 cleanup: create result uncertain; checking ownership for up to %ss.\n' "$reconcile_timeout" >&2
    while ((SECONDS < deadline)); do
        left=$((deadline - SECONDS))
        limit=$((left < 5 ? left : 5))
        owned=$(ic_for "$limit" config get "$vm" "$marker" 2>>"$tmp/cleanup.log") || owned=''
        if [[ -n "$owned" ]]; then
            # Return a mismatched nonempty marker too: cleanup must stop immediately.
            printf '%s\n' "$owned"
            return 0
        fi
        if ((SECONDS < deadline)); then sleep 1; fi
    done
    return 1
}

cleanup() {
    local rc=$? owned
    trap - EXIT INT TERM
    if (( rc != 0 )); then printf 'H01 did not pass: stage=%s instance=%s\n' "$stage" "$vm" >&2; fi
    if ((attempted)); then
        owned=$(probe_owner) || owned=''
        if [[ "$name" == "cloudrs-h01-$token" && "$owned" == "$token" ]]; then
            if ic delete "$vm" --force; then
                printf 'H01 cleanup: deleted owned VM %s\n' "$vm"
            else
                printf 'H01 cleanup failed: inspect %s in project %s (expected marker %s)\n' "$vm" "$project" "$token" >&2
                ((rc != 0)) || rc=1
            fi
        else
            printf 'H01 cleanup skipped: no matching ownership marker for %s in project %s (expected %s).\n' "$vm" "$project" "$token" >&2
            if [[ -n "$owned" ]]; then
                printf 'H01: a different marker was observed. Do not remove that VM.\n' >&2
            elif ((create_pending)); then
                printf 'H01: Incus may finish asynchronously and the VM may appear later. Recheck that exact instance and project, and only remove it if the ownership marker matches.\n' >&2
            fi
            ((rc != 0)) || rc=1
        fi
    fi
    rm -rf -- "$tmp"
    if ((rc == 0)); then printf 'H01 PASS: KVM evidence, keyed SSH, and cleanup verified.\n'; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Listing first distinguishes "no VM" from inaccessible or misconfigured Incus.
existing=$(ic list local: "^$name$" --format json) || fail 'cannot access local Incus'
jq -e --arg name "$name" 'type == "array" and all(.[]; .name != $name)' \
    <<<"$existing" >/dev/null || fail 'instance name already exists or Incus returned unexpected JSON'

ssh-keygen -q -t ed25519 -N '' -C "$name" -f "$tmp/id_ed25519"
read -r public_key <"$tmp/id_ed25519.pub"
cloud_config=$(printf '#cloud-config\nhostname: %s\nssh_pwauth: false\nssh_authorized_keys:\n  - %s\n' "$name" "$public_key")

stage='create'
attempted=1
create_pending=1
printf 'H01 creating %s; expected ownership marker: %s\n' "$vm" "$token"
if ic_for "$create_timeout" init "$image" "$vm" --vm --network "$network" --storage "$pool" \
    --config "$marker=$token" --config "cloud-init.user-data=$cloud_config" \
    --config limits.cpu=2 --config limits.memory=2GiB; then
    create_pending=0
else
    rc=$?
    printf 'H01 init did not confirm success (exit %s); reconciling ownership before cleanup.\n' "$rc" >&2
    exit "$rc"
fi
[[ $(ic config get "$vm" "$marker") == "$token" ]] || fail 'new VM ownership could not be verified'

stage='start'
ic start "$vm"

stage='guest SSH'
deadline=$((SECONDS + wait_seconds))
kvm_proof=0
until ((SECONDS >= deadline)); do
    instances=$(ic list local: "^$name$" --format json) || fail 'could not read VM state from Incus'
    vm_state=$(jq -ce --arg name "$name" '[.[] | select(.name == $name and .type == "virtual-machine")] | if length == 1 then .[0] else error("unexpected instance") end' \
        <<<"$instances") || fail 'could not identify exactly one matching virtual machine'

    if (( ! kvm_proof )); then
        pid=$(jq -r '.state.pid // 0' <<<"$vm_state")
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            for fd in "/proc/$pid/fd/"*; do
                target=$(readlink "$fd" 2>/dev/null) || continue
                case "$target" in
                    'anon_inode:kvm-vm'|'anon_inode:[kvm-vm]')
                        kvm_proof=1
                        printf 'H01 KVM: QEMU PID %s has a kvm-vm file descriptor.\n' "$pid"
                        break ;;
                esac
            done
        fi
    fi

    ip=$(jq -r '[.state.network.eth0.addresses[]? | select(.family == "inet" and .scope == "global") | .address][0] // empty' \
        <<<"$vm_state")
    if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        if result=$(timeout --kill-after=2s 10s ssh -F /dev/null \
            -o BatchMode=yes -o ConnectTimeout=3 -o IdentitiesOnly=yes \
            -o IdentityAgent=none -o PreferredAuthentications=publickey \
            -o StrictHostKeyChecking=accept-new -o GlobalKnownHostsFile=/dev/null \
            -o "UserKnownHostsFile=$tmp/known_hosts" -i "$tmp/id_ed25519" \
            "ubuntu@$ip" 'cloud-init status --wait >/dev/null && hostname' \
            2>"$tmp/ssh.log") && [[ "$result" == "$name" ]]; then
            printf 'H01 SSH: ubuntu@%s authenticated by the generated key; cloud-init finished; hostname=%s\n' "$ip" "$result"
            if (( ! kvm_proof )); then
                stage='KVM evidence'
                fail 'SSH passed but QEMU kvm-vm fd could not be verified; see H01 docs'
            fi
            stage='cleanup'
            exit 0
        fi
    fi
    sleep 2
done

if [[ -s "$tmp/ssh.log" ]]; then tail -n 8 "$tmp/ssh.log" >&2; fi
fail 'timed out waiting for eth0 IPv4, cloud-init and expected SSH hostname'
