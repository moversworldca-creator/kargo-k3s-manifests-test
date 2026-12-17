# KargoFlow: Full Deployment Walkthrough (VM → k3s → Pods → GitOps)

This is a start-to-finish explanation of how the KargoFlow platform is deployed:
from an empty GCP project to a working app at `https://app.kargoflow.net`. It's
written so someone who wasn't involved in building this can read it top to
bottom and understand what exists, why, and how to rebuild or extend it.

**How this document was put together:** the live VM/network/IAM configuration
below was pulled directly from GCP (`gcloud ... describe` commands) to make
sure it's accurate, not guessed. The Postgres/ArgoCD/CI setup steps are
written to match the actual scripts in this repo (`scripts/*.sh`), which are
the real, tested source of truth — read this doc alongside them, not instead
of them. The "common errors" section is a real list of problems hit and fixed
during this deployment, not a hypothetical one.

---

## 0. The big picture

Everything runs on **one GCP VM** running **k3s** (a lightweight, single-binary
Kubernetes distribution — not a cluster of multiple machines, just one node
acting as both control plane and worker). On top of k3s:

- **Traefik** (bundled with k3s) — handles incoming web traffic, routes it to
  the right app based on the domain name.
- **cert-manager** — automatically gets free HTTPS certificates from Let's
  Encrypt and keeps them renewed.
- **CloudNativePG (CNPG)** — runs and manages the PostgreSQL database as a
  Kubernetes-native resource, instead of a hand-run `docker run postgres`.
- **ArgoCD** — watches the `kargo-k3s-manifests` GitHub repo and automatically
  applies whatever is committed there to the live cluster. This is what makes
  deploys automatic: push code → GitHub Actions builds an image → that same
  CI job bumps a tag in this repo → ArgoCD sees the change and rolls it out.
  Nobody runs `kubectl apply` by hand for day-to-day deploys.

Three GitHub repositories are involved:

| Repo | What it is |
|---|---|
| `KargoFlow` | Django backend |
| `KargoFlow-client` | React frontend (tenant app + platform admin, one build) |
| `kargo-k3s-manifests` | **This repo.** Everything Kubernetes-related: deployments, ingress, the database definition, and the scripts referenced throughout this doc |

---

## Part A — The VM and its networking

This is what's actually live today (confirmed via `gcloud compute instances
describe kargoflow --zone=asia-south1-c`):

| Setting | Value |
|---|---|
| VM name | `kargoflow` |
| Zone | `asia-south1-c` |
| Machine type | `e2-highmem-2` (2 vCPU, 16GB RAM — the "highmem" variant matters here: Postgres and several app pods are memory-hungry, not CPU-hungry) |
| Boot disk | 50GB, `pd-balanced`, Ubuntu 24.04 minimal |
| VPC network | `karo` (a custom network — **not** the GCP "default" network. This matters a lot, see the firewall note below) |
| Subnet | `kargo`, range `10.0.0.0/24`, in region `asia-south1`, private Google access **on** |
| Internal IP | `10.0.0.2` |
| External IP | `34.93.77.0` (ephemeral — changes if the VM is ever stopped/started; see `docs/dns-https-setup.md` for what that means for DNS) |
| Service account | `kargoflow@project-96045fb3-d331-4605-a48.iam.gserviceaccount.com` |
| Network tags | `http-server`, `https-server` |

### Recreating this VM from scratch

If you ever need to build this VM again (new project, disaster recovery,
etc.), this is the equivalent command for the configuration above:

```bash
PROJECT=project-96045fb3-d331-4605-a48
ZONE=asia-south1-c

gcloud compute instances create kargoflow \
  --project="$PROJECT" \
  --zone="$ZONE" \
  --machine-type=e2-highmem-2 \
  --network=karo \
  --subnet=kargo \
  --image-family=ubuntu-minimal-2404-lts-amd64 \
  --image-project=ubuntu-os-cloud \
  --boot-disk-size=50GB \
  --boot-disk-type=pd-balanced \
  --service-account=kargoflow@"$PROJECT".iam.gserviceaccount.com \
  --scopes=cloud-platform \
  --tags=http-server,https-server
