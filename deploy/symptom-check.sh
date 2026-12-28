#!/usr/bin/env bash
# Does this change remove what the user sees? Runs the shop's cart and checkout path twice in
# Docker, once with the changed services built from <base ref> and once from the working tree, sends
# both the same traffic (what the alerts count: POST /api/cart and POST /api/checkout) and
# compares errors and latency. No cluster, no credentials. Workflow Symptom check runs it on
# pull requests with the label `fix`; locally: deploy/symptom-check.sh origin/main
#
# Prints Markdown. Exit code 1 when the symptom is still there after the change.
# A symptom that needs the cluster (its load, limits, network or data) does not show up
# here: the result is then "not reproduced", which says nothing about the fix.
#
# Env: SERVICES  changed services (default deploy/changed-services.sh <base ref>)
#      USERS     simulated users per version, default 80
# Requires: docker with compose v2, git, python3.
set -euo pipefail
base="${1:?base ref}"
users="${USERS:-80}"
# Everything the two requests touch; the rest of the shop is not started.
path_services=(valkey-cart flagd kafka cart product-catalog currency quote shipping email payment checkout frontend)
# Unchanged services: the upstream release this repository is based on.
upstream=ghcr.io/open-telemetry/demo
upstream_version=2.1.3

mapfile -t changed < <(if [ -n "${SERVICES:-}" ]; then tr ' ' '\n' <<<"$SERVICES"; else deploy/changed-services.sh "$base"; fi)
tested=()
for s in "${changed[@]}"; do
    [[ " ${path_services[*]} " == *" $s "* ]] && tested+=("$s")
done
if [ "${#tested[@]}" -eq 0 ]; then
    echo "The change touches no service on the cart and checkout path: nothing to compare."
    exit 0
fi

work=$(mktemp -d)
root=$PWD
project=symptom
cleanup() {
    docker compose -p "$project" down -v --remove-orphans >/dev/null 2>&1 || true
    git worktree remove --force "$work/base" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
git worktree add -q --detach "$work/base" "$(git merge-base HEAD "$base")"

# override <version>: images of this version, one published port, no fixed container names.
override() {
    echo "services:"
    local s
    for s in "${path_services[@]}"; do
        echo "  $s:"
        echo "    container_name: $project-$s"
        # No collector here: an exporter waiting for one blocks single-threaded services (quote).
        case "$s" in valkey-cart|flagd|kafka) ;; *)
            printf '    environment:\n      OTEL_SDK_DISABLED: "true"\n'
            printf '      OTEL_%s_EXPORTER: none\n' TRACES METRICS LOGS ;;
        esac
        case " ${tested[*]} " in
            *" $s "*) echo "    image: $project/$s:$1" ;;
            *) case "$s" in valkey-cart|flagd) ;; *) echo "    image: $upstream:$upstream_version-$s" ;; esac ;;
        esac
        [ "$s" != frontend ] || printf '    ports: !override\n      - "127.0.0.1:18080:8080"\n'
    done
}

run() { # run <version> <source dir>
    local dir=$2 log="$work/$1.log"
    override "$1" > "$work/$1.yml"
    local compose=(docker compose -p "$project" --project-directory "$dir" -f "$dir/docker-compose.yml" -f "$work/$1.yml")
    if ! { "${compose[@]}" build "${tested[@]}" && "${compose[@]}" up -d --no-deps "${path_services[@]}"; } >"$log" 2>&1; then
        tail -n 40 "$log" >&2
        echo "The $1 version does not build or start (log in the workflow)." >&2
        return 1
    fi
    python3 "$root/deploy/symptom-traffic.py" http://127.0.0.1:18080 "$users" > "$work/$1.json" || {
        "${compose[@]}" ps -a >&2
        "${compose[@]}" logs --tail 30 "${tested[@]}" frontend >&2
        return 1
    }
    "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1
}

run before "$work/base"
run after "$root"
python3 "$root/deploy/symptom-traffic.py" --compare "$work/before.json" "$work/after.json" "${tested[*]}"
