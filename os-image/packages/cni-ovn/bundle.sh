#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Builds the ovn-kubernetes chart and image for the nvke-cni-ovn-<stream> debs
# from the ovn-kubernetes repository and commit the lock names: stream 2.4.2
# comes from dsx-ai-factory/ovn-kubernetes, stream 2.4.99 from
# odacremolbap/ovn-kubernetes.
#
# Usage: bundle.sh --version 2.4.2 --dist DIR --lock-dir DIR --crane PATH
#                  [--arch amd64] [--write-lock]
#
# Env: OVN_KUBERNETES_REF is the tag, branch or commit --write-lock locks
#      (default v<version>, the release tag). OVN_KUBERNETES_REPO is the GitHub
#      repository --write-lock locks (default dsx-ai-factory/ovn-kubernetes); a
#      build reads the repository from the lock and fails if this names another.
#      OVN_UBUNTU_BASE_IMAGE overrides the public Ubuntu runtime base. The
#      source owns the Go builder. OCI_BIN picks docker.
#
# The lock and archive handling is ../cni-common/bundle-lib.sh.

set -euo pipefail

CNI=cni-ovn
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../cni-common/bundle-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../cni-common/bundle-lib.sh"

parse_bundle_args "$@"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  die "--version must be a chart version such as 2.4.2, got ${VERSION}"

# Chart tags are named after the stream, and the image is tagged with the
# commit, so a lock bump is what changes the image the pods ask for.
IMAGE_REPO="localhost/nvke/ovnkube"
# The registry-less prefix values-nke.yaml hands the chart. The agent's
# registry override swaps the host and keeps the rest (ovnImageRepository).
IMAGE_PREFIX="${IMAGE_REPO%/*}"
# Base images are pinned by index digest, so a moved tag cannot change the build.
UBUNTU_BASE_IMAGE="${OVN_UBUNTU_BASE_IMAGE:-docker.io/library/ubuntu:24.04@sha256:534baea6a22c03a63003dbc8dbe78fe34bc0d7e595d9a9dc9834884ff530eb55}"

# --write-lock resolves the ref to a commit, the one place a moving ref is read,
# and records the repository it came from. A build fetches the commit the lock
# names from the repository the lock names, so one invocation can build streams
# locked to different repositories.
if [[ "$WRITE_LOCK" == true ]]; then
  REPO="${OVN_KUBERNETES_REPO:-dsx-ai-factory/ovn-kubernetes}"
  REF="${OVN_KUBERNETES_REF:-v${VERSION}}"
else
  [[ -f "$LOCK" ]] || die "${LOCK} not found; run 'make lock' first"
  source_lines="$(awk '$1 == "source" { n++ } END { print n + 0 }' "$LOCK")"
  [[ "$source_lines" == 1 ]] || die "${LOCK} must have one source line, has ${source_lines}"
  REPO="$(awk '$1 == "source" { print $2; exit }' "$LOCK")"
  [[ -z "${OVN_KUBERNETES_REPO:-}" || "$OVN_KUBERNETES_REPO" == "$REPO" ]] ||
    die "OVN_KUBERNETES_REPO is ${OVN_KUBERNETES_REPO} but ${LOCK} pins ${REPO}; unset it to build from the lock"
  REF="$(lock_value source "$REPO")"
  [[ -n "$REF" ]] || die "${LOCK} has no source line for ${REPO}; run 'make lock' first"
  [[ "$REF" =~ ^[0-9a-f]{40}$ ]] || die "${LOCK} source commit for ${REPO} must be a full sha, got '${REF}'"
fi
SOURCE_URL="https://github.com/${REPO}.git"
command -v git >/dev/null 2>&1 || die "git is required to fetch the ${REPO} source"

