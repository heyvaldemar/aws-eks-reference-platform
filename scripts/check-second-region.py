#!/usr/bin/env python3
"""check-second-region.py - the second region gets the same platform, and its
Karpenter needs no IAM call to launch a node (ADR 14).

Renders the aws-config ApplicationSet with each EKS cluster file, through
render.py's own template and kustomize, and reads the EC2NodeClass that comes
out:

  eks             names a role and no instance profile, as it always has
  eks-region-two  names the instance profile and no role: with spec.role,
                  Karpenter makes a profile itself through IAM, whose control
                  plane is in us-east-1

It also holds the two cluster files together: the same labels, so the same
platform, and every annotation of eks.env present in the second.

Needs python3 with PyYAML and kubectl (for kustomize). No network.
"""
import importlib.util
import os
import sys
import tempfile

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("render", os.path.join(HERE, "render.py"))
render = importlib.util.module_from_spec(spec)
spec.loader.exec_module(render)


def node_class(cluster):
    """The EC2NodeClass Argo CD would apply to this cluster."""
    with open(os.path.join(render.ROOT, "platform", "appsets", "aws-config.yaml"), encoding="utf-8") as f:
        appset = yaml.safe_load(f)
    found = []
    for gen in appset["spec"]["generators"]:
        for params in render.generate(gen, cluster):
            app = render.render_tree(appset["spec"]["template"], params)
            app = {"metadata": app["metadata"], "spec": app["spec"]}
            with tempfile.TemporaryDirectory() as tmp:
                out = render.render_kustomize(app, app["spec"]["source"], tmp)
            found += [d for d in yaml.safe_load_all(out) if d and d.get("kind") == "EC2NodeClass"]
    return found[0]["spec"] if len(found) == 1 else None


def main():
    one, two = render.read_cluster("eks"), render.read_cluster("eks-region-two")
    failures = []

    a, b = one["metadata"]["labels"], two["metadata"]["labels"]
    if a != b:
        differ = sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))
        failures.append("the cluster files give different platforms, labels differ: %s" % ", ".join(differ))
    missing = sorted(set(one["metadata"]["annotations"]) - set(two["metadata"]["annotations"]))
    if missing:
        failures.append("eks-region-two.env lacks annotations of eks.env: %s" % ", ".join(missing))

    if not failures:
        first, second = node_class(one), node_class(two)
        if first is None or second is None:
            failures.append("aws-config does not render exactly one EC2NodeClass for each cluster")
        else:
            role = one["metadata"]["annotations"]["karpenter_node_role"]
            profile = two["metadata"]["annotations"]["karpenter_instance_profile"]
            if first.get("role") != role or "instanceProfile" in first:
                failures.append("region one's EC2NodeClass must name the node role %s and no instance profile" % role)
            if "role" in second:
                failures.append("the second region's EC2NodeClass has spec.role (%s): Karpenter would call IAM" % second["role"])
            if second.get("instanceProfile") != profile:
                failures.append("the second region's EC2NodeClass must name the instance profile %s" % profile)

    for line in failures:
        print("FAIL  " + line)
    if not failures:
        print("second region: the same platform; Karpenter is given an instance profile, region one a role")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
