#!/usr/bin/env bash
# ABOUTME: Ordered GKE teardown. Releases the load balancers and disks the cluster owns, then destroys.
# ABOUTME: The GCP counterpart of provision/destroy.sh; `terraform destroy` alone leaks the same way.
#
# In-cluster controllers create GCP resources Terraform does not know about: GKE's service
# controller creates forwarding rules, backend services and k8s-* firewall rules for every
# LoadBalancer Service, and the PD CSI driver creates disks. Destroying the network underneath them
# fails on the firewall rules, or completes and leaves the disks billing. So: delete the workloads,
# wait for GKE to release what they held, then destroy.
set -euo pipefail

GCP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="labels.workshop=packt"

tf_out() { terraform -chdir="${GCP_DIR}" output -raw "$1" 2>/dev/null || true; }
PROJECT="$(tf_out project_id)"; PROJECT="${PROJECT:-${PROJECT_ID:-${CLOUDSDK_CORE_PROJECT:-}}}"
NETWORK="$(tf_out network_name)"
if [ -z "${PROJECT}" ]; then
    echo "ERROR: no terraform output and no PROJECT_ID set; cannot tell which project to clean." >&2
    exit 2
fi

echo "Teardown, project ${PROJECT}, network ${NETWORK:-unknown}."
echo

# --- 1. Applications, so finalizers prune the workloads holding load balancers ---------------
if kubectl version >/dev/null 2>&1; then
    ctx="$(kubectl config current-context)"
    if [[ "${ctx}" != gke_"${PROJECT}"_* ]]; then
        echo "ERROR: kubectl context '${ctx}' is not a GKE cluster in ${PROJECT}. Refusing." >&2
        exit 2
    fi
    echo "[1/5] Deleting ArgoCD Applications and waiting for pruning..."
    kubectl delete applications -n argocd --all --ignore-not-found --timeout=10m || true

    echo "[2/5] Deleting PersistentVolumeClaims so the CSI driver releases its disks..."
    kubectl delete pvc --all --all-namespaces --ignore-not-found --timeout=10m || true

    echo "      Waiting up to 5 minutes for LoadBalancer Services and their forwarding rules..."
    for i in $(seq 1 30); do
        svc="$(kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c . || true)"
        rules=0
        if [ -n "${NETWORK}" ]; then
            rules="$(gcloud compute forwarding-rules list --project "${PROJECT}" \
                --filter="network~/${NETWORK}\$" --format='value(name)' 2>/dev/null | grep -c . || true)"
        fi
        if [ "${svc}" = "0" ] && [ "${rules}" = "0" ]; then echo "      released."; break; fi
        printf '      still %s Service(s), %s forwarding rule(s), %ds elapsed\r' "${svc}" "${rules}" "$((i * 10))"
        sleep 10
    done
    echo
else
    echo "[1/5] kubectl cannot reach the cluster; skipping Application and PVC cleanup."
    echo "[2/5] skipped."
    echo "      If the cluster was already gone this is fine. The label sweep at the end still runs."
fi

# --- 3. Confirm no disks are left unattached --------------------------------------------------
echo "[3/5] Checking for disks the CSI driver left behind..."
orphan_disks="$(gcloud compute disks list --project "${PROJECT}" \
    --filter="${LABEL} AND -users:*" --format='value(name,zone.basename())' 2>/dev/null || true)"
if [ -n "${orphan_disks}" ]; then
    echo "      unattached disks labelled workshop=packt:"
    printf '%s\n' "${orphan_disks}" | sed 's/^/        /'
    echo "      they are reported, not deleted. Remove them yourself once you are sure."
else
    echo "      none."
fi

# --- 4. Destroy -------------------------------------------------------------------------------
echo "[4/5] terraform destroy..."
terraform -chdir="${GCP_DIR}" destroy -auto-approve

# --- 5. Sweep, report rather than delete ------------------------------------------------------
echo "[5/5] Sweeping for anything still labelled workshop=packt or left on the network..."
leftovers="$(
    gcloud compute disks list --project "${PROJECT}" --filter="${LABEL}" \
        --format='value(selfLink.scope(v1))' 2>/dev/null || true
    gcloud container clusters list --project "${PROJECT}" --filter="resourceLabels.workshop=packt" \
        --format='value(selfLink.scope(v1))' 2>/dev/null || true
    if [ -n "${NETWORK}" ]; then
        gcloud compute firewall-rules list --project "${PROJECT}" \
            --filter="network~/${NETWORK}\$" --format='value(selfLink.scope(v1))' 2>/dev/null || true
        gcloud compute networks list --project "${PROJECT}" \
            --filter="name=${NETWORK}" --format='value(selfLink.scope(v1))' 2>/dev/null || true
    fi
)"

if [ -n "${leftovers}" ]; then
    echo
    echo "Resources still present:"
    printf '%s\n' "${leftovers}" | sed 's/^/  /'
    echo
    echo "A firewall rule GKE created for a load balancer blocks the network delete. Remove what is"
    echo "listed, then run this script again."
    exit 1
fi

echo "      nothing left."
echo
echo "Teardown complete."