# One shallow fetch of that ref. git checks every object against its hash, so the
# lock pins the commit and its tree: no checksum of a generated archive, whose
# bytes GitHub may re-encode, and no api.github.com call, which is rate-limited.
src_git="${WORK}/src.git"
git init -q --bare "$src_git"
retry "git fetch ${REF} from ${REPO}" git -C "$src_git" fetch -q --depth 1 "$SOURCE_URL" "$REF"
COMMIT="$(git -C "$src_git" rev-parse 'FETCH_HEAD^{commit}')"
TREE="$(git -C "$src_git" rev-parse 'FETCH_HEAD^{tree}')"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "${REPO} ${REF} did not resolve to a commit, got '${COMMIT}'"
if [[ "$WRITE_LOCK" == false ]]; then
  [[ "$COMMIT" == "$REF" ]] || die "${REPO} served ${COMMIT} for ${REF}"
  want_tree="$(lock_value tree "$REPO")"
  [[ -n "$want_tree" ]] || die "${LOCK} has no tree line for ${REPO}; run 'make lock' first"
  [[ "$TREE" == "$want_tree" ]] || die "${REPO} ${COMMIT} has tree ${TREE}, the lock pins ${want_tree}"
fi

# Both arches must pin one repository and commit: the chart's image tag is the
# commit, and an arch whose lock differs would ship a chart that asks for an image
# the other arch lacks. The other lock's source line is compared whatever
# repository it names, so a lock moved to another repository is caught too.
other_arch=amd64
[[ "$ARCH" == amd64 ]] && other_arch=arm64
other_lock="${LOCK_DIR}/${other_arch}/${VERSION}.lock"
if [[ -f "$other_lock" ]]; then
  other_source="$(awk '$1 == "source" { print $2, $3; exit }' "$other_lock")"
  if [[ -n "$other_source" && "$other_source" != "${REPO} ${COMMIT}" ]]; then
    if [[ "$WRITE_LOCK" == true ]]; then
      echo "${CNI}: note: ${other_arch} pins ${other_source}; lock it too with OVN_KUBERNETES_REPO=${REPO} OVN_KUBERNETES_REF=${COMMIT}" >&2
    else
      die "${ARCH} pins ${REPO} ${COMMIT} but ${other_arch} pins ${other_source}; run make lock for both with one OVN_KUBERNETES_REPO and OVN_KUBERNETES_REF"
    fi
  fi
fi
SOURCE_LINES+=("source ${REPO} ${COMMIT}" "tree ${REPO} ${TREE}")
IMAGE_TAG="${COMMIT:0:12}"
IMAGE_REF="${IMAGE_REPO}:${IMAGE_TAG}"

# The chart is a directory of the source tree; the fork publishes no chart repo.
# git archive gives every file the commit's time, as a GitHub tarball does, so
# the staged tree does not depend on when it was fetched. The image copies its
# file modes from this tree, so they are fixed too, not left to the builder's
# user and umask: GNU tar keeps archive modes by default only for root.
src="${WORK}/src"
mkdir -p "$src"
git -C "$src_git" -c tar.umask=0022 archive --format=tar "$COMMIT" |
  tar -x --no-same-owner --same-permissions -C "$src"
chart_src="${src}/charts/ovn-kubernetes"
[[ -f "${chart_src}/Chart.yaml" ]] || die "${REPO} ${COMMIT} has no charts/ovn-kubernetes/Chart.yaml"
grep -qx "version: ${VERSION}" "${chart_src}/Chart.yaml" ||
  die "${REPO} ${COMMIT} is not chart version ${VERSION}"
dockerfile="${src}/dist/images/Dockerfile.ubuntu.nv"
[[ -f "$dockerfile" ]] || die "${REPO} ${COMMIT} has no dist/images/Dockerfile.ubuntu.nv"

# A recipe with an ovn-files-source stage compiles OVN from the ovn-org/ovn commit
# it pins (ARG OVN_GITREF, on branch-26.09). Its libovsdb models need the 26.09
# NB and SB schemas, which no Ubuntu package ships, and its schema check fails a
# uca build. Older commits, such as the 2.4.2 stream's, have no such stage and
# keep the Ubuntu Cloud Archive's OVN 26.03.
if grep -Eq '^FROM[[:space:]]+[^[:space:]]+[[:space:]]+[Aa][Ss][[:space:]]+ovn-files-source[[:space:]]*$' "$dockerfile"; then
  ovn_source=source
  ovn_gitref="$(sed -n 's/^ARG OVN_GITREF=\([0-9a-f]\{40\}\)$/\1/p' "$dockerfile")"
  [[ "$ovn_gitref" =~ ^[0-9a-f]{40}$ ]] ||
    die "${REPO} ${COMMIT} builds OVN from source but its recipe pins no single full OVN_GITREF commit"
  echo "${CNI}: building OVN from ovn-org/ovn ${ovn_gitref}, pinned by ${REPO} ${COMMIT:0:12}" >&2
