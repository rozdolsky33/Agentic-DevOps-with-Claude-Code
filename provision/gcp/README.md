# Provisioning the cluster on GCP

The GCP alternative to the EKS build in `provision/`. Terraform creates a VPC network with Cloud
NAT, a zonal GKE Standard cluster with private nodes, and one node pool of one node. Everything
above the cluster, the whole platform under `platform/`, is the same tree on both clouds.
`docs/reference/decisions.md`, D22, records what differs and why.

The book is written against EKS. Where a chapter shows an AWS command, the GCP equivalent is in
the table at the end of this file.

Read the cost section before you run anything.

## What this costs

Approximate, us-central1 on-demand, list prices as of December 2026. These are not measured from
a billing export; check the [Google Cloud pricing calculator](https://cloud.google.com/products/calculator)
for current rates in your region.

| Line item | Rate | Per day |
|---|---|---|
| GKE cluster management fee | $0.10/hr, offset by the free tier credit for one zonal cluster | $0 to $2.40 |
| 1 x n2-standard-8 node | ~$0.39/hr | ~$9.30 |
| Cloud NAT | ~$0.0014/hr per VM plus $0.045/GB | ~$0.03 plus data |
| 50 GB pd-balanced boot disk | ~$0.007/hr | ~$0.16 |
| Platform PVCs (~60 GB pd-balanced) | ~$0.008/hr | ~$0.20 |
| Internal load balancer forwarding rules, one per Gateway | ~$0.025/hr each | ~$0.60 to $1.20 |

**Roughly $0.45 to $0.55 an hour, depending on whether the free tier credit applies. About $11 to
$13 a day.** The node is most of it. Nothing bills meaningfully while the cluster is gone, which
is what `./provision/gcp/destroy.sh` is for.

Set a budget alert on the billing account before you start. Billing data lags by hours, so it is a
smoke alarm, not a circuit breaker.

## Before you start

- A GCP project with billing enabled, and permission to create networks, GKE clusters, service
  accounts and project IAM bindings in it. Owner on a project of your own is the simple case.
- Terraform 1.10 or newer, the gcloud CLI with the `gke-gcloud-auth-plugin` component, kubectl,
  helm, git, jq.
- Credentials for Terraform: `gcloud auth application-default login`.
- **Quota.** One n2-standard-8 is 8 N2 vCPUs in the region. New projects and free trial accounts
  can sit at or below that. Check "N2 CPUs" and "CPUs (all regions)" on the Quotas page first,
  because an increase can take a day.

## Provision

```bash
gcloud config get-value project                   # confirm which project you are in
cp provision/gcp/terraform.tfvars.example provision/gcp/terraform.tfvars   # set project_id
terraform -chdir=provision/gcp init
terraform -chdir=provision/gcp apply              # about 10 minutes
```

Then point kubectl at it and export what the tests read:

```bash
export KUBECONFIG="/tmp/$(terraform -chdir=provision/gcp output -raw cluster_name).kubeconfig"
$(terraform -chdir=provision/gcp output -raw update_kubeconfig)
export KUBECONFIG_FILE="${KUBECONFIG}"
export EXPECTED_CONTEXT="$(terraform -chdir=provision/gcp output -raw cluster_name)"
```

The first line keeps the GKE credentials out of `~/.kube/config`, so an existing EKS context
there is never the one a mutating command lands on by accident.

Confirm the node allows 110 pods. GKE Standard does by default, so there is no prefix delegation
step to check as there is on EKS:

```bash
kubectl get node -o jsonpath='{.items[0].status.allocatable.pods}'
```

## Build the platform

The same steps as the EKS build, with `CLOUD=gcp`:

```bash
cp -a solution/platform/. platform/               # or let the agent generate platform/
CLOUD=gcp ./provision/cluster-facts.sh            # shapes platform/ for gcp
git add platform && git commit -m "Platform working copy for gcp"
helm install argo-cd ...                          # see solution/platform/0-bootstrap/README.md
./provision/seed-gitea.sh                         # reads the cloud from the cluster
```

`cluster-facts.sh` detects GKE from the kubectl context, so `CLOUD=gcp` is a safeguard rather
than a requirement. On gcp it removes the AWS Load Balancer Controller Application from
`platform/` and records `cloud=gcp` in the `platform-cluster-facts` ConfigMap. `seed-gitea.sh`
reads that and installs the `pd-balanced` StorageClass instead of `gp3`.

## Switching between clouds

`platform/` is shaped for one cloud at a time, because it is shaped for one cluster at a time. To
move it to the other cloud, point kubectl at the other cluster and re-run `cluster-facts.sh` with
the other `CLOUD`. Going to gcp removes the AWS controller; coming back to aws restores it from
`solution/` and substitutes the cluster facts. Commit, then push with
`./provision/push-to-cluster.sh`.

Both clusters can exist at once. Keep their kubeconfigs in separate files and set
`KUBECONFIG` explicitly before each command. `provision/destroy.sh` refuses to run against a GKE
context, and `provision/gcp/destroy.sh` refuses anything that is not a GKE cluster in its own
project.

## Keep the state file

The `terraform.tfstate` in this directory is gitignored, and it is the only thing that can cleanly
destroy what was created. If you lose it, find the footprint by label: every resource this
module creates, and every disk the platform's PVCs create, carries `workshop=packt`.

## Tear down

```bash
./provision/gcp/destroy.sh
```

The same order as on AWS, for the same reason. GKE creates forwarding rules and firewall rules
for each LoadBalancer Service, and the PD CSI driver creates disks, none of which Terraform owns.
A firewall rule left on the network blocks the network delete. The script deletes the ArgoCD
Applications and the PVCs first, waits for GKE to release the load balancers, destroys, then
reports anything still labelled `workshop=packt` or attached to the network rather than deleting
it silently.

## AWS to GCP, for the commands in the book

| In the book (EKS) | On GKE |
|---|---|
| `terraform -chdir=provision ...` | `terraform -chdir=provision/gcp ...` |
| `aws eks update-kubeconfig ...` | the `update_kubeconfig` output, a `gcloud container clusters get-credentials` command |
| `aws sts get-caller-identity` | `gcloud config get-value project` |
| AWS Load Balancer Controller Application | none; GKE's built-in controller provisions the Gateways' internal load balancers |
| `gp3` StorageClass, EBS CSI driver | `pd-balanced` StorageClass, PD CSI driver (enabled by Terraform) |
| EKS Pod Identity | Workload Identity Federation for GKE, enabled, unused by the platform today |
| `./provision/destroy.sh` | `./provision/gcp/destroy.sh` |