```

**What can go wrong here, and why:**

- **If the `karo` network/subnet don't exist yet**, this fails immediately.
  Create them first:
  ```bash
  gcloud compute networks create karo --subnet-mode=custom --project="$PROJECT"
  gcloud compute networks subnets create kargo \
    --network=karo --region=asia-south1 --range=10.0.0.0/24 \
    --enable-private-ip-google-access --project="$PROJECT"
  ```
- **If the service account doesn't exist yet**, create it before the VM:
  ```bash
  gcloud iam service-accounts create kargoflow \
    --display-name=kargoflow --project="$PROJECT"
  ```
  ⚠️ **Flagging something found during this deployment, not fixed yet:** the
  live service account currently has `roles/owner` and `roles/admin` on the
  whole project — full project ownership, not scoped to what this VM actually
  needs (Artifact Registry pull/push and nothing else, really). This works,
  but it's broader than it should be: if this VM were ever compromised, the
  attacker would have full control of the GCP project, not just this one app.
  Worth tightening to something like `roles/artifactregistry.writer` +
  `roles/compute.instanceAdmin` scoped to this VM only, when there's time.

### The firewall — the part that actually caused a real outage

A **custom network like `karo` does not inherit GCP's default
`default-allow-http`/`default-allow-https` firewall rules** — those are
attached to the network literally named `default`. This is exactly what
happened here: the VM had the `http-server`/`https-server` tags, and rules
with those tags existed, but on the wrong network, so nothing was actually
open. The app was completely unreachable over the internet until this was
caught and fixed (DNS pointed to the right IP, but every request to
ports 80/443 just timed out).

The fix — these four rules must exist **on the `karo` network specifically**:

```bash
gcloud compute firewall-rules create karo-allow-ssh \
  --network=karo --direction=INGRESS --action=ALLOW --rules=tcp:22 \
  --source-ranges=0.0.0.0/0 --project="$PROJECT"

gcloud compute firewall-rules create karo-allow-http \
  --network=karo --direction=INGRESS --action=ALLOW --rules=tcp:80 \
  --source-ranges=0.0.0.0/0 --target-tags=http-server --project="$PROJECT"

gcloud compute firewall-rules create karo-allow-https \
  --network=karo --direction=INGRESS --action=ALLOW --rules=tcp:443 \
  --source-ranges=0.0.0.0/0 --target-tags=https-server --project="$PROJECT"

gcloud compute firewall-rules create karo-allow-icmp \
  --network=karo --direction=INGRESS --action=ALLOW --rules=icmp \
  --source-ranges=0.0.0.0/0 --project="$PROJECT"
```

**Lesson for next time:** after creating any VM, don't just check "is the
firewall rule there" — check `gcloud compute firewall-rules list
--format="table(name,network,allowed[].map().firewall_rule().list())"` and
confirm the `NETWORK` column actually matches the VM's own network. A rule
that looks right but sits on the wrong network fails completely silently —
no error anywhere, requests just time out.

### Connecting to the VM

No public IP needed for SSH — connections go through **IAP (Identity-Aware
Proxy) tunneling**, which is why `karo-allow-ssh` only needs to allow port 22
and doesn't need IAP's special source range unless you lock it down further
(GCP's IAP range is `35.235.240.0/20`, if you want to restrict SSH to IAP-only
instead of the whole internet):

```bash
gcloud compute ssh kargoflow --zone=asia-south1-c --tunnel-through-iap
```

---

## Part B — Prerequisites on the VM

This is the short part: **almost nothing needs installing manually.** k3s
bundles its own container runtime (`containerd`), so there is no Docker to
install on this VM at all (Docker only shows up in GitHub Actions' own
runners, during CI image builds — never on this VM).

What you do need, if it's not already on the base Ubuntu image:

```bash
sudo apt-get update
sudo apt-get install -y curl git openssl
```

`curl` and `openssl` are used by the install scripts below; `git` is used to
clone this repo and the backend repo onto the VM.

---

## Part C — Installing k3s

One command:

```bash
curl -sfL https://get.k3s.io | sh -
```

This installs k3s as a systemd service, starts it immediately, and bundles:
Traefik (ingress controller), a local-path storage provisioner, and CoreDNS.
Verify it's actually up before moving on:

```bash
sudo k3s kubectl get nodes
# Should show one node, STATUS = Ready
```

**Make `kubectl` usable without `sudo k3s`:**
```bash
mkdir -p ~/.kube
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config
# Now plain `kubectl` works
```

**Common error here:** if `kubectl get nodes` hangs or refuses to connect,
check `sudo systemctl status k3s` — a common cause is simply that k3s is
still starting up (give it 30-60 seconds on first boot) or the kubeconfig
copy step above was skipped/has wrong permissions.

---

## Part D — Platform components: cert-manager and CNPG

These aren't installed by any script in this repo — they're official
upstream installs, applied once.

**cert-manager:**
```bash
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
kubectl -n cert-manager wait --for=condition=available deployment --all --timeout=180s
```

Then the `ClusterIssuer` that tells cert-manager how to actually get
certificates (Let's Encrypt, proven ownership via HTTP challenge through
Traefik):

```bash
kubectl apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt
spec:
  acme:
    email: admin@kargoflow.net
    privateKeySecretRef:
      name: letsencrypt-account-key
    server: https://acme-v02.api.letsencrypt.org/directory
    solvers:
      - http01:
          ingress:
            class: traefik