else
  ovn_source=uca
fi

mkdir -p "${STAGE}/charts"
cp -R "$chart_src" "${STAGE}/charts/ovn-kubernetes"

# The fork's scale stream (2.4.99) adds chart values whose defaults keep today's
# behaviour. A chart that has them gets them set for a 10003-node cluster; the
# 2.4.2 chart has none, and its values-nke.yaml stays as it was.
# - transitSwitchRemoteFlood false keeps remote nodes' transit ports out of OVN's
#   flood flows, which pass OpenFlow's 64 KB limit at about 680 nodes. It needs
#   OVN 26.03.3 or later, or any 26.09, and enableMulticast false; the chart
#   enforces the latter.
# - icRemoteNodeBatchInterval 60 and icRemoteNodeBatchSize 500 make every node
#   write the remote nodes queued over 60 s, or as soon as 500 are queued, in one
#   NB and one SB transaction, so a join wave costs about one OVN recompute a
#   minute instead of one or more per node. A new node becomes reachable up to
#   60 s later. At 10003 nodes a northd recompute is projected at 21-81 s, and a
#   shorter window would leave northd no idle time.
# - podInformerSkipHostNetwork true stops ovnkube-controller watching host-network
#   pods, every node's ovnkube-node among them.
# They apply at cluster create, and no cluster setting overrides them: the NVKE
# controller sends the agent only global.registry. Changing one means new debs, or
# an edit to the ovnkube-config ConfigMap or the ovnkube-node DaemonSet, and either
# way every ovnkube-node pod restarts to take it. Turning the remote flood off on a
# running cluster also rewrites every remote transit port in every zone.
# The chart's northd backoff (ovnkubeSingleNodeZoneNbdb.northdBackoffIntervalMs)
# is left at its default, 0, and the helm check below keeps it there. After each
# run northd waits min(last run, cap) before the next, and that wait also holds
# back new local pod ports. While northd recomputes back to back in a join wave,
# a new port waits up to two run times plus min(run time, cap) plus an
# ovn-controller recompute, and CNI ADD gives up after 120 s. Run 004 measured
# runs of 15-57 s at 7003 nodes, so a cap near the run time fails pod sandboxes;
# OVN recommends a cap under 500 ms.
scale_values=0
for key in transitSwitchRemoteFlood icRemoteNodeBatchInterval icRemoteNodeBatchSize podInformerSkipHostNetwork; do
  if grep -q "^  ${key}:" "${chart_src}/values.yaml"; then
    scale_values=$((scale_values + 1))
  fi
done
# Whole lines, newlines included, spliced into the heredoc below; empty, they
# leave the file exactly as before.
scale_global=""
case "$scale_values" in
  0) ;;
  4)
    [[ "$ovn_source" == source ]] ||
      die "${REPO} ${COMMIT} has the scale values but its recipe has no ovn-files-source stage; its libovsdb models are generated from the OVN 26.09 schemas, which a uca OVN does not match"
    scale_global='  transitSwitchRemoteFlood: false
  icRemoteNodeBatchInterval: 60
  icRemoteNodeBatchSize: 500
  podInformerSkipHostNetwork: true
'
    ;;
  *) die "${REPO} ${COMMIT} has ${scale_values} of the 4 scale values values-nke.yaml sets; re-check them against its chart" ;;
esac

# NVKE's overrides, not the fork's; ovnHelmChartStaged in agent/internal/agent/cni.go
# keys on this file. OVS runs on the host (checkHostOpenVSwitchReady), so the
# ovs-node subchart is tagged off. Every enabled component runs the one
# ovnkube image, so each names it by prefix and tag. The chart's helper adds
# the prefix to a registry-less repository such as "ovnkube".
# Enabled by the chart's default tags. A new image key in the fork renders a
# registry pull; the helm check below catches it at build time.
# Pod hostPort is on (docs/features/hostport.md in the fork). It needs shared
# gateway mode; the agent turns it off on container nodes, which run local.
cat >"${STAGE}/charts/ovn-kubernetes/values-nke.yaml" <<EOF
tags:
  ovs-node: false
