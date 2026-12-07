# hub

**Cluster-scoped** manifests applied to the hub by `hack/hub-setup.sh`.

Currently empty of manifests: the hub's `ClusterQueue`
(`pipelines-multicluster-kueue`) is created by the pipelines operator, not by
this repo. Drop any other cluster-scoped hub resources here and they get
applied automatically.

Namespaces and `LocalQueue`s do **not** belong here — they are namespace-level
and have to exist on the hub *and* every spoke, so `hack/onboard-namespace.sh`
creates them on both sides instead.

Note the hub and spoke `ClusterQueue` names differ: the hub's comes from the
operator, the spoke's from `../spoke/20-clusterqueue.yaml`.

The script runs `oc apply -f` against this directory, so only `.yaml`, `.yml`
and `.json` files are picked up — this README is ignored. If the directory
holds no manifests, the script says so and moves on.

Override the location with `HUB_DIR=/some/other/path`.