EOF
```

**CloudNativePG (the Postgres operator — not the database itself yet, just
the operator that knows how to run one):**
```bash
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/main/releases/cnpg-1.24.0.yaml
kubectl -n cnpg-system wait --for=condition=available deployment --all --timeout=180s
```
(Check [the CNPG releases page](https://github.com/cloudnative-pg/cloudnative-pg/releases)
for the current version number before running this — pin to whatever's
current rather than copying a stale version number.)

**Common error here:** CRD installs this size occasionally hit
`metadata.annotations: Too long: may not be more than 262144 bytes` with a
plain `kubectl apply`. If that happens, use:
```bash
kubectl apply --server-side --force-conflicts -f <url>
```

---

## Part E — Bootstrapping the database

This is the step that's easy to get wrong by reinventing it. **The database
schema, roles, and permissions are not Django migrations creating tables from
scratch** — they're a fixed, 9-step SQL bootstrap sequence that lives in the
backend repo itself, at `KargoFlow/docker/postgres/init/`:

```
00-roles.sh               privilege roles + the three application logins
10-bootstrap.sql          database prerequisites
20-schema.sql             the actual approved schema (tables etc.)
30-stored-procedures.sql
35-control-plane-api.sql
40-runtime-grants.sql
45/46-*-repair.sql        targeted repairs for specific modules
50-security-hardening.sql RLS, RBAC engine, hardening
55-global-builder-api.sql
60-runtime-logins.sql     which login maps to which privilege role
90-verify.sql             fails loudly if anything above didn't take
```

**Why this matters:** these files are the single source of truth for the
database. Don't write new SQL to "set up the database" — always run these
exact files, in this exact order, which is exactly what
`scripts/bootstrap-db.sh` in this repo does automatically.

Run it once, from this repo, on the VM:
```bash
cd kargo-k3s-manifests
bash scripts/bootstrap-db.sh
```

**What it actually does, step by step:**
1. Generates random passwords for every DB role + the Django secret key, and
   saves them to `~/.kargoflow.env` (chmod 600) — **this file is the only
   place these generated secrets live outside Kubernetes Secrets. Keep it
   safe, back it up somewhere, don't lose it.**
2. If `kargoflow-db-secrets` already exists in the cluster, it stops
   immediately rather than overwriting it. This guard exists because
   regenerating passwords for an *already-bootstrapped* database would
   desync every pod's login from what Postgres actually has — don't remove
   or bypass this check.
3. Creates three Kubernetes Secrets (`kargoflow-db-superuser`,
   `kargoflow-db-secrets`, `kargoflow-app-secrets`).
4. Applies the CNPG `Cluster` resource (`apps/kargoflow-database/cluster.yaml`
   — currently: 1 instance, Postgres 18.4, 20Gi storage on `local-path`, 1-3GB
   memory). Waits for it to report healthy.
5. Clones the backend repo (just to get the real `docker/postgres/init/`
   files — doesn't run any Django code from it).
6. Copies those files into the running Postgres pod and executes them in
   order, with the generated passwords as environment variables.
7. Verifies the three application roles actually exist.

**Common errors here:**
- *Job says "already bootstrapped," but you need to redo it (e.g. test env)*:
  don't fight the guard — delete the Secret and the CNPG `Cluster` resource
  first (this destroys data), then re-run.
- *`bash: scripts/bootstrap-db.sh: No such file or directory`*: you're not in
  the repo root, or the repo isn't cloned yet on the VM
  (`git clone https://github.com/moversworldca-creator/kargo-k3s-manifests-test.git`).

---

## Part F — ArgoCD: making deploys automatic

