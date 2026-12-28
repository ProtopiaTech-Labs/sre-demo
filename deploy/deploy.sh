#!/usr/bin/env bash
# Installs the shop into $NAMESPACE: chart from deploy/chart.env, values from
# deploy/values.yaml and deploy/values.sre-demo.yaml, images from deploy/images.yaml
# plus deploy/images.branch.yaml (written by deploy/build.sh), feature flags from
# src/flagd/demo.flagd.json.
#
# Rollout marker: Deployment rollout-marker carries the deployed commit in its pod
# template, so every deploy with a new commit and every `helm rollback` changes that one
# template. Holmes Operator's TriggeredHealthCheck selects only the marker: one check
# per deploy or rollback, however many services it rolls (its cooldown is per
# Deployment and would skip the rollback check). The chart's values schema lists its
# components, so deploy/chart.sh adds the marker to that list.
#
# Env: NAMESPACE, GIT_SHA. Requires helm, jq and a kubeconfig for that namespace.
set -euo pipefail
: "${NAMESPACE:?}" "${GIT_SHA:?}"
# Chart with this repository's flags and the marker in its schema.
source deploy/chart.sh

extra=()
[ -f deploy/images.branch.yaml ] && extra+=(-f deploy/images.branch.yaml)

# service.namespace of this copy: opentelemetry-demo-<namespace>, the same value as OTEL_RESOURCE_ATTRIBUTES in
# deploy/values.yaml. The chart puts resource.opentelemetry.io/service.namespace: otel-demo on every component's
# pod and does not template podAnnotations, so the annotation is replaced here for each component of the chart
# (as in the SRE lab's deploy.sh, which this file replaces in the demo). The platform uses it for whatever has no
# value of its own: pod logs of valkey or postgresql, the scrape of flagd. The rollout marker is not in the chart's
# values.yaml (deploy/values.sre-demo.yaml adds it) and gets the same value for its pod logs.
ns_annotation=()
for c in rollout-marker $(awk '/^components:/{f=1; next} f && /^[^ #]/{f=0} f && /^  [a-z][a-z0-9-]*:/{sub(":", "", $1); print $1}' \
        "$CHART_DIR/values.yaml"); do
    ns_annotation+=(--set-string "components.$c.podAnnotations.resource\.opentelemetry\.io/service\.namespace=opentelemetry-demo-$NAMESPACE")
done
[ ${#ns_annotation[@]} -gt 1 ] || { echo "no components found in the chart's values.yaml" >&2; exit 1; }

# The repository is the source of truth: --force-conflicts takes back fields
# changed by hand (kubectl set env/edit), which server-side apply would refuse.
helm upgrade --install "$RELEASE_NAME" "$CHART_DIR" \
    --namespace "$NAMESPACE" \
    -f deploy/values.yaml -f deploy/values.sre-demo.yaml -f deploy/images.yaml "${extra[@]}" \
    --set-string "components.flagd.podAnnotations.sre-lab/flags-sha=$FLAGS_SHA" \
    --set-string "components.rollout-marker.podAnnotations.sre-demo/deploy-sha=${GIT_SHA:0:12}" \
    "${ns_annotation[@]}" \
    --server-side=true --force-conflicts \
    --history-max 10 --wait --timeout 15m

kubectl get pods -n "$NAMESPACE" -o wide
