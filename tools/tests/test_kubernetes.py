from pathlib import Path

import pytest
import yaml

COMPONENTS = Path(__file__).parents[2] / "kubernetes" / "components"


def documents():
    # A ResourceSet's inputs are a substitution, so its templates are no use as YAML, and aren't read here
    return [d for f in COMPONENTS.glob("*/*.yaml") for d in yaml.safe_load_all(f.read_text()) if d]


OBJECTS = documents()
NAMESPACES = [d for d in OBJECTS if d["kind"] == "Namespace"]


def in_namespace(kind, namespace):
    return [d for d in OBJECTS if d["kind"] == kind and d["metadata"].get("namespace") == namespace]


@pytest.mark.parametrize("namespace", NAMESPACES, ids=lambda d: d["metadata"]["name"])
def test_a_namespace_is_held_to_a_standard(namespace):
    name = namespace["metadata"]["name"]
    assert "pod-security.kubernetes.io/enforce" in namespace["metadata"]["labels"]

    default = [a for a in in_namespace("ServiceAccount", name) if a["metadata"]["name"] == "default"]
    assert [a["automountServiceAccountToken"] for a in default] == [False]

    # Talos's and Flux's: components/system-namespaces says why
    if name not in ("kube-system", "flux-system"):
        assert in_namespace("ResourceQuota", name)
