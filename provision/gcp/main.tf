# ABOUTME: Terraform for the single GKE cluster, the GCP alternative to provision/main.tf (EKS).
# ABOUTME: One n2-standard-8, private nodes behind Cloud NAT, zonal. Apply, build, destroy.
#
# The platform above this layer is identical on both clouds. What differs is captured in
# docs/reference/decisions.md, D22: no load balancer controller to install (GKE ships one), the PD
# CSI driver instead of EBS CSI, and Workload Identity Federation instead of EKS Pod Identity.

terraform {
  required_version = ">= 1.10"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  # GCP labels are lowercase. Every labelable resource carries workshop=packt, and the
  # pd-balanced StorageClass labels the disks the PD CSI driver creates the same way, so one
  # label filter finds the whole footprint at teardown, including what Terraform does not own.
  default_labels = {
    workshop   = "packt"
    project    = "packt-agentic-devops"
    purpose    = "agentic-devops-book"
    managed-by = "terraform"
    ephemeral  = "true"
  }
}

variable "project_id" {
  type = string
  # No default on purpose. A project id is a cloud resource identifier and never belongs in this
  # repository. Set it in provision/gcp/terraform.tfvars, which is gitignored.
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "zone" {
  type = string
  # Zonal, not regional: one control plane, one node, and GKE's free tier credit covers the
  # management fee of one zonal cluster per billing account. Defaults to the region's "-a" zone.
  default = null
}

variable "name" {
  type = string
  # Becomes the cluster name and the prefix of the network, router and node service account.
  # Also what EXPECTED_CONTEXT matches against: GKE names the context gke_<project>_<zone>_<name>.
  default = "agentic-devops"
}

variable "master_authorized_cidrs" {
  type = list(string)
  # The Kubernetes API endpoint is public so you can reach it from your workstation. It still
  # requires authentication. Narrow this to your own address if the cluster will outlive a sitting.
  default = ["0.0.0.0/0"]
}

variable "kubernetes_version" {
  type = string
  # Same floor as the EKS build (tests/test_phase_0_preflight.py, MIN_MINOR). GKE accepts a minor
  # prefix here and picks the newest patch the release channel offers.
  default = "1.35"
}

variable "machine_type" {
  type = string
  # 8 vCPU, 32 GiB, the same shape as the EKS build's t3.2xlarge. N2, not E2: E2 can land on AMD
  # hosts without AVX-512, and the CPU vLLM image is built for an Intel x86 host.
  default = "n2-standard-8"
}

locals {
  zone = coalesce(var.zone, "${var.region}-a")
}

# --- APIs ----------------------------------------------------------------------------------------
# Left enabled on destroy: disabling an API other things in the project may use is not this
# module's call.
resource "google_project_service" "apis" {
  for_each           = toset(["compute.googleapis.com", "container.googleapis.com"])
  service            = each.value
  disable_on_destroy = false
}

# --- Network -------------------------------------------------------------------------------------
# Mirrors the EKS VPC: nodes on a private range, one NAT for egress (images come from ghcr.io).
resource "google_compute_network" "vpc" {
  name                    = "${var.name}-vpc"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "nodes" {
  name                     = "${var.name}-nodes"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = "10.0.0.0/20"
  private_ip_google_access = true

  # VPC-native ranges. 110 pods per node needs a /24 per node out of the pod range.
  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.16.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.32.0.0/20"
  }
}

resource "google_compute_router" "nat" {
  name    = "${var.name}-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "${var.name}-nat"
  router                             = google_compute_router.nat.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# --- Node identity -------------------------------------------------------------------------------
# The Compute Engine default service account carries Editor on the project. Nodes get a dedicated
# account with only the role GKE nodes need to write logs and metrics.
resource "google_service_account" "nodes" {
  account_id   = "${var.name}-nodes"
  display_name = "GKE nodes for ${var.name}"
  depends_on   = [google_project_service.apis]
}

resource "google_project_iam_member" "nodes" {
  project = var.project_id
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.nodes.email}"
}

# --- Cluster -------------------------------------------------------------------------------------
resource "google_container_cluster" "platform" {
  name     = var.name
  location = local.zone

  # The provider defaults this to true, which makes terraform destroy refuse. This cluster is
  # meant to be destroyed at the end of every sitting.
  deletion_protection = false

  # The default pool cannot be sized or labelled the way the one below is. Create, then drop it.
  remove_default_node_pool = true
  initial_node_count       = 1

  min_master_version = var.kubernetes_version
  release_channel {
    channel = "REGULAR"
  }

  network         = google_compute_network.vpc.id
  subnetwork      = google_compute_subnetwork.nodes.id
  networking_mode = "VPC_NATIVE"
  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  # Private nodes, public authenticated endpoint: the same posture as the EKS build.
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
  }
  master_authorized_networks_config {
    dynamic "cidr_blocks" {
      for_each = var.master_authorized_cidrs
      content {
        cidr_block   = cidr_blocks.value
        display_name = "workstation"
      }
    }
  }

  # Legacy datapath, no NetworkPolicy enforcement. The EKS build runs the VPC CNI without its
  # network policy agent, so the demo-apps NetworkPolicies are declared but not enforced there.
  # Dataplane V2 would enforce them here, and the two clouds would behave differently mid-book.
  datapath_provider = "LEGACY_DATAPATH"

  # The platform installs the Gateway API CRDs itself (2-ai-plane/gateway-api, pinned). GKE's
  # managed Gateway API would install its own copy of the same CRDs and fight ArgoCD over them.
  gateway_api_config {
    channel = "CHANNEL_DISABLED"
  }

  # Workload Identity Federation is the GKE counterpart of EKS Pod Identity. Nothing in the
  # platform calls a GCP API today: GKE's own load balancer and PD CSI integrations need no
  # in-cluster identity. It is on so a component that later needs one does not require a rebuild.
  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  addons_config {
    http_load_balancing {
      disabled = false
    }
    gce_persistent_disk_csi_driver_config {
      enabled = true
    }
  }

  # The platform brings its own observability plane. Keep GKE's to system components and leave
  # Google Managed Prometheus off, so neither competes with it for the single node.
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    managed_prometheus {
      enabled = false
    }
  }

  depends_on = [google_project_service.apis, google_compute_router_nat.nat]
}

resource "google_container_node_pool" "default" {
  name       = "default"
  cluster    = google_container_cluster.platform.id
  location   = local.zone
  node_count = 1

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type = var.machine_type
    image_type   = "COS_CONTAINERD"
    # Sized as the EKS root volume is, for the same reason: ~30 GB of images, the baked vLLM
    # image dominating, kept below the kubelet image-GC threshold. See provision/main.tf.
    disk_size_gb = 50
    disk_type    = "pd-balanced"

    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }
  }
}

output "cluster_name" {
  value = google_container_cluster.platform.name
}

output "project_id" {
  value = var.project_id
}

output "region" {
  value = var.region
}

output "zone" {
  value = local.zone
}

# destroy.sh reads this to find forwarding rules and firewall rules the cluster created.
output "network_name" {
  value = google_compute_network.vpc.name
}

output "update_kubeconfig" {
  value = "gcloud container clusters get-credentials ${google_container_cluster.platform.name} --zone ${local.zone} --project ${var.project_id}"
}
