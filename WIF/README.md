# Workload Identity Federation for Multicluster Tekton Pipelines

How Tekton `PipelineRun`s running on OpenShift spoke clusters authenticate to
Google Cloud **without any service account key files**, and how the same
`PipelineRun` YAML keeps working no matter which spoke MultiKueue dispatches it
to.

| Section | Topic |
| --- | --- |
| [1](#1-what-workload-identity-federation-is) | What Workload Identity Federation is |
| [2](#2-setting-up-wif-on-gcp) | Setting up WIF on GCP |
| [3](#3-setting-up-wif-on-the-hub) | Setting up WIF on the hub |
| [4](#4-setting-up-wif-on-a-spoke) | Setting up WIF on a spoke |
| [5](#5-one-audience-for-hub-and-every-spoke) | One audience for hub and every spoke |
| [6](#6-troubleshooting) | Troubleshooting |
| [7](#7-known-rough-edges-in-the-scripts) | Known rough edges in the scripts |

Reference implementation:

| File | Purpose |
| --- | --- |
| [`hack/wif-setup.sh`](../hack/wif-setup.sh) | Approach A — one shared signing key, one OIDC provider for the whole fleet |
| [`hack/register_spoke_wif.sh`](../hack/register_spoke_wif.sh) | Approach B — per-spoke OIDC provider, one shared static audience |
| [`pipelines/20-wif-pipelinerun.yaml`](../pipelines/20-wif-pipelinerun.yaml) | A `PipelineRun` that uploads to GCS using the federated identity |

---

## 1. What Workload Identity Federation is

### The problem

The traditional way for a workload outside Google Cloud to call a Google API is
a **service account key**: a JSON file holding a long-lived private key. In a
multicluster CI fleet that file has to be copied to every cluster, mounted into
every build namespace, rotated by hand, and it never expires on its own. One
leaked pipeline log and the key is public.

For ephemeral spoke clusters — created, used, and destroyed — distributing and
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
| **Workload Identity Pool** | A container for external identities in a GCP project. Here: `openshift-tekton-pool`. |
| **Workload Identity Pool Provider** | One trusted issuer inside a pool — its issuer URI, its public keys (JWKS), the audience it accepts, and how its claims map to Google attributes. |
| **Subject token** | The projected Kubernetes ServiceAccount JWT handed to the pod. |
| **Audience** | The `aud` claim the Kubernetes API server stamps into that token. The provider will only accept tokens whose `aud` is on its allow-list. This is the anti-replay control: a token minted for GCP cannot be replayed against your in-cluster API. |
| **Attribute mapping** | CEL expressions turning JWT claims into Google attributes. `google.subject` is mandatory. |
| **Attribute condition** | A CEL predicate that must be true, or the token is rejected before any IAM check happens. |
| **Principal** | The federated identity IAM grants are written against: `principal://iam.googleapis.com/projects/<N>/locations/global/workloadIdentityPools/<POOL>/subject/<SUBJECT>` |
| **STS token exchange** | `sts.googleapis.com` swapping the verified subject token for a short-lived Google access token. |
| **Credential configuration** | The `external_account` JSON (`gcp-wif-config.json`) that tells the Google client libraries where the subject token is and which provider to exchange it with. |

### The exchange, end to end

```mermaid
sequenceDiagram
    participant K as Spoke kube-apiserver
    participant P as Tekton step pod
    participant S as sts.googleapis.com
    participant G as Google Cloud Storage

    K->>P: projected SA token<br/>(aud = static audience, 1h TTL)
    Note over P: reads gcp-wif-config.json<br/>(GOOGLE_APPLICATION_CREDENTIALS)
    P->>S: exchange(subject_token, audience = provider URI)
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
principal impersonate it. Both scripts here skip that: the IAM binding on the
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

Everything in this section is what [`hack/wif-setup.sh`](../hack/wif-setup.sh)
does in steps 2–5, and what
[`hack/register_spoke_wif.sh`](../hack/register_spoke_wif.sh) repeats
idempotently in steps 2–4.

### 2.1 Prerequisites

* `gcloud` authenticated against the target project with rights to manage IAM
  and the bucket (`roles/iam.workloadIdentityPoolAdmin`, `roles/storage.admin`
  or equivalent).
* `oc` and `openssl` on your path.
* A GCS bucket to grant access to — here `gs://tekton-caches`.

Defaults used throughout:

| Setting | Value |
| --- | --- |
| GCP project | `pipelines-qe` (project number `272779626560`) |
| Pool | `openshift-tekton-pool` |
| Canonical provider | `openshift-oidc-provider` |
| OpenShift namespace | `tekton-caches` |
| Spoke ServiceAccount | `pipeline` |
| Bucket | `gs://tekton-caches` |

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

One pool holds the whole fleet. Because the IAM principal is scoped to the
**pool**, not the provider, every cluster whose tokens carry
`sub = system:serviceaccount:tekton-caches:pipeline` resolves to the *same*
principal — so a single bucket binding covers every spoke you will ever add.
That is deliberate, and it is also the main thing to be aware of when you reason
about blast radius: the pool is the trust boundary, not the individual cluster.

### 2.4 Create the OIDC provider

```bash
PROJECT_NUMBER=$(gcloud projects describe pipelines-qe --format="value(projectNumber)")
PROVIDER_FULL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider"
AUDIENCE="https://iam.googleapis.com/${PROVIDER_FULL_NAME}"

gcloud iam workload-identity-pools providers create-oidc openshift-oidc-provider \
  --project=pipelines-qe \
  --location=global \
  --workload-identity-pool=openshift-tekton-pool \
  --display-name="OpenShift OIDC Provider" \
  --issuer-uri="https://kubernetes.default.svc" \
  --allowed-audiences="${AUDIENCE}" \
  --attribute-mapping="google.subject=assertion.sub,attribute.namespace=assertion['kubernetes.io']['namespace']" \
  --attribute-condition="assertion.sub == 'system:serviceaccount:tekton-caches:pipeline'" \
  --jwk-json-path=./wif-manifests/jwks.json
```

Four flags carry all the weight:

**`--issuer-uri="https://kubernetes.default.svc"`** — this is *not* a URL Google
will fetch. It only has to match the `iss` claim in the token, which on
OpenShift is `https://kubernetes.default.svc` by default. This matters: your
clusters are private, there is no public OIDC discovery endpoint, and there does
not need to be.

**`--jwk-json-path`** — because the issuer is unreachable, you upload the public
keys inline. This is what makes WIF work for private and ephemeral clusters, and
it is the hinge the whole design turns on. The flip side is that GCP now holds a
static copy of the keys: rotate the cluster's signing key and you must re-run
the provider update, or token validation starts failing.

**`--allowed-audiences`** — the allow-list for the token's `aud` claim. Setting
it explicitly *replaces* the default (the provider's own URI). Section 5 exploits
exactly this.

**`--attribute-condition`** — evaluated before IAM. The example above pins the
subject to one exact ServiceAccount, so a token from any other SA on the cluster
is rejected outright.

> **Updating later:** `create-oidc` fails if the provider exists. Both scripts
> branch on `providers describe` and call `update-oidc` instead. Re-run them
> freely; they are idempotent.

### 2.5 Grant access to the bucket

```bash
gcloud storage buckets add-iam-policy-binding "gs://tekton-caches" \
  --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/openshift-tekton-pool/subject/system:serviceaccount:tekton-caches:pipeline" \
  --role="roles/storage.objectUser"
```

To grant a whole namespace rather than one ServiceAccount, use the mapped
`attribute.namespace` with a principal **set**:

```
principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/openshift-tekton-pool/attribute.namespace/tekton-caches
```

### 2.6 Generate the credential configuration

```bash
gcloud iam workload-identity-pools create-cred-config \
  "${PROVIDER_FULL_NAME}" \
  --credential-source-file="/var/run/secrets/gcp-wif/token" \
  --credential-source-type="text" \
  --output-file=./wif-manifests/gcp-wif-config.json
```

Produces ([`wif-manifests/gcp-wif-config.json`](../wif-manifests/gcp-wif-config.json)):

```json
{
  "universe_domain": "googleapis.com",
  "type": "external_account",
  "audience": "//iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider",
  "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
  "token_url": "https://sts.googleapis.com/v1/token",
  "credential_source": {
    "file": "/var/run/secrets/gcp-wif/token",
    "format": { "type": "text" }
  },
  "token_info_url": "https://sts.googleapis.com/v1/introspect"
}
```

Nothing secret in it — it is a map, not a key. Ship it as a ConfigMap.

---

## 3. Setting up WIF on the hub

The hub does not run the pipeline steps; MultiKueue dispatches them to spokes.
The hub's job is to be the **control point**: it owns the GCP configuration, the
fleet-wide trust material, and the `PipelineRun` YAML that every spoke will end
up executing.

### 3.1 Run the setup script

```bash
./hack/wif-setup.sh pipelines-qe
```

It performs, idempotently:

1. Generate (or reuse) an RSA-2048 keypair in `./wif-manifests/`, and derive a
   JWKS from the public key using `openssl` alone — no Python dependency. The
   modulus is read with `openssl rsa -modulus`, hex-decoded, and base64url
   encoded; the exponent is the constant `AQAB` (65537).
2. Enable the GCP APIs.
3. Create the pool.
4. Create or update `openshift-oidc-provider` with that JWKS.
5. Bind the principal to the bucket.
6. Render the two manifests to push to spokes, and print the audience.

Output in [`wif-manifests/`](../wif-manifests/):

| File | What it is |
| --- | --- |
| `sa-signer.key` | **Private** RSA key — the fleet's shared SA token signing key. Mode `0600`. |
| `sa-signer.pub` | Matching public key. |
| `jwks.json` | The public key in JWKS form, uploaded to GCP. |
| `gcp-wif-config.json` | The `external_account` credential configuration. |
| `spoke-signing-secret.yaml` | Secret manifest carrying the keypair to a spoke. |
| `gcp-wif-config.yaml` | ConfigMap manifest wrapping `gcp-wif-config.json`. |

> **`sa-signer.key` is a cluster-wide credential.** Anyone holding it can mint a
> token for *any* ServiceAccount on *every* spoke that uses it. It must never be
> committed. Add `wif-manifests/` and `wif-spoke-*/` to `.gitignore`, and for
> anything beyond a lab keep the key in a secret manager rather than on a
> laptop. This single-key design is what [section 4.1](#41-approach-a--shared-signing-key)
> buys its simplicity with — [approach B](#42-approach-b--per-spoke-provider-recommended)
> avoids it entirely.

### 3.2 Record the audience

The script's last lines print the one value every `PipelineRun` needs:

```
https://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider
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
            audience: "https://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider"
```

Hard-coding a project number is the one unavoidable piece of per-environment
configuration. If you template the `PipelineRun`, make it a parameter.

### 3.3 Keep the hub's namespace consistent

If you also want to run WIF pipelines directly on the hub, apply the same two
objects there:

```bash
oc --kubeconfig="${KUBE_HOME}/hub" apply -f wif-manifests/gcp-wif-config.yaml
```

and register the hub as if it were a spoke
([section 4.2](#42-approach-b--per-spoke-provider-recommended)) so its own
issuer keys are trusted.

---

## 4. Setting up WIF on a spoke

Two approaches are implemented, with different trade-offs. Both end with the
same thing on the spoke: a `gcp-wif-config` ConfigMap in the `tekton-caches`
namespace, and a cluster whose tokens GCP will accept.

### 4.1 Approach A — shared signing key

*Implemented by the tail of [`hack/wif-setup.sh`](../hack/wif-setup.sh).*

Every spoke is made to sign its ServiceAccount tokens with the **same** keypair
the hub generated. One provider, one JWKS, one audience, zero per-spoke GCP
work: a brand-new spoke is trusted the moment it comes up with that key.

```bash
oc --kubeconfig="${KUBE_HOME}/spoke" apply -f wif-manifests/spoke-signing-secret.yaml
oc --kubeconfig="${KUBE_HOME}/spoke" apply -f wif-manifests/gcp-wif-config.yaml
```

Three things to weigh before choosing it:

* **Blast radius.** One stolen private key forges identities on the entire
  fleet, and rotating it means touching every cluster at once.
* **The signing-key swap is an invasive cluster change.** Replacing the bound
  ServiceAccount token signing key restarts the kube-apiserver and invalidates
  every token signed by the old key.
* **The generated manifest is a starting point, not the documented procedure.**
  `wif-setup.sh` renders a Secret named `bound-sa-token-signing-key` in
  `openshift-kube-apiserver`. The supported OpenShift path for installing a
  custom bound SA token signing key is a Secret named
  `next-bound-service-account-signing-key` in the
  **`openshift-kube-apiserver-operator`** namespace, after which the operator
  rolls it out. Check the OpenShift version's documentation for the exact
  procedure and confirm the rollout completed before relying on it.

Use approach A for short-lived lab fleets where provisioning speed dominates.
For anything longer-lived, prefer B.

### 4.2 Approach B — per-spoke provider (recommended)

*Implemented by [`hack/register_spoke_wif.sh`](../hack/register_spoke_wif.sh).*

Each spoke keeps **its own** signing keys — whatever the installer generated.
You export its real JWKS and register a provider dedicated to it. No key is ever
copied anywhere, no cluster is modified at the apiserver level, and
decommissioning a spoke is one `providers delete`.

```bash
export KUBE_HOME=~/kube
./hack/register_spoke_wif.sh spoke-1 pipelines-qe
```

What it does:

1. `oc get --raw /openid/v1/jwks` against the spoke → `./wif-spoke-1/jwks.json`.
   These are the spoke's genuine, unmodified public keys.
2. Ensure the pool exists.
3. Ensure the bucket IAM binding exists.
4. Create or update a provider named `spoke-1-provider`, with the spoke's JWKS
   and — crucially — `--allowed-audiences` set to the **canonical static
   audience**, not its own URI. That is the trick in
   [section 5](#5-one-audience-for-hub-and-every-spoke).
5. Generate `./wif-spoke-1/gcp-wif-config.json` pointing at `spoke-1-provider`,
   create the `tekton-caches` namespace on the spoke, and apply the
   `gcp-wif-config` ConfigMap into it.

Note the attribute condition differs from approach A:

```
assertion.sub.startsWith('system:serviceaccount:')
```

Any ServiceAccount on the spoke passes the provider's filter. That is far looser
than approach A's exact-match, and the only thing still gating access is the IAM
binding on the single `...:tekton-caches:pipeline` principal — so an unrelated
SA gets a federated identity with no permissions attached. It is defence in
depth you are giving up for nothing: tighten it to match approach A unless you
have a concrete need for multiple subjects.

```bash
--attribute-condition="assertion.sub == 'system:serviceaccount:tekton-caches:pipeline'"
```

### 4.3 Verify the spoke

```bash
SPOKE=${KUBE_HOME}/spoke

# ConfigMap landed
oc --kubeconfig="$SPOKE" -n tekton-caches get cm gcp-wif-config -o yaml

# The spoke's issuer is what GCP was told it is
oc --kubeconfig="$SPOKE" get --raw /.well-known/openid-configuration | jq -r .issuer
# expect: https://kubernetes.default.svc

# A token for the static audience actually validates
oc --kubeconfig="$SPOKE" -n tekton-caches create token pipeline \
  --audience="https://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider" \
  | cut -d. -f2 | base64 -d 2>/dev/null | jq .
# check: iss, aud, sub
```

---

## 5. One audience for hub and every spoke

### The requirement

MultiKueue decides at admission time which spoke a `PipelineRun` lands on. The
YAML is authored once, on the hub, before that decision exists. So the
`serviceAccountToken.audience` in the pod spec **cannot** depend on the target
cluster — it has to be one constant string that works everywhere.

Naively, it cannot be. Each spoke needs its own provider (its keys differ), and
a provider's default accepted audience is its own URI. One audience per spoke →
one `PipelineRun` per spoke. Dead end.

### The mechanism

The way out is that **two different values are at play**, and only one of them
has to vary:

| Value | Where it lives | Who reads it | Does it vary per spoke? |
| --- | --- | --- | --- |
| **Token `aud` claim** | `serviceAccountToken.audience` in the pod spec | The provider, checking its `allowed-audiences` | **No — constant** |
| **STS `audience` parameter** | `audience` field in `gcp-wif-config.json` | STS, to *route* the exchange to a provider | **Yes — per spoke** |

The token's `aud` says *"this token is intended for GCP WIF"*. The credential
config's `audience` says *"exchange it at this specific provider"*. Google never
requires the two to be the same string — it only requires the token's `aud` to
appear in the chosen provider's `--allowed-audiences`.

So: point every spoke's provider at the **same** allowed audience, while each
spoke's credential configuration routes to **its own** provider.

### How the scripts do it

`register_spoke_wif.sh` computes the constant first — note that it is built from
`openshift-oidc-provider`, the canonical name, regardless of which spoke is
being registered:

```bash
STATIC_AUDIENCE="https://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/openshift-oidc-provider"
```

and registers `spoke-1-provider` to accept it:

```bash
gcloud iam workload-identity-pools providers create-oidc "spoke-1-provider" \
  --allowed-audiences="${STATIC_AUDIENCE}" \
  --jwk-json-path="./wif-spoke-1/jwks.json" \
  ...
```

while the generated credential configuration routes elsewhere — compare
[`wif-spoke-1/gcp-wif-config.json`](../wif-spoke-1/gcp-wif-config.json) with the
hub's:

```json
"audience": "//iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/spoke-1-provider"
```

Because that file is a per-cluster ConfigMap, the routing difference is invisible
to the `PipelineRun`.

```mermaid
flowchart TB
    PR["PipelineRun YAML — authored once on the hub<br/>audience = .../providers/openshift-oidc-provider"]

    PR --> S1["spoke-1<br/>ConfigMap routes to spoke-1-provider"]
    PR --> S2["spoke-2<br/>ConfigMap routes to spoke-2-provider"]

    S1 --> P1["spoke-1-provider<br/>JWKS: spoke-1 keys<br/>allowed-audiences: STATIC"]
    S2 --> P2["spoke-2-provider<br/>JWKS: spoke-2 keys<br/>allowed-audiences: STATIC"]

    P1 --> PRIN["principal://.../subject/<br/>system:serviceaccount:tekton-caches:pipeline"]
    P2 --> PRIN
    PRIN --> B["gs://tekton-caches<br/>roles/storage.objectUser"]
```

Both spokes converge on one principal, because the principal is keyed on the
pool and the `sub` claim — the provider is not part of its identity. One IAM
binding, written once in [section 2.5](#25-grant-access-to-the-bucket), serves
the fleet.

### Rules to keep it working

1. **The canonical provider name is a constant, not a lookup.** Every spoke
   registration must build `STATIC_AUDIENCE` from `openshift-oidc-provider`.
   Deriving it from `${SPOKE_NAME}-provider` silently breaks the invariant.
2. **`openshift-oidc-provider` should exist.** The audience string stays valid
   even if it does not, since nothing dereferences it — but keeping it real (run
   `wif-setup.sh` once, or register the hub through approach B) keeps the
   constant meaningful and keeps hub-local runs working.
3. **Setting `--allowed-audiences` overrides the default.** After the override,
   a per-spoke provider no longer accepts tokens aimed at its own URI. If you
   ever want both, pass both to `--allowed-audiences`.
4. **Changing the pool or project number changes the audience**, and every
   `PipelineRun` plus every provider has to be updated together.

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
            audience: "https://iam.googleapis.com/projects/272779626560/locations/global/workloadIdentityPools/openshift-tekton-pool/providers/openshift-oidc-provider"
  - name: gcp-wif-config
    configMap:
      name: gcp-wif-config
```

> The `gcp-wif-config` volume is currently commented out in the checked-in file
> while the `volumeMounts` entry is not, so the `PipelineRun` as committed will
> be rejected for referencing an undefined volume. Uncomment the volume before
> running it.

Run it:

```bash
oc --kubeconfig="${KUBE_HOME}/hub" -n tekton-caches create -f pipelines/20-wif-pipelinerun.yaml
```

The kubelet refreshes the projected token before expiry, so runs longer than an
hour keep working — as long as the step re-reads the file, which the Google
client libraries and `gcloud` do.

---

## 6. Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `Invalid value for "audience"` / `Unable to parse the provider` | The `audience` in `gcp-wif-config.json` does not name an existing provider. Check the spoke's ConfigMap against the providers in the pool. |
| `The given credential is rejected by the attribute condition` | The token's `sub` fails the CEL predicate — wrong namespace or wrong ServiceAccount. Decode the token and compare. |
| `Invalid token audience` / `aud` mismatch | The `PipelineRun`'s `serviceAccountToken.audience` is not in the provider's `--allowed-audiences`. The classic cause is a provider registered before the static-audience change. |
| `Invalid signature` / `Unable to verify` | GCP's stored JWKS no longer matches the cluster's signing keys. Re-run `register_spoke_wif.sh` for that spoke. |
| `Issuer mismatch` | The token's `iss` is not `https://kubernetes.default.svc`. Check `/.well-known/openid-configuration` and update `--issuer-uri`. |
| STS succeeds, then GCS returns `403` | Federation worked, IAM did not. Verify the bucket binding names the exact `principal://` URL. |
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

## 7. Known rough edges in the scripts

Worth knowing before you rely on them beyond a lab:

1. **`register_spoke_wif.sh` ignores `SPOKE_NAME` when choosing the kubeconfig.**
   It always reads `${KUBE_HOME}/spoke`, so registering `spoke-2` while that path
   still points at spoke-1 uploads the wrong cluster's JWKS under the right
   name — and the failure only surfaces later, as a signature error. Pass the
   kubeconfig explicitly, or derive it from `SPOKE_NAME`.
2. **`KUBE_HOME` is required but unset-checked only by `set -u`**, which fails
   with an opaque message. Everything else in `hack/` takes the kubeconfig as an
   argument; this script should match.
3. **The attribute condition in `register_spoke_wif.sh` is broad.** See
   [section 4.2](#42-approach-b--per-spoke-provider-recommended).
4. **Secrets land in the working tree.** `wif-manifests/sa-signer.key` and
   `wif-manifests/spoke-signing-secret.yaml` both contain the private key, and
   neither directory is ignored by git.
5. **The two scripts implement different, partly overlapping models.** Running
   both against one fleet leaves `openshift-oidc-provider` trusting a synthetic
   keypair and `spoke-N-provider` trusting real ones. That is harmless — and in
   fact is how the hub's canonical provider stays alive — but pick one model per
   spoke and stick to it.
6. **No teardown.** Removing a decommissioned spoke's provider is manual:
   `gcloud iam workload-identity-pools providers delete spoke-1-provider ...`.
   Leaving stale providers in the pool means stale trust.
