# shellcheck shell=bash
# ABOUTME: Decides which cloud this build targets, aws or gcp, for the provisioning scripts.
# ABOUTME: Sourced, not run. One definition, so cluster-facts.sh and seed-gitea.sh cannot disagree.
#
# Order of precedence, first answer wins:
#   1. CLOUD in the environment, aws or gcp. Always honoured.
#   2. The platform-cluster-facts ConfigMap that provision/cluster-facts.sh writes in kube-system.
#   3. The current kubectl context: GKE names contexts gke_<project>_<zone>_<name>, and
#      aws eks update-kubeconfig names them after the cluster ARN.
#   4. Which Terraform state exists: provision/terraform.tfstate (aws) or
#      provision/gcp/terraform.tfstate (gcp). Both present is ambiguous and refused.
#   5. aws, the cloud the book is written against.

resolve_cloud() {
    local repo_root="$1" cloud="${CLOUD:-}" ctx aws_state gcp_state

    if [[ -z "${cloud}" ]] && kubectl version >/dev/null 2>&1; then
        cloud="$(kubectl get configmap platform-cluster-facts -n kube-system \
            -o jsonpath='{.data.cloud}' 2>/dev/null || true)"
    fi

    if [[ -z "${cloud}" ]]; then
        ctx="$(kubectl config current-context 2>/dev/null || true)"
        case "${ctx}" in
            gke_*) cloud="gcp" ;;
            arn:aws:eks:*) cloud="aws" ;;
        esac
    fi

    if [[ -z "${cloud}" ]]; then
        aws_state="${repo_root}/provision/terraform.tfstate"
        gcp_state="${repo_root}/provision/gcp/terraform.tfstate"
        if [[ -f "${aws_state}" && -f "${gcp_state}" ]]; then
            echo "ERROR: Terraform state exists for both clouds. Set CLOUD=aws or CLOUD=gcp." >&2
            return 2
        elif [[ -f "${gcp_state}" ]]; then
            cloud="gcp"
        fi
    fi

    cloud="${cloud:-aws}"
    case "${cloud}" in
        aws|gcp) printf '%s\n' "${cloud}" ;;
        *) echo "ERROR: CLOUD must be aws or gcp, got '${cloud}'." >&2; return 2 ;;
    esac
}
