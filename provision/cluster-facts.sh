#!/usr/bin/env bash
# ABOUTME: Shapes the working copy under platform/ for this cluster: its cloud, name, network, region.
# ABOUTME: Reads terraform outputs, falls back to the cloud's API, and refuses to touch solution/.
#
# Run once after `terraform apply` and after you have a platform/ directory, in either order.
# It is idempotent, so re-run it whenever you regenerate platform/ or switch clouds.
#
# Two clouds, one platform tree (docs/reference/decisions.md, D22). The cloud comes from
# CLOUD=aws|gcp or is detected, see provision/lib/cloud.sh. What changes per cloud:
#   aws  substitutes cluster name, VPC id and region into the AWS Load Balancer Controller
#        Application, restoring that Application from solution/ if a gcp run removed it.
#   gcp  removes the AWS Load Balancer Controller Application. GKE provisions load balancers
#        itself, and the AWS controller on GKE would crash-loop and stay Degraded forever.
#
# solution/ is the reference build and keeps its placeholders on purpose. Substituting there
# would bake one cluster's identity into the answer key, which is what
# tests/test_platform_contract.py asserts against.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROVISION_DIR="${REPO_ROOT}/provision"
TARGET="${REPO_ROOT}/platform"
LBC_REL="1-foundation/aws-load-balancer-controller"

# shellcheck source=provision/lib/cloud.sh
source "${PROVISION_DIR}/lib/cloud.sh"

if [ ! -d "${TARGET}" ]; then
    cat >&2 <<EOF
ERROR: ${TARGET} does not exist.

platform/ is your working copy: the tree your agent builds, and the one ArgoCD reads once
you push it. Either let the agent generate it, or start from the reference:

    cp -a solution/platform/. platform/

Then run this script again.
EOF
    exit 2
fi

CLOUD="$(resolve_cloud "${REPO_ROOT}")"
echo "Cloud: ${CLOUD}"