global:
  imageRepositoryPrefix: ${IMAGE_PREFIX}
  useImageDigest: false
  enablePodHostPort: true
${scale_global}ovnkube-control-plane:
  ovnkubeControlPlane:
    image:
      tag: "${IMAGE_TAG}"
ovnkube-single-node-zone:
  ovnkubeSingleNodeZone:
    image:
      tag: "${IMAGE_TAG}"
  ovnkubeSingleNodeZoneNbdb:
    image:
      tag: "${IMAGE_TAG}"
  ovnkubeSingleNodeZoneSbdb:
    image:
      tag: "${IMAGE_TAG}"
  ovnkubeSingleNodeZoneNorthd:
    image:
      tag: "${IMAGE_TAG}"
  ovnkubeSingleNodeZoneOvnHost:
    image:
      tag: "${IMAGE_TAG}"
EOF

# Isolated clusters only: their control-plane hosts register no Node, so
# cluster-manager runs on workers. The agent adds this file when InstallCNI says
# the cluster is isolated. Helm replaces the nodeSelectorTerms list rather than
# merging it. The anti-affinity restates the subchart default so an upstream
# change cannot put both replicas on one worker. Above one replica the subchart
# renders a PodDisruptionBudget.
cat >"${STAGE}/charts/ovn-kubernetes/values-nvke-isolated.yaml" <<'EOF'
ovnkube-control-plane:
  replicas: 2
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
        - matchExpressions:
          - key: node-role.kubernetes.io/control-plane
            operator: DoesNotExist
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchExpressions:
          - key: name
            operator: In
            values:
            - ovnkube-control-plane
        topologyKey: kubernetes.io/hostname
EOF

# The embedded image is the only one the node can run without a registry, so a
# rendered image that is not it is a defect to catch here, not at cluster create.
# A chart with the scale values must render: without helm, nothing checks they
# reach ovnkube.conf or that the northd backoff stays 0.
if [[ -n "$scale_global" ]] && ! command -v helm >/dev/null 2>&1; then
  die "helm is required to check the scale values in the rendered chart; install helm and run again"
fi
if command -v helm >/dev/null 2>&1; then
  manifest="$(helm template ovn "${STAGE}/charts/ovn-kubernetes" \
    -f "${STAGE}/charts/ovn-kubernetes/values.yaml" -f "${STAGE}/charts/ovn-kubernetes/values-nke.yaml" \
    --set k8sAPIServer=https://127.0.0.1:6443 --set-string podNetwork=10.244.0.0/16/24 \
    --set serviceNetwork=10.96.0.0/16 --set global.corednsClusterIP=10.96.0.10)"
  rendered="$(awk '$1 == "image:" { print $2 }' <<<"$manifest" | sort -u)"
  [[ "$rendered" == "$IMAGE_REF" ]] ||
    die "the chart renders images other than ${IMAGE_REF}: ${rendered//$'\n'/ }"
  grep -A1 'name: OVNKUBE_POD_HOST_PORT_ENABLE' <<<"$manifest" | grep -q 'value: "true"' ||
    die "the chart does not enable pod hostPort; check global.enablePodHostPort"
  if [[ -n "$scale_global" ]]; then
    for want in 'transit-remote-flood=false' 'ic-remote-node-batch-interval=60' 'ic-remote-node-batch-size=500' \
      'pod-informer-skip-host-network = true'; do
      grep -qE "^[[:space:]]*${want}[[:space:]]*$" <<<"$manifest" ||
        die "the chart does not write '${want}' to ovnkube.conf; check the scale values in values-nke.yaml"
    done
    grep -A1 'name: OVN_NORTHD_BACKOFF_INTERVAL' <<<"$manifest" | grep -q 'value: "0"' ||
      die "the chart sets a northd backoff; keep ovnkubeSingleNodeZoneNbdb.northdBackoffIntervalMs at 0 (see above)"
  fi

  # A values key the chart does not read is silently ignored, as one subchart's
  # affinity key was on 1.4.0, so check the isolated render took each value.
  isolated_manifest="$(helm template ovn "${STAGE}/charts/ovn-kubernetes" \
    -f "${STAGE}/charts/ovn-kubernetes/values.yaml" -f "${STAGE}/charts/ovn-kubernetes/values-nke.yaml" \
    -f "${STAGE}/charts/ovn-kubernetes/values-nvke-isolated.yaml" \
    --set k8sAPIServer=https://127.0.0.1:6443 --set-string podNetwork=10.244.0.0/16/24 \
    --set serviceNetwork=10.96.0.0/16 --set global.corednsClusterIP=10.96.0.10)"
  # The ovnkube-control-plane Deployment's document; other components carry affinities too.
  cluster_manager="$(awk '
    function emit() { if (doc ~ /\nkind: Deployment\n/ && doc ~ /\n  name: ovnkube-control-plane\n/) printf "%s\n", doc }
    /^---$/ { emit(); doc = ""; next }
    { doc = doc "\n" $0 }
    END { emit() }' <<<"$isolated_manifest")"
  [[ -n "$cluster_manager" ]] ||
    die "the isolated render has no ovnkube-control-plane Deployment"
  grep -qx '  replicas: 2' <<<"$cluster_manager" ||
    die "the isolated render does not run 2 cluster-manager replicas; check ovnkube-control-plane.replicas"
  grep -qE '^ +operator: DoesNotExist$' <<<"$cluster_manager" ||
    die "the isolated render does not keep cluster-manager off control-plane Nodes; check ovnkube-control-plane.affinity"
  grep -q '^  name: ovnkube-control-plane-pdb$' <<<"$isolated_manifest" ||
    die "the isolated render has no cluster-manager PodDisruptionBudget"
