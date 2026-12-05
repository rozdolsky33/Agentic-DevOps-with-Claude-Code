# ABOUTME: Asserts every Terraform root (provision/ for aws, provision/gcp/) pins modules exactly.
# ABOUTME: A range lets a module float past the provider the lock file pins, and init fails.
#
# The provider lock file pins providers. It does not pin modules. So a module constrained
# with a range such as "~> 21.0" resolves to whatever is newest on the day someone runs
# terraform init, and that newer module can require a newer provider than the lock allows.
#
# That is exactly what happened here. The eks module was constrained "~> 21.0". When the module
# was proven on a live cluster it resolved to 21.24.0, alongside the aws provider 6.55.0 the lock
# records. Later the same constraint resolved to 21.26.0, which requires aws >= 6.59, and every
# fresh terraform init failed on the first command a reader runs. Nothing in the repository had
# changed. The pins are now the exact versions that ran against a live cluster.
import os
import re

import pytest

from conftest import REPO_ROOT

# One Terraform root per cloud. Each carries its own provider lock, because each has its own providers.
ROOTS = {
    "aws": os.path.join(REPO_ROOT, "provision"),
    "gcp": os.path.join(REPO_ROOT, "provision", "gcp"),
}

MODULE = re.compile(r'module\s+"([^"]+)"\s*\{(.*?)\n\}', re.S)
VERSION = re.compile(r'^\s*version\s*=\s*"([^"]+)"', re.M)
EXACT = re.compile(r"^\d+\.\d+\.\d+$")


def test_the_aws_root_still_uses_modules():
    # The aws root is built from registry modules. Finding none means the parser has gone stale,
    # and every module assertion below would pass on nothing.
    with open(os.path.join(ROOTS["aws"], "main.tf")) as handle:
        assert MODULE.findall(handle.read()), "no module blocks found in provision/main.tf"


@pytest.mark.parametrize("cloud", sorted(ROOTS))
def test_every_module_is_pinned_exactly(cloud):
    # The gcp root uses plain resources and no modules today. If one is added, it is held to the
    # same rule.
    with open(os.path.join(ROOTS[cloud], "main.tf")) as handle:
        text = handle.read()

    loose = {}
    for name, body in MODULE.findall(text):
        m = VERSION.search(body)
        if not m:
            loose[name] = "(no version)"
        elif not EXACT.match(m.group(1)):
            loose[name] = m.group(1)

    assert not loose, (
        f"{cloud}: modules not pinned to an exact version: "
        + ", ".join(f"{k} = {v}" for k, v in sorted(loose.items()))
        + ". A range floats past the provider the lock pins and terraform init fails."
    )


@pytest.mark.parametrize("cloud", sorted(ROOTS))
def test_the_provider_lock_is_committed(cloud):
    # Without the lock the provider floats as well, which is the same failure one layer down.
    lock = os.path.join(ROOTS[cloud], ".terraform.lock.hcl")
    assert os.path.exists(lock), f"{os.path.relpath(lock, REPO_ROOT)} must be committed"


def test_gcp_cluster_can_be_destroyed():
    # The google provider defaults deletion_protection to true, and terraform destroy then refuses.
    # This cluster is meant to be destroyed at the end of every sitting.
    with open(os.path.join(ROOTS["gcp"], "main.tf")) as handle:
        assert re.search(r"^\s*deletion_protection\s*=\s*false", handle.read(), re.M)


def test_gcp_project_id_has_no_default():
    # A project id is a cloud resource identifier and never belongs in this repository.
    with open(os.path.join(ROOTS["gcp"], "main.tf")) as handle:
        block = re.search(r'variable "project_id"\s*\{(.*?)\n\}', handle.read(), re.S)
    assert block and "default" not in re.sub(r"#.*", "", block.group(1))
