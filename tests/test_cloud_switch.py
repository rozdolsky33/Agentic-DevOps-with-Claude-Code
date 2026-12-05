# ABOUTME: Proves provision/cluster-facts.sh shapes one platform/ for gcp, then back for aws.
# ABOUTME: Runs the real script against a throwaway copy of the repo, with no cluster reachable.
#
# Switching clouds is: copy the reference, run cluster-facts.sh with CLOUD set, commit, push. The
# script removes the AWS Load Balancer Controller Application for gcp (it would crash-loop on GKE)
# and restores and substitutes it for aws. A regression here does not error on a cluster: on gcp it
# leaves a Degraded Application, on aws it leaves no load balancer controller at all.
import os
import shutil
import subprocess

import pytest

from conftest import REPO_ROOT

LBC = os.path.join("1-foundation", "aws-load-balancer-controller", "application.yaml")


@pytest.fixture
def repo(tmp_path):
    """A minimal repo: provision/ scripts plus a working copy made from the reference build."""
    root = tmp_path / "repo"
    shutil.copytree(os.path.join(REPO_ROOT, "provision"), root / "provision",
                    ignore=shutil.ignore_patterns(".terraform", "*.tfstate*", "*.tfvars"))
    shutil.copytree(os.path.join(REPO_ROOT, "solution"), root / "solution")
    shutil.copytree(root / "solution" / "platform", root / "platform")
    return root


def _facts(root, **env):
    # KUBECONFIG at a file that does not exist: the script must never reach a real cluster from a
    # test, and must work when it cannot reach one at all.
    full = {
        "PATH": os.environ["PATH"],
        "HOME": str(root),
        "KUBECONFIG": str(root / "no-such-kubeconfig"),
        **env,
    }
    return subprocess.run(["bash", str(root / "provision" / "cluster-facts.sh")],
                          env=full, capture_output=True, text=True, timeout=60)


def test_gcp_removes_the_aws_load_balancer_controller(repo):
    res = _facts(repo, CLOUD="gcp", CLUSTER_NAME="demo", PROJECT_ID="example-project",
                 ZONE="us-central1-a")
    assert res.returncode == 0, res.stdout + res.stderr
    assert not (repo / "platform" / LBC).exists()
    # The reference build is never touched.
    assert (repo / "solution" / "platform" / LBC).exists()


def test_aws_substitutes_the_cluster_facts(repo):
    res = _facts(repo, CLOUD="aws", CLUSTER_NAME="demo", VPC_ID="vpc-example", REGION="us-west-2")
    assert res.returncode == 0, res.stdout + res.stderr
    body = (repo / "platform" / LBC).read_text()
    assert "clusterName: demo" in body and "vpcId: vpc-example" in body
    # The reference build keeps its placeholders.
    assert "REPLACE_WITH_CLUSTER_NAME" in (repo / "solution" / "platform" / LBC).read_text()


def test_switching_gcp_then_aws_restores_the_controller(repo):
    assert _facts(repo, CLOUD="gcp", CLUSTER_NAME="demo", PROJECT_ID="example-project",
                  ZONE="us-central1-a").returncode == 0
    res = _facts(repo, CLOUD="aws", CLUSTER_NAME="demo", VPC_ID="vpc-example", REGION="us-west-2")
    assert res.returncode == 0, res.stdout + res.stderr
    body = (repo / "platform" / LBC).read_text()
    assert "region: us-west-2" in body
    assert "REPLACE_WITH_" not in "".join(
        line for line in body.splitlines() if not line.lstrip().startswith("#"))


def test_an_unknown_cloud_is_refused(repo):
    res = _facts(repo, CLOUD="azure")
    assert res.returncode != 0
    assert "CLOUD must be aws or gcp" in res.stderr
