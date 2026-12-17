# Workload Identity Federation for Multicluster Tekton Pipelines

How Tekton `PipelineRun`s running on OpenShift clusters authenticate to Google
Cloud **without any service account key files**, and how the same `PipelineRun`
YAML keeps working no matter which cluster MultiKueue dispatches it to.

| Section | Topic |
| --- | --- |
| [1](#1-what-workload-identity-federation-is) | What Workload Identity Federation is |
| [2](#2-setting-up-wif-on-gcp) | Setting up WIF on GCP |
| [3](#3-setting-up-wif-on-the-hub) | Setting up WIF on the hub |
| [4](#4-setting-up-wif-on-a-spoke) | Setting up WIF on a spoke |
| [5](#5-one-audience-for-hub-and-every-spoke) | One audience for hub and every spoke |
| [6](#6-troubleshooting) | Troubleshooting |
| [7](#7-known-rough-edges) | Known rough edges |

Reference implementation:

| File | Purpose |
| --- | --- |
| [`hack/setup_wif.sh`](../hack/setup_wif.sh) | Sets up WIF for one cluster. The only script you need. |
| [`pipelines/20-wif-pipelinerun.yaml`](../pipelines/20-wif-pipelinerun.yaml) | A `PipelineRun` that uploads to GCS using the federated identity |

## The short version

One script, run once per cluster:

```bash
./hack/setup_wif.sh ~/kube/hub        # only if the hub runs pipelines
./hack/setup_wif.sh ~/kube/spoke-1    # every spoke, always
./hack/setup_wif.sh ~/kube/spoke-2
```

The cluster name is taken from the kubeconfig, so those become `hub`,
`spoke-1`, `spoke-2`. The kubeconfig can be given three ways — a named flag,
the positional argument, or `$KUBECONFIG` when neither is present:

```bash
./hack/setup_wif.sh --kubeconfig ~/kube/spoke-1
./hack/setup_wif.sh ~/kube/spoke-1
KUBECONFIG=~/kube/spoke-1 ./hack/setup_wif.sh
```

**Every cluster that runs pipelines must be set up.** A cluster GCP has never
seen cannot federate — its tokens are signed by keys GCP holds no copy of. That
applies to the hub exactly as it applies to a spoke: if pipeline steps execute
there, run the script against it. If the hub only admits and dispatches
workloads and never executes them, it does not need it.

The script is idempotent and touches nothing on the cluster except one
ConfigMap. Re-run it whenever a cluster's signing keys change.

Every `PipelineRun` then requests the same audience, everywhere:

```yaml
audience: "multicluster-pipelines-wif"
```

---

## 1. What Workload Identity Federation is

### The problem

The traditional way for a workload outside Google Cloud to call a Google API is
a **service account key**: a JSON file holding a long-lived private key. In a
multicluster CI fleet that file has to be copied to every cluster, mounted into
every build namespace, rotated by hand, and it never expires on its own. One
leaked pipeline log and the key is public.

For ephemeral clusters — created, used, and destroyed — distributing and
revoking key files is not just a chore, it is a guarantee of drift.

### The idea

**Workload Identity Federation (WIF)** lets Google trust an *external* identity
provider instead. Your Kubernetes cluster already is one: every cluster runs an
OIDC issuer that mints short-lived, signed JSON Web Tokens for its
ServiceAccounts, and publishes the public keys to verify them at
`/openid/v1/jwks`.

With WIF you tell Google: *"here is my cluster's issuer and its public keys;
when a token signed by that issuer shows up and its `sub` claim is
`system:serviceaccount:tekton-caches:pipeline`, treat the caller as this
principal and let it write to this bucket."*

No key file ever exists. The pod gets a token that lives one hour, is bound to a
specific audience, and is useless anywhere else.

### The pieces

| Term | What it is |
| --- | --- |
| **Workload Identity Pool** | A container for external identities in a GCP project. **One per project.** Here: `openshift-tekton-pool`. |
| **Workload Identity Pool Provider** | One trusted issuer inside a pool — its issuer URI, its public keys (JWKS), the audiences it accepts, and how its claims map to Google attributes. **One per cluster.** |
| **Subject token** | The projected Kubernetes ServiceAccount JWT handed to the pod. |
| **Audience** | The `aud` claim the Kubernetes API server stamps into that token. A provider only accepts tokens whose `aud` is on its allow-list. This is the anti-replay control: a token minted for GCP cannot be replayed against your in-cluster API. |
| **Attribute mapping** | CEL expressions turning JWT claims into Google attributes. `google.subject` is mandatory. |
| **Attribute condition** | A CEL predicate that must be true, or the token is rejected before any IAM check happens. See [section 2.5](#25-choosing-how-the-subject-claim-is-matched). |
| **Principal** | The federated identity IAM grants are written against: `principal://iam.googleapis.com/projects/<N>/locations/global/workloadIdentityPools/<POOL>/subject/<SUBJECT>` |
| **STS token exchange** | `sts.googleapis.com` swapping the verified subject token for a short-lived Google access token. |
| **Credential configuration** | The `external_account` JSON (`gcp-wif-config.json`) that tells the Google client libraries where the subject token is and which provider to exchange it with. |

Note the asymmetry that shapes everything below: **one pool per project, one
provider per cluster.** The pool is shared because the IAM grant hangs off it;
providers are per-cluster because each cluster signs with different keys.

### The exchange, end to end

```mermaid
sequenceDiagram
    participant K as Cluster kube-apiserver
    participant P as Tekton step pod
    participant S as sts.googleapis.com
    participant G as Google Cloud Storage

    K->>P: projected SA token<br/>(aud = multicluster-pipelines-wif, 1h TTL)
    Note over P: reads gcp-wif-config.json<br/>(GOOGLE_APPLICATION_CREDENTIALS)
    P->>S: exchange(subject_token, audience = this cluster's provider)
    Note over S: verify iss, signature vs JWKS,<br/>aud in allowed-audiences,<br/>attribute-condition passes
    S-->>P: federated access token (short-lived)
    P->>G: gcloud storage cp ... (Bearer token)
    Note over G: IAM check on<br/>principal://.../subject/<sub>
    G-->>P: 200 OK
```

Two distinct audience-ish values appear here, and conflating them is the single
most common source of confusion. See [section 5](#5-one-audience-for-hub-and-every-spoke).

### Direct resource access, not impersonation

Classic WIF tutorials add a Google service account and let the federated
principal impersonate it. The script here skips that: the IAM binding on the
bucket is written **directly** against the `principal://` URL.

```bash
gcloud storage buckets add-iam-policy-binding "gs://tekton-caches" \
  --member="principal://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/subject/system:serviceaccount:tekton-caches:pipeline" \
  --role="roles/storage.objectUser"
```

Fewer moving parts, no service account to key or guard, no
`roles/iam.workloadIdentityUser` grant. The trade-off is that a principal
without impersonation cannot be used by the handful of Google APIs that still
require a real service account identity.

---

## 2. Setting up WIF on GCP

Everything in this section is what [`hack/setup_wif.sh`](../hack/setup_wif.sh)
does. Sections 2.2–2.4 are fleet-wide and idempotent; 2.5–2.7 are per-cluster.

### 2.1 Prerequisites

* `gcloud` authenticated against the target project with rights to manage IAM
  and the bucket (`roles/iam.workloadIdentityPoolAdmin`, `roles/storage.admin`
  or equivalent).
* `oc` on your path.
* A GCS bucket to grant access to — here `gs://tekton-caches`.

Every setting is a flag. Nothing is read from the environment except
`$KUBECONFIG`, and only as a fallback when no kubeconfig is given.

| Setting | Default | Flag |
| --- | --- | --- |
| Kubeconfig | `$KUBECONFIG` | `--kubeconfig`, or the positional argument |
| Cluster name | derived from the kubeconfig | `--cluster-name` |
| GCP project | `pipelines-qe` | `--project` |
| Pool | `openshift-tekton-pool` | `--pool` |
| Audience | `multicluster-pipelines-wif` | `--audience` |
| Issuer URI | `https://kubernetes.default.svc` | `--issuer-uri` |
| Subject matching | `exact` | `--subject-mode` |
| Bucket | `gs://tekton-caches` | `--bucket` |
| OpenShift namespace | `tekton-caches` | `--namespace` |
| ServiceAccount | `pipeline` | `--service-account` |
| Provider | `<cluster-name>-provider` | derived from the cluster name |
| Hub's provider | `openshift-oidc-provider` | — |

### 2.2 Enable the APIs

```bash
gcloud services enable \
  iam.googleapis.com \
  sts.googleapis.com \
  storage.googleapis.com \
  --project=pipelines-qe
```

### 2.3 Create the pool

```bash
gcloud iam workload-identity-pools create openshift-tekton-pool \
  --project=pipelines-qe \
  --location=global \
  --display-name="OpenShift Tekton Pool"
```

One pool holds every cluster in a project. Because the IAM principal is scoped
to the **pool**, not the provider, every cluster whose tokens carry
`sub = system:serviceaccount:tekton-caches:pipeline` resolves to the *same*
principal — so a single bucket binding covers every cluster you will ever set
up in that project. That is deliberate, and it is also the main thing to be
aware of when you reason about blast radius: the pool is the trust boundary,
not the individual cluster.

### 2.4 Grant access to the bucket

```bash
PROJECT_NUMBER=$(gcloud projects describe pipelines-qe --format="value(projectNumber)")

gcloud storage buckets add-iam-policy-binding "gs://tekton-caches" \
  --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/openshift-tekton-pool/subject/system:serviceaccount:tekton-caches:pipeline" \
  --role="roles/storage.objectUser"
```

The `sub` claim already carries the namespace — it is
`system:serviceaccount:<namespace>:<serviceaccount>` — so binding the exact
subject is enough.

### 2.5 Choosing how the subject claim is matched

Each provider carries an **attribute condition**, a CEL predicate evaluated
before any IAM check. There are two reasonable ways to write it.

**Explicit subject** — trust exactly one ServiceAccount:

```bash
--attribute-condition="assertion.sub == 'system:serviceaccount:tekton-caches:pipeline'"
```

**Pattern** — trust a family of ServiceAccounts:

```bash
--attribute-condition="assertion.sub.startsWith('system:serviceaccount:')"
```

CEL has no `**` glob, so a pattern is written with `startsWith()`, or
`matches()` for a regular expression. To scope a pattern to one namespace:

```bash
--attribute-condition="assertion.sub.startsWith('system:serviceaccount:tekton-caches:')"
```

Which to pick:

| | Explicit | Pattern |
| --- | --- | --- |
| Adding a ServiceAccount | needs a GCP change | no GCP change |
| Subjects that reach the IAM check | one | many |
| Best when | the subject is fixed, as it is here | namespaces are onboarded often |

Either way the IAM binding is the real gate: a subject that passes the
condition but has no binding gets a federated identity with no permissions.
The condition is defence in depth, deciding how much reaches IAM at all.

`setup_wif.sh` defaults to **exact**, matching the single
`tekton-caches:pipeline` subject the bucket binding grants. Switch per cluster:

```bash
./hack/setup_wif.sh --subject-mode pattern ~/kube/spoke-1
```

### 2.6 Create the cluster's OIDC provider

```bash
oc --kubeconfig=~/kube/spoke-1 get --raw /openid/v1/jwks > ./wif-spoke-1/jwks.json

gcloud iam workload-identity-pools providers create-oidc "spoke-1-provider" \
  --project=pipelines-qe \
  --location=global \
  --workload-identity-pool=openshift-tekton-pool \
  --display-name="Cluster spoke-1 OIDC Provider" \
  --issuer-uri="https://kubernetes.default.svc" \
  --allowed-audiences="multicluster-pipelines-wif" \
  --attribute-mapping="google.subject=assertion.sub" \
  --attribute-condition="assertion.sub == 'system:serviceaccount:tekton-caches:pipeline'" \
  --jwk-json-path=./wif-spoke-1/jwks.json
```

Four flags carry all the weight:

**`--issuer-uri="https://kubernetes.default.svc"`** — this is *not* a URL Google
will fetch. It only has to match the `iss` claim in the token, which on
OpenShift is `https://kubernetes.default.svc` by default. This matters: your
clusters are private, there is no public OIDC discovery endpoint, and there does
not need to be.

**`--jwk-json-path`** — because the issuer is unreachable, you upload the
cluster's public keys inline. This is what makes WIF work for private and
ephemeral clusters, and it is the hinge the whole design turns on. The flip side
is that GCP now holds a static copy of those keys: rotate a cluster's signing
keys and you must re-run the script, or token validation starts failing.

**`--allowed-audiences`** — the allow-list for the token's `aud` claim. Setting
it explicitly *replaces* the default (the provider's own URI). Pointing every
cluster's provider at the same constant is what makes one `PipelineRun`
portable; [section 5](#5-one-audience-for-hub-and-every-spoke) is entirely
about this.

**`--attribute-condition`** — [section 2.5](#25-choosing-how-the-subject-claim-is-matched).

> **Updating later:** `create-oidc` fails if the provider exists.
> `setup_wif.sh` branches on `providers describe` and calls `update-oidc`
> instead. Re-run it freely; it is idempotent.

### 2.7 Generate the credential configuration

```bash
gcloud iam workload-identity-pools create-cred-config \
  "projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/spoke-1-provider" \
  --credential-source-file="/var/run/secrets/gcp-wif/token" \
  --credential-source-type="text" \
  --output-file=./wif-spoke-1/gcp-wif-config.json
```

Produces:

```json
{
  "universe_domain": "googleapis.com",
  "type": "external_account",
  "audience": "//iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/spoke-1-provider",
  "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
  "token_url": "https://sts.googleapis.com/v1/token",
  "credential_source": {
    "file": "/var/run/secrets/gcp-wif/token",
    "format": { "type": "text" }
  },
  "token_info_url": "https://sts.googleapis.com/v1/introspect"
}
```

Nothing secret in it — it is a map, not a key. It is applied to the cluster as
the `gcp-wif-config` ConfigMap, and it is the **only** per-cluster thing the
workload sees.

### 2.8 Spokes in different GCP projects

Pools and providers are project-scoped, so a fleet spanning projects needs the
fleet-wide parts repeated per project:

```bash
./hack/setup_wif.sh --project project-a ~/kube/spoke-1
./hack/setup_wif.sh --project project-b ~/kube/spoke-2
```

Each run creates a pool in its own project, adds that project's principal to
the bucket binding, and registers that cluster's provider. The bucket itself
can live anywhere — a bucket's IAM policy can name principals from pools in
several projects.

What does **not** change is the audience. Because it is a plain constant and
not a provider resource name, the same `PipelineRun` is dispatchable to
`spoke-1` in `project-a` and `spoke-2` in `project-b` without edits. That is
the whole reason the audience is not a URI; see
[section 5](#why-the-audience-is-not-a-provider-uri).

---

## 3. Setting up WIF on the hub

The hub has two separate roles, and they have different requirements.

| Hub role | Needs setting up? |
| --- | --- |
| Owns the GCP config and the `PipelineRun` definitions | No — control-plane work, not a workload |
| Actually executes pipeline steps that call Google APIs | **Yes** — exactly like a spoke |

### 3.1 Set up the hub, if it runs pipelines

```bash
./hack/setup_wif.sh ~/kube/hub
```

That one command does the fleet-wide bootstrap (APIs, pool, bucket binding) and
registers the hub itself. If the hub never executes pipeline steps, skip it
entirely and start with your first spoke — the first spoke's run performs the
same bootstrap.

A cluster named `hub` gets the provider name **`openshift-oidc-provider`**
rather than `hub-provider`. That is a naming convention only; nothing depends
on it.

### 3.2 Record the audience

The script's last lines print the one value every `PipelineRun` needs:

```
multicluster-pipelines-wif
```

Put it in the `PipelineRun`
([`pipelines/20-wif-pipelinerun.yaml`](../pipelines/20-wif-pipelinerun.yaml)):

```yaml
volumes:
  - name: gcp-wif-token
    projected:
      sources:
        - serviceAccountToken:
            path: token
            expirationSeconds: 3600
            audience: "multicluster-pipelines-wif"
```

No project number, no pool name, no provider name. The `PipelineRun` carries no
environment-specific configuration at all, which is what lets it be dispatched
anywhere.

---

## 4. Setting up WIF on a spoke

Every spoke is set up the same way, with the same script the hub uses. The
spoke keeps **its own** signing keys — whatever the installer generated. The
script exports its real JWKS and registers a provider dedicated to it. No key
is ever copied anywhere, no cluster is modified at the apiserver level, and
decommissioning a spoke is one `providers delete`.

### 4.1 Run it

```bash
./hack/setup_wif.sh ~/kube/spoke-1
```

The cluster name comes from the kubeconfig's file name, so this becomes
`spoke-1` with provider `spoke-1-provider`. When the file name is generic
(`config`, `kubeconfig`), the name falls back to the cluster the current
context points at. Override it when neither suits:

```bash
./hack/setup_wif.sh --cluster-name spoke-2 ~/kube/spoke
```

The name is lowercased and non-alphanumerics become hyphens, because a GCP
provider ID allows only lowercase letters, digits and hyphens and is at most 32
characters. A derived name that does not fit is an error telling you to pass
`--cluster-name`, rather than a silent truncation that could collide with
another cluster.

The kubeconfig itself can be a named flag instead of the positional argument,
and falls back to `$KUBECONFIG` when neither is given:

```bash
./hack/setup_wif.sh --kubeconfig ~/kube/spoke-1
KUBECONFIG=~/kube/spoke-1 ./hack/setup_wif.sh
```

Giving both `--kubeconfig` and a positional path is an error rather than a
silent precedence rule.

What it does:

1. Enable the GCP APIs.
2. Create the pool if missing.
3. Add the bucket IAM binding for this project's principal.
4. `oc get --raw /openid/v1/jwks` → `./wif-spoke-1/jwks.json`. These are the
   spoke's genuine, unmodified public keys.
5. Create or update `spoke-1-provider` with that JWKS and
   `--allowed-audiences=multicluster-pipelines-wif`.
6. Generate `./wif-spoke-1/gcp-wif-config.json` pointing at `spoke-1-provider`,
   create the `tekton-caches` namespace, and apply the `gcp-wif-config`
   ConfigMap into it.

Steps 1–3 are fleet-wide and idempotent, so the first cluster you run against
bootstraps the project and later ones skip the work.

### 4.2 Re-run when keys change

GCP holds a static copy of each cluster's public keys. Re-run the script
whenever:

* the cluster's ServiceAccount signing keys rotate,
* the cluster is rebuilt — a reinstalled spoke under the same name has entirely
  new keys,
* you change `--subject-mode`.

A stale JWKS fails as `Invalid signature`, which does not point at key rotation
on its own, so it is worth re-running reflexively after any cluster rebuild.

### 4.3 Verify

```bash
SPOKE=~/kube/spoke-1

# ConfigMap landed
oc --kubeconfig="$SPOKE" -n tekton-caches get cm gcp-wif-config -o yaml

# The cluster's issuer is what GCP was told it is
oc --kubeconfig="$SPOKE" get --raw /.well-known/openid-configuration | jq -r .issuer
# expect: https://kubernetes.default.svc

# A token for the static audience, decoded
oc --kubeconfig="$SPOKE" -n tekton-caches create token pipeline \
  --audience="multicluster-pipelines-wif" \
  | cut -d. -f2 | base64 -d 2>/dev/null | jq .
# check: iss, aud, sub
```

### 4.4 Decommission a spoke

```bash
gcloud iam workload-identity-pools providers delete spoke-1-provider \
  --workload-identity-pool=openshift-tekton-pool --location=global --project=pipelines-qe
```

The bucket binding stays — it is shared by every cluster in the project, not
owned by any one of them.

---

## 5. One audience for hub and every spoke

### The requirement

MultiKueue decides at admission time which cluster a `PipelineRun` lands on. The
YAML is authored once, on the hub, before that decision exists. So the
`serviceAccountToken.audience` in the pod spec **cannot** depend on the target
cluster — it has to be one constant string that works everywhere.

Naively, it cannot be. Each cluster needs its own provider (its keys differ),
and a provider's default accepted audience is its own URI. One audience per
cluster → one `PipelineRun` per cluster. Dead end.

### The mechanism

The way out is that **two different values are at play**, and only one of them
has to vary:

| Value | Where it lives | Who reads it | Varies per cluster? |
| --- | --- | --- | --- |
| **Token `aud` claim** | `serviceAccountToken.audience` in the pod spec | The provider, checking its `allowed-audiences` | **No — constant** |
| **STS `audience` parameter** | `audience` field in `gcp-wif-config.json` | STS, to *route* the exchange to a provider | **Yes — per cluster** |

The token's `aud` says *"this token is intended for our WIF fleet"*. The
credential config's `audience` says *"exchange it at this specific provider"*.
Google never requires the two to be the same string — it only requires the
token's `aud` to appear in the chosen provider's `--allowed-audiences`.

So: point every cluster's provider at the **same** allowed audience, while each
cluster's credential configuration routes to **its own** provider. The
credential configuration is a per-cluster ConfigMap, so the routing difference
is invisible to the `PipelineRun`.

### Why the audience is not a provider URI

`gcloud` will happily let you use a provider's own URI as the audience, and
most WIF tutorials do. Here that would be a trap:

```
https://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider
```

That string embeds **a project number**. The moment one spoke federates into a
different GCP project, there is no single such string the whole fleet can
share, and the `PipelineRun` would have to know its target before it is
dispatched — which is exactly what MultiKueue makes impossible.

An audience is just an opaque string that both sides agree on. So the fleet
uses a plain constant:

```
multicluster-pipelines-wif
```

Nothing dereferences it. It must simply be identical in three places: the
`--audience` default in `setup_wif.sh`, every provider's
`--allowed-audiences`, and the `PipelineRun`'s `serviceAccountToken.audience`.

> **If you *do* pin runs to a known target cluster**, the alternative is a
> per-target audience — give each provider its own URI as the audience and
> template it into the `PipelineRun` per spoke. That is strictly more
> configuration and only works when the target is known at authoring time, so
> it is the wrong trade here.

Sharing one audience across providers does not weaken anything. A token minted
on `spoke-1` and replayed against `spoke-2`'s provider still fails: the
signature is checked against `spoke-2`'s JWKS, which has never seen
`spoke-1`'s key. The audience selects a *fleet*; the JWKS selects a *cluster*.

```mermaid
flowchart TB
    PR["PipelineRun YAML — authored once<br/>audience = multicluster-pipelines-wif"]

    PR --> H["hub<br/>ConfigMap routes to openshift-oidc-provider"]
    PR --> S1["spoke-1 (project-a)<br/>ConfigMap routes to spoke-1-provider"]
    PR --> S2["spoke-2 (project-b)<br/>ConfigMap routes to spoke-2-provider"]

    H --> PH["openshift-oidc-provider<br/>JWKS: hub keys<br/>allowed-audiences: CONSTANT"]
    S1 --> P1["spoke-1-provider<br/>JWKS: spoke-1 keys<br/>allowed-audiences: CONSTANT"]
    S2 --> P2["spoke-2-provider<br/>JWKS: spoke-2 keys<br/>allowed-audiences: CONSTANT"]

    PH --> PRIN["principal://.../subject/<br/>system:serviceaccount:tekton-caches:pipeline"]
    P1 --> PRIN
    P2 --> PRIN
    PRIN --> B["gs://tekton-caches<br/>roles/storage.objectUser"]
```

Within a project, every cluster converges on one principal, because the
principal is keyed on the pool and the `sub` claim — the provider is not part
of its identity. One IAM binding per project, written automatically on the
first run, serves every cluster in it.

### Rules to keep it working

1. **The audience is a constant, not a lookup.** It must never be derived from
   a project number, pool, or provider name.
2. **Change it in all three places at once** — `setup_wif.sh`, every provider,
   and every `PipelineRun`. Changing the default means re-running the script
   against every cluster, since each provider stores its own copy.
3. **Setting `--allowed-audiences` overrides the default.** After the override,
   a provider no longer accepts tokens aimed at its own URI. If you want both,
   pass both.
4. **Adding a cluster means running the script against it.** Nothing detects an
   unregistered cluster until a run fails there.

### Using it in a PipelineRun

[`pipelines/20-wif-pipelinerun.yaml`](../pipelines/20-wif-pipelinerun.yaml) wires
up a step that needs no credential file:

```yaml
steps:
  - name: gcloud-upload
    image: gcr.io/google.com/cloudsdktool/google-cloud-cli:slim
    env:
      - name: GOOGLE_APPLICATION_CREDENTIALS
        value: /var/run/secrets/gcp-wif/gcp-wif-config.json
      - name: CLOUDSDK_CONFIG
        value: /tmp/gcloud           # the image's default config dir is not writable
    volumeMounts:
      - name: gcp-wif-token
        mountPath: /var/run/secrets/gcp-wif/token
        subPath: token
        readOnly: true
      - name: gcp-wif-config
        mountPath: /var/run/secrets/gcp-wif/gcp-wif-config.json
        subPath: gcp-wif-config.json
        readOnly: true
    script: |
      #!/usr/bin/env bash
      set -euo pipefail
      gcloud auth login --cred-file="${GOOGLE_APPLICATION_CREDENTIALS}"
      gcloud storage cp "$(workspaces.artifacts.path)/*" "$(params.bucket-url)"

volumes:
  - name: gcp-wif-token
    projected:
      sources:
        - serviceAccountToken:
            path: token
            expirationSeconds: 3600
            audience: "multicluster-pipelines-wif"
  - name: gcp-wif-config
    configMap:
      name: gcp-wif-config
```

Run it:

```bash
oc --kubeconfig=~/kube/hub -n tekton-caches create -f pipelines/20-wif-pipelinerun.yaml
```

The kubelet refreshes the projected token before expiry, so runs longer than an
hour keep working — as long as the step re-reads the file, which the Google
client libraries and `gcloud` do.

---

## 6. Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `Invalid value for "audience"` / `Unable to parse the provider` | The `audience` in `gcp-wif-config.json` does not name an existing provider. Compare the cluster's ConfigMap against the providers in the pool. |
| `The given credential is rejected by the attribute condition` | The token's `sub` fails the CEL predicate — wrong namespace or ServiceAccount under `--subject-mode exact`. Decode the token and compare. |
| `Invalid token audience` / `aud` mismatch | The `PipelineRun`'s audience is not in the provider's `--allowed-audiences`. Usually a provider created before the audience changed: re-run the script against that cluster. |
| `Invalid signature` / `Unable to verify` | GCP's stored JWKS no longer matches the cluster's signing keys. Re-run the script ([section 4.2](#42-re-run-when-keys-change)). |
| `Issuer mismatch` | The token's `iss` is not `https://kubernetes.default.svc`. Check `/.well-known/openid-configuration` and pass `--issuer-uri`. |
| STS succeeds, then GCS returns `403` | Federation worked, IAM did not. Verify the bucket binding names the exact `principal://` URL — and in a multi-project fleet, that this cluster's project has a binding at all. |
| Works on one cluster, fails on another | The failing cluster was never set up. Every cluster that runs pipelines needs its own provider. |
| `Could not write to the gcloud config directory` | `CLOUDSDK_CONFIG` is unset; Tekton steps run with a read-only or non-writable HOME. |

Useful commands:

```bash
gcloud iam workload-identity-pools providers list \
  --workload-identity-pool=openshift-tekton-pool --location=global --project=pipelines-qe

gcloud iam workload-identity-pools providers describe spoke-1-provider \
  --workload-identity-pool=openshift-tekton-pool --location=global --project=pipelines-qe

gcloud storage buckets get-iam-policy gs://tekton-caches
```

---

## 7. Known rough edges

Worth knowing before relying on this beyond a lab:

1. **Setup is not driven from a fleet inventory.** Adding a spoke means
   remembering to run the script against it. Nothing detects an unregistered
   cluster until a `PipelineRun` fails on it.
2. **No teardown.** Removing a decommissioned cluster's provider is manual
   ([section 4.4](#44-decommission-a-spoke)). Leaving stale providers in the
   pool means stale trust: the keys of a destroyed cluster stay accepted.
3. **The audience constant is duplicated** between `setup_wif.sh` and the
   `PipelineRun`. Nothing checks that they agree; a mismatch shows up only at
   run time, as an `aud` rejection.
4. **Generated output is per-environment.** `wif-<cluster>/` directories hold a
   JWKS and a credential config — neither secret, but both tied to one cluster
   and one project, so they are gitignored rather than tracked.
