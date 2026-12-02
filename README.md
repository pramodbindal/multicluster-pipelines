# multicluster-pipelines

Running [Tekton](https://tekton.dev/) PipelineRuns across multiple clusters with
[Kueue](https://kueue.sigs.k8s.io/) and MultiKueue, on OpenShift.

A hub cluster admits `PipelineRun` workloads and dispatches them to spoke
clusters based on available quota, so pipeline execution can be spread across a
fleet instead of being pinned to one cluster.

## Repository layout

| Path | Contents |
| --- | --- |
| `chapter-1/configuration/` | Bootstrap: a Tekton pipeline that provisions clusters, installs the MultiKueue operators, and configures the hub and spokes. |
| `chapter-2/sample/` | A minimal `PipelineRun` used to verify that a workload is admitted and executed. |
| `chapter-3/` | Kueue resources for the hub (`hub.yaml`) and spokes (`spoke.yaml`, `prod-spoke.yaml`), plus sample PipelineRuns per queue. |

### chapter-1

| File | Purpose |
| --- | --- |
| `openshift-setup.sh` | Host-side setup for the OpenShift clusters. |
| `pipeline/pipeline.yaml` | Pipeline wiring the tasks below together. |
| `pipelinerun/pipelinerun.yaml` | Entry point that runs the setup pipeline. |
| `tasks/task-provision-cluster.yaml` | Provisions a cluster. |
| `tasks/task-configure-cluster.yaml` | Applies baseline cluster configuration. |
| `tasks/task-install-multikueue-operators.yaml` | Installs the Kueue / MultiKueue operators. |
| `tasks/task-multikueue-hub.yaml` | Configures the cluster as a MultiKueue hub. |
| `tasks/task-multikueue-spoke.yaml` | Configures the cluster as a MultiKueue spoke. |

### chapter-3

`hub.yaml` defines the `ClusterQueue` and flavors on the hub, including a
`tekton.dev/pipelineruns` resource used to cap concurrent runs. `spoke.yaml`
defines the `pipelines-queue` `LocalQueue` that the OpenShift Pipelines
operator uses by default, pointing at the spoke's `ClusterQueue`.

Samples under `chapter-3/samples/` target the production, development, and hub
queues respectively.

## Usage

Apply the chapters in order against the relevant clusters, then submit a sample
PipelineRun:

```sh
oc apply -f chapter-3/hub.yaml      # on the hub cluster
oc apply -f chapter-3/spoke.yaml    # on each spoke cluster
oc create -f chapter-2/sample/00-pipelinerun.yaml
```

## License

Apache License 2.0 — see [LICENSE](LICENSE).