Once the database exists, install ArgoCD and point it at this repo:

```bash
bash scripts/install-argocd.sh
```

This installs ArgoCD into the `argocd` namespace, then applies
`argocd-apps/00-root-apps.yaml` — the **"app-of-apps."** This one Application
resource just watches the `argocd-apps/` folder in this same repo, and each
file in there (`kargoflow-database.yaml`, `kargoflow-backend.yaml`,
`kargoflow-frontend.yaml`, `kargoflow-ingress.yaml`, `kargoflow-valkey.yaml`,
`kargoflow-regcred-refresher.yaml`) is its own child Application pointing at
the matching folder under `apps/`. Every one of them has
`automated: {prune: true, selfHeal: true}` — meaning ArgoCD doesn't just
apply changes, it also **removes** anything deleted from git and **reverts**
anything manually changed directly on the cluster that drifted from git. Git
is the only source of truth once this is running.

Get into the UI if you want to see it visually (optional, `kubectl get
applications -n argocd` tells you the same thing from the terminal):
```bash
# Terminal 1, from your own machine:
gcloud compute ssh kargoflow --zone=asia-south1-c --tunnel-through-iap -- -L 8080:localhost:8080
# Terminal 2, on the VM (through that same SSH session):
kubectl -n argocd port-forward svc/argocd-server 8080:443
# Then open https://localhost:8080 in a browser
# Username: admin
# Password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

**The one thing this script can't fully automate:** ArgoCD needs its own
credential to read this *private* GitHub repo — a separate thing from the
CI credential described in Part G. See "Common errors" below; this bit this
deployment hard, twice.

---

## Part G — CI/CD: GitHub Actions building and deploying automatically

Each of the two app repos (`KargoFlow`, `KargoFlow-client`) has a
`.github/workflows/deploy.yml` that, on every push, does:

1. Build the Docker image.
2. Authenticate to Google Cloud **with no stored key at all** — via Workload
   Identity Federation (WIF). GitHub's own OIDC token is exchanged for a
   short-lived GCP access token.
3. Push the image to Artifact Registry
   (`asia-south1-docker.pkg.dev/project-96045fb3-d331-4605-a48/kargoflow/{backend,frontend}`).
4. Clone `kargo-k3s-manifests`, bump the image tag in the relevant
   `overlays/prod/kustomization.yaml`, commit, push.
5. ArgoCD (Part F) picks up that commit and rolls it out. Nobody runs a
   deploy command by hand.

### Setting up WIF (one-time)

```bash
PROJECT=project-96045fb3-d331-4605-a48
PROJECT_NUMBER=831443491276   # gcloud projects describe $PROJECT --format='value(projectNumber)'

# The IAM Service Account Credentials API must be enabled, or every token
# exchange below fails with a permission error that looks unrelated:
gcloud services enable iamcredentials.googleapis.com --project="$PROJECT"

gcloud iam workload-identity-pools create kargoflow-github-pool \
  --project="$PROJECT" --location=global --display-name="GitHub Actions pool"

gcloud iam workload-identity-pools providers create-oidc github-provider \
  --project="$PROJECT" --location=global \
  --workload-identity-pool=kargoflow-github-pool \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
  --attribute-condition="assertion.repository_owner == 'moversworldca-creator'"