else
  echo "${CNI}: note: helm not found; skipped checking that the chart renders only ${IMAGE_REF}" >&2
fi

# nfpm's `type: tree` copies modes and mtimes from the source files.
find "${STAGE}/charts" -type d -exec chmod 0755 {} +
find "${STAGE}/charts" -type f -exec chmod 0644 {} +
find "${STAGE}/charts" -exec touch -d '2026-01-01 00:00:00Z' {} +

# The kubectl in the image tracks the Kubernetes the controller is built against.
kubectl_minor="$(awk '/^[[:space:]]*k8s.io\/kubernetes v/ { v = substr($2, 2); split(v, p, "."); print p[1] "." p[2]; exit }' \
  "${src}/go-controller/go.mod")"
[[ -n "$kubectl_minor" ]] || die "no k8s.io/kubernetes in ${REPO} go-controller/go.mod"

# The readiness script's last check resolves google.com or cloudflare.com through
# CoreDNS, and the chart cannot change the names, so a node without internet DNS is
# never Ready and a template change then deletes every ovnkube-node pod at once.
# The API service name still proves CoreDNS answers and needs no egress. Remove once
# the fork exposes EXTERNAL_DNS_NAMES in the chart.
readiness="${src}/dist/images/ovnkube-node-readiness-check.sh"
public_names="dns_names=\${EXTERNAL_DNS_NAMES:-\"google.com cloudflare.com\"}"
grep -qxF "$public_names" "$readiness" ||
  die "${REPO} dist/images/ovnkube-node-readiness-check.sh no longer defaults to google.com cloudflare.com; re-check the probe patch"
sed -i "s|^${public_names}\$|dns_names=\${EXTERNAL_DNS_NAMES:-\"kubernetes.default.svc.cluster.local\"}|" "$readiness"

# BASE_IMAGE below is an ARG, so the build-arg redirects it. The recipe's builder
# stages are literal FROM lines that no build-arg can reach, and the builder
# resolves those itself -- so without this a mirrored build still pulls them from
# registry-1.docker.io and dies on its rate limit, which is what took out every
# e2e lane at once. Rewrites the host only; the digests are untouched.
mirror_dockerfile_bases "$dockerfile"

# Use the NVIDIA recipe with public DOCA OVS (its installer requires noble) and
# OVN from the source the recipe supports, chosen above.
build_image "$src" "$dockerfile" "$IMAGE_REF" \
  --build-arg "BASE_IMAGE=$(image_transport_ref "${UBUNTU_BASE_IMAGE}")" \
  --build-arg "OVS_SOURCE=doca" \
  --build-arg "OVN_SOURCE=${ovn_source}" \
  --build-arg "K8S_VER=v${kubectl_minor}"
repack_archive
finish_bundle