# Records the facts in the cluster, so anything that needs them later (seed-gitea.sh first among
# them) reads them from there rather than from a state file. Arguments are key=value pairs.
write_facts_configmap() {
    if ! kubectl version >/dev/null 2>&1; then
        echo "kubectl cannot reach a cluster; skipping the ConfigMap and shaping files only."
        return 0
    fi
    echo "Writing the platform-cluster-facts ConfigMap..."
    local args=() kv
    for kv in "$@"; do args+=("--from-literal=${kv}"); done
    kubectl create configmap platform-cluster-facts --namespace kube-system "${args[@]}" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# Highest priority everywhere below: values you pass in. Useful when you are working against a
# cluster someone else created, or when you already know them and want no cloud API round trip.

shape_for_gcp() {
    local gcp_dir="${PROVISION_DIR}/gcp" ctx
    CLUSTER_NAME="${CLUSTER_NAME:-}"; PROJECT_ID="${PROJECT_ID:-}"; ZONE="${ZONE:-}"

    if [ -z "${CLUSTER_NAME}" ] && [ -f "${gcp_dir}/terraform.tfstate" ] \
            && command -v terraform >/dev/null 2>&1; then
        echo "Reading cluster facts from terraform outputs..."
        CLUSTER_NAME="$(terraform -chdir="${gcp_dir}" output -raw cluster_name 2>/dev/null || true)"
        PROJECT_ID="$(terraform -chdir="${gcp_dir}" output -raw project_id 2>/dev/null || true)"
        ZONE="$(terraform -chdir="${gcp_dir}" output -raw zone 2>/dev/null || true)"
    fi
    if [ -z "${CLUSTER_NAME}" ]; then
        # gke_<project>_<zone>_<name>. Project ids and zones carry no underscore, so this splits.
        ctx="$(kubectl config current-context 2>/dev/null || true)"
        if [[ "${ctx}" == gke_*_*_* ]]; then
            echo "No terraform state; reading cluster facts from the kubectl context."
            IFS=_ read -r _ PROJECT_ID ZONE CLUSTER_NAME <<<"${ctx}"
        fi
    fi

    local pair
    for pair in "cluster name:${CLUSTER_NAME}" "project:${PROJECT_ID}" "zone:${ZONE}"; do
        if [ -z "${pair#*:}" ]; then
            echo "ERROR: could not resolve the ${pair%%:*}. Set CLUSTER_NAME, PROJECT_ID and ZONE." >&2
            exit 1
        fi
    done
    echo "  cluster name : ${CLUSTER_NAME}"
    echo "  project      : ${PROJECT_ID}"
    echo "  zone         : ${ZONE}"

    write_facts_configmap "cloud=gcp" "clusterName=${CLUSTER_NAME}" \
        "project=${PROJECT_ID}" "zone=${ZONE}"

    if [ -d "${TARGET}/${LBC_REL}" ]; then
        echo "Removing ${LBC_REL} from platform/: GKE provisions load balancers itself."
        rm -rf "${TARGET:?}/${LBC_REL}"
    fi
}

shape_for_aws() {
    CLUSTER_NAME="${CLUSTER_NAME:-}"; VPC_ID="${VPC_ID:-}"; REGION="${REGION:-}"

    # Terraform knows all three. Fall back to the AWS API for anyone working from someone else's
    # cluster, or who has lost their state file.
    if [ -n "${CLUSTER_NAME}" ] && [ -n "${VPC_ID}" ] && [ -n "${REGION}" ]; then
        echo "Using the cluster facts already set in the environment."
    elif [ -f "${PROVISION_DIR}/terraform.tfstate" ] && command -v terraform >/dev/null 2>&1; then
        echo "Reading cluster facts from terraform outputs..."
        CLUSTER_NAME="$(terraform -chdir="${PROVISION_DIR}" output -raw cluster_name 2>/dev/null || true)"
        VPC_ID="$(terraform -chdir="${PROVISION_DIR}" output -raw vpc_id 2>/dev/null || true)"
        REGION="$(terraform -chdir="${PROVISION_DIR}" output -raw region 2>/dev/null || true)"
    fi

    if [ -z "${CLUSTER_NAME}" ]; then
        echo "No terraform state; falling back to the AWS API."
        CLUSTER_NAME="${CLUSTER_NAME:-${EXPECTED_CONTEXT:-}}"
        if [ -z "${CLUSTER_NAME}" ]; then
            echo "ERROR: set EXPECTED_CONTEXT to your cluster name, or run this from a tree with terraform state." >&2
            exit 2
        fi
        REGION="${REGION:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}"
        if [ -z "${REGION}" ]; then
            echo "ERROR: set AWS_REGION so the cluster can be described." >&2
            exit 2
        fi
        VPC_ID="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${REGION}" \
            --query 'cluster.resourcesVpcConfig.vpcId' --output text)"
    fi

    local pair
    for pair in "cluster name:${CLUSTER_NAME}" "VPC id:${VPC_ID}" "region:${REGION}"; do
        if [ -z "${pair#*:}" ]; then
            echo "ERROR: could not resolve the ${pair%%:*}." >&2
            exit 1
        fi
    done
    echo "  cluster name : ${CLUSTER_NAME}"
    echo "  VPC id       : ${VPC_ID}"
    echo "  region       : ${REGION}"

    # The AWS Load Balancer Controller manifest cites this ConfigMap by name.
    write_facts_configmap "cloud=aws" "clusterName=${CLUSTER_NAME}" \
        "vpcId=${VPC_ID}" "region=${REGION}"

    if [ ! -d "${TARGET}/${LBC_REL}" ]; then
        echo "Restoring ${LBC_REL} from solution/: this working copy was last shaped for gcp."
        mkdir -p "${TARGET}/${LBC_REL}"
        cp -a "${REPO_ROOT}/solution/platform/${LBC_REL}/." "${TARGET}/${LBC_REL}/"
    fi

    echo "Substituting into ${TARGET}..."
    local file
    while IFS= read -r -d '' file; do
        sed -i.bak \
            -e "s|REPLACE_WITH_CLUSTER_NAME|${CLUSTER_NAME}|g" \
            -e "s|REPLACE_WITH_VPC_ID|${VPC_ID}|g" \
            -e "s|REPLACE_WITH_REGION|${REGION}|g" \
            "${file}" && rm -f "${file}.bak"
    done < <(grep -rl --null --include='*.yaml' --include='*.yml' 'REPLACE_WITH_' "${TARGET}" 2>/dev/null || true)
}

case "${CLOUD}" in
    aws) shape_for_aws ;;
    gcp) shape_for_gcp ;;
esac

# --- Verify, loudly ----------------------------------------------------------------------------
# An unsubstituted placeholder leaves the Application Degraded forever, and the sync reports
# success while it happens. Fail here instead.
#
# A placeholder is a token on a live line of a manifest. Comments that mention one while
# explaining a past bug, and the generated service's own contract test, which carries the prefix
# in the regex it uses to detect placeholders, are neither. Matching them stopped this script on
# every real working copy.
if remaining="$(grep -rnE --include='*.yaml' --include='*.yml' 'REPLACE_WITH_[A-Z_]+' "${TARGET}" 2>/dev/null \
        | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"; then
    echo >&2
    echo "ERROR: placeholders survived substitution:" >&2
    echo "${remaining}" >&2
    exit 1
fi

echo "Done. platform/ is shaped for ${CLOUD} and no placeholders remain."