# Let the whole pool impersonate the kargoflow service account (restricted by
# the --attribute-condition above, not by a per-value wildcard here):
gcloud iam service-accounts add-iam-policy-binding \
  kargoflow@"$PROJECT".iam.gserviceaccount.com \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/kargoflow-github-pool/*"

gcloud iam service-accounts add-iam-policy-binding \
  kargoflow@"$PROJECT".iam.gserviceaccount.com \
  --role="roles/iam.serviceAccountTokenCreator" \
  --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/kargoflow-github-pool/*"
```

The corresponding block in each `deploy.yml`:
```yaml
permissions:
  contents: read
  id-token: write   # required for WIF - without this, the token exchange has nothing to exchange
steps:
  - id: auth
    uses: google-github-actions/auth@v2
    with:
      workload_identity_provider: projects/831443491276/locations/global/workloadIdentityPools/kargoflow-github-pool/providers/github-provider
      service_account: kargoflow@project-96045fb3-d331-4605-a48.iam.gserviceaccount.com
      token_format: access_token
  - uses: docker/login-action@v3
    with:
      registry: asia-south1-docker.pkg.dev
      username: oauth2accesstoken
      password: ${{ steps.auth.outputs.access_token }}
```

### Common errors hit setting this up (in the order they actually happened)

1. **`iamcredentials.googleapis.com` disabled.** Error message doesn't say
   this clearly — it shows up as a generic permission denial on token
   exchange. Fix: enable the API (command above).
2. **`permission 'iam.serviceAccounts.getAccessToken' denied`, even after the
   bindings above looked right.** Root cause: an earlier attempt used a
   *per-value* wildcard like `principalSet://.../attribute.repository/org/*`
   — that syntax doesn't actually work as a prefix wildcard. The fix is the
   pool-wide form shown above (`.../workloadIdentityPools/POOL_ID/*`),
   relying on `--attribute-condition` to do the actual restriction instead.
3. **`google-github-actions/auth@v2` needs *two* roles on the service
   account**, not one: `roles/iam.workloadIdentityUser` **and**
   `roles/iam.serviceAccountTokenCreator`. Missing either one fails the same
   way, so if the error persists after adding one, check for the other.
4. **A fine-grained GitHub PAT used for the `MANIFESTS_REPO_PAT` secret (the
   one CI uses to push the tag bump back to `kargo-k3s-manifests`) kept
   failing authentication** even after it looked correctly scoped. The real
   cause, every single time it happened during this deployment: the token
   value itself got mangled during copy-paste from GitHub's token page —
   manual text selection in a browser is unreliable for a 90+ character
   string; **always use GitHub's own copy-button/icon**, never drag-select.

---

## Part H — What's actually in this repo, and what ArgoCD does with it

```
kargo-k3s-manifests/
├── argocd-apps/
│   ├── 00-root-apps.yaml         ← the app-of-apps itself
│   └── kargoflow-*.yaml          ← one per child app below
├── apps/
│   ├── kargoflow-database/       ← CNPG Cluster resource (Part E)
│   ├── kargoflow-backend/        ← Django Deployment (base + prod overlay)
│   ├── kargoflow-frontend/       ← React Deployment (base + prod overlay)
│   ├── kargoflow-valkey/         ← Redis-compatible cache, required by the backend
│   ├── kargoflow-ingress/        ← Traefik Ingress + redirect Middleware (Part I below)
│   └── kargoflow-regcred-refresher/  ← see below
├── scripts/
│   ├── bootstrap-db.sh           ← Part E
│   ├── install-argocd.sh         ← Part F
│   ├── migrate.sh                ← one-off Django migration Job
│   └── deploy.sh                 ← manual fallback, not needed once ArgoCD is running
└── docs/
    ├── dns-https-setup.md        ← pending team decision on DNS/Cloudflare
    └── full-deployment-walkthrough.md  ← this file
```

Each `apps/<name>/base/` + `overlays/prod/` pair is a **Kustomize** setup:
`base/` has the real resource definitions, `overlays/prod/kustomization.yaml`
only overrides the image name/tag (that's the file CI edits automatically on
every deploy — nothing else in `base/` normally needs touching for a routine
deploy).

### Why there's a `regcred-refresher` at all

This is specific to running plain k3s on a GCE VM (not GKE). On GKE, pulling
from a private Artifact Registry "just works" because GKE conceals special
metadata that would otherwise let any pod mint a GCP access token. **Plain
k3s on GCE does not conceal that metadata** — any pod can call the VM's own
metadata server and get a short-lived token for whatever identity the VM
itself has. `kargoflow-regcred-refresher` is a CronJob (every 45 minutes)
that does exactly that: mints a token, refreshes a Kubernetes
`imagePullSecret` called `regcred` with it, so kubelet can keep pulling fresh
images without ever storing a long-lived credential anywhere.

**One real bug found and fixed in this exact setup:** its container image
(`google/cloud-sdk:alpine`) does **not** actually bundle `kubectl`, despite
what an earlier version of this file's own comment claimed. The fix was
installing it at runtime (`gcloud components install kubectl --quiet`) as the
first line of the CronJob's script — costs ~2 minutes per run downloading it,
but it's correct. If this ever needs to be faster, switching to directly
downloading the static `kubectl` binary from `dl.k8s.io` instead of going
through `gcloud components` would be quicker.

### Ingress and domains

See `docs/dns-https-setup.md` for the DNS side. On the Kubernetes side: two
real hostnames, `app.kargoflow.net` (tenant app) and `admin.kargoflow.net`
(platform admin) — deliberately kept as two separate domains so their login
sessions can never cross (both use `__Host-` cookies, which are locked to one
exact hostname by the browser itself). This is why `admin.kargoflow.net` also
has a small Traefik `Middleware` that redirects any request that isn't
`/api` or `/platform-admin` straight to `/platform-admin/` — without it,
visiting the bare admin domain loads the *wrong* app bundle (the tenant one)
and login silently fails, because that bundle posts the wrong identity type.
(**A note if `api.kargoflow.net` is adopted later as a single shared domain
for both apps' API calls**: that changes which domain the session cookie gets
set on, and is a real security trade-off against the isolation above — not
just a URL change. Get explicit sign-off on that specific point before
building it, it's a decision, not a default.)

---

## Part I — The rest of the real errors hit during this deployment, and their fixes

These are kept here as a single reference, in case any of them recur:

- **Backend crash-looped with `PASSWORD_RESET_URL must be an https:// URL...`**
  The Django app refuses to boot in production (`DJANGO_DEBUG=false`) without
  this set to a real `https://` URL — even for one-off Jobs like migrations,
  not just the main server. Fix: always set `PASSWORD_RESET_URL` in every Job
  or Deployment that loads Django settings in production mode.
- **Backend crash-looped with `DB_PASSWORD uses an insecure placeholder
  value`, even for jobs running in "migration mode."** The app checks that
  `DB_PASSWORD`/`PLATFORM_DB_PASSWORD` aren't empty/placeholder **before** it
  swaps in the migration-only credentials — so those two must always be set
  to real values too, even though they get overridden a moment later.
- **Every page redirected to itself forever (`net::ERR_TOO_MANY_REDIRECTS`),
  breaking every single API call including login.** Traefik terminates HTTPS
  and talks to the backend pod over plain HTTP internally — completely
  normal — but Django didn't know that, so its "force HTTPS" setting kept
  redirecting an already-HTTPS request to itself. Fix: set
  `SECURE_PROXY_SSL_HEADER_ENABLED=true` so Django trusts Traefik's
  `X-Forwarded-Proto` header.
- **`python manage.py migrate` failed trying to `CREATE TABLE` on tables that
  already existed.** The real schema is loaded once via raw SQL (Part E), not
  by Django — so the *first* migration run needs `--fake-initial`, which
  tells Django "these tables already exist, just record them as applied"
  instead of trying to create them again. Safe to pass on every run, not just
  the first.
- **A Traefik redirect rule silently broke *every* route on a host,
  including ones it was never meant to touch.** Traefik's regex engine
  (Go's RE2) does not support negative-lookahead syntax (`(?!...)`) at all —
  using it doesn't error loudly in a way that's easy to spot; it just
  disables the whole router. Fix: achieve "redirect everything except X and
  Y" by routing X and Y through their own, more specific Ingress paths
  (which always win by path length) and only attaching the redirect to a
  separate, unqualified `/` catch-all.
- **A TLS certificate's `Certificate` resource disappeared while splitting
  one Ingress object into several**, even though the Kubernetes Secret
  holding the actual cert data survived untouched (so HTTPS kept working).
  cert-manager's own ingress-shim controller ties a `Certificate` to the
  specific Ingress object that requested it; deleting/recreating Ingress
  objects in quick succession can orphan it. Fix: a harmless annotation bump
  on the surviving Ingress nudges cert-manager to re-adopt and recreate it.
- **ArgoCD couldn't read this repo at all** (`authentication required:
  Invalid username or token`), even with a freshly generated, correctly
  scoped GitHub token. Same root cause as item 4 in Part G: the token value
  itself got corrupted on copy-paste. Confirmed by testing the token directly
  against `https://api.github.com/user` (should return `200`) *before*
  assuming the Kubernetes/ArgoCD side is broken — that one test alone would
  have saved a lot of back-and-forth.


## Optional localhost access to the production API

The backend supports environment-configured CORS and SameSite cookie policies.
Defaults keep cross-origin access disabled and cookies Strict. These settings
apply to `KargoFlow_Backend`; the separate crew-app backend is not changed.
Deploy the backend with the new `django-cors-headers` dependency and the updated
tenant frontend before enabling access. No GitHub Actions secrets are needed
for these non-secret values. Production continues to use `DJANGO_DEBUG=false`.

To opt in, add this `patches` entry to
`apps/kargoflow-backend/overlays/prod/kustomization.yaml` (merge with existing
patches if present):

```yaml
patches:
  - patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: kargoflow-backend
      spec:
        template:
          spec:
            containers:
              - name: app
                env:
                  - name: CORS_ALLOWED_ORIGINS
                    value: "http://localhost:3000,http://127.0.0.1:3000"
                  - name: CORS_ALLOW_CREDENTIALS
                    value: "true"
                  - name: CSRF_TRUSTED_ORIGINS
                    value: "https://app.kargoflow.net,https://admin.kargoflow.net,http://localhost:3000,http://127.0.0.1:3000"
                  - name: CSRF_COOKIE_SAMESITE
                    value: "None"
                  - name: KARGOFLOW_SESSION_COOKIE_SAMESITE
                    value: "None"
```

Keep `CSRF_COOKIE_SECURE` and `KARGOFLOW_SESSION_COOKIE_SECURE` enabled (their
production defaults). `None` is the literal string above. This cookie policy
change applies to all browser clients of this deployment. Use exact origins
including scheme and port; do not use wildcard origins. `ALLOWED_HOSTS` remains
the API's production hostnames.

Set the local frontend's `VITE_API_URL=https://app.kargoflow.net/api` and restart
Vite. The tenant Axios client already sends credentials and now remembers the
masked `X-CSRFToken` response header in memory, including token rotation after
login. Existing same-origin clients can continue reading the CSRF cookie.
The platform admin frontend has not been adapted for cross-origin use.
Browsers that block third-party cookies can still prevent localhost sessions;
use a local backend or same-site staging setup in that case.

Commit the manifest change to `main`; ArgoCD synchronizes the deployment.
Backend source pushes to `Dev` build the image and bump the production image
tag through the existing workflow. For later origin changes only a manifest
update is needed. To disable access again, remove the patch and let ArgoCD
restore the default empty allowlist and Strict cookies.

Verify an OPTIONS request to `https://app.kargoflow.net/api/auth/csrf/` with
`Origin: http://localhost:3000`, `Access-Control-Request-Method: POST`, and
`Access-Control-Request-Headers: content-type,x-kf-client,x-csrftoken` receives
the exact allowed origin and credentials headers. An unlisted origin must
receive no allow-origin header. In the browser, verify login, a protected
write, reload, and logout; verify writes without a CSRF token are rejected.


### Recovering an empty database with existing Secrets

If the database was recreated and has no application tables, preserve
`kargoflow-db-secrets` and `kargoflow-app-secrets`. After updating this checkout:

```bash
bash scripts/bootstrap-db.sh --recover-empty
```

This explicit recovery mode reads credentials from the existing DB Secret,
refuses databases containing user tables, and runs the existing backend SQL
bootstrap sequence. It does not generate credentials, source `.kargoflow.env`,
replace Secrets, or recreate the cluster. It fetches backend SQL from the
configured backend branch (`Dev` by default); select the intended backend
revision/branch before recovery. This initializes a fresh installation and
does not recover old customer data. If bootstrap fails partway through, do not
rerun the initial schema manually: inspect the error and use the canonical
backend repair or backup restoration procedure.

### Upgrade an existing production database without resetting it

Back up the database before applying schema upgrades. With the updated server
checkout, run:

```bash
bash scripts/bootstrap-db.sh --upgrade
```

This reads existing Kubernetes DB Secrets and copies the canonical
`bootstrap_postgres.sh` plus SQL files from the deployed backend into a temporary
folder on the database's writable data volume. It runs the canonical sequence
as the schema owner with reset explicitly disabled, skips the initial schema
when already installed, and runs verification. Existing data is retained, but
SQL updates may change data, functions, grants, policies, and constraints as
specified by those scripts. Temporary files are removed on exit. It requires
an existing DB Secret, a running backend pod, and a healthy primary database.
It does not fetch source from GitHub or replace Secrets.

After SQL upgrade succeeds, run Django migrations using the deployed image tag:

```bash
BACKEND_IMAGE=$(kubectl -n kargoflow get deployment kargoflow-backend \
  -o jsonpath='{.spec.template.spec.containers[0].image}')
IMAGE_TAG="${BACKEND_IMAGE##*:}" bash scripts/migrate.sh
```

Stop on errors and inspect them before proceeding. This manual upgrade command
does not install an automatic pre-deployment schema update hook.
