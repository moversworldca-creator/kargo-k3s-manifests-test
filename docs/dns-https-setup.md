# KargoFlow: DNS + HTTPS setup (team decision needed)

## Current state

The app is fully deployed and running on the VM (`kargoflow`, zone `asia-south1-c`,
GCP project `project-96045fb3-d331-4605-a48`): backend, frontend, database, cache
and ArgoCD GitOps are all healthy. The only thing not working yet is HTTPS on
`app.kargoflow.net` (tenant) / `admin.kargoflow.net` (platform admin) — these
are the two real hostnames (matching `deploy/Caddyfile` in KargoFlow-client,
which deliberately splits them so __Host- session cookies can never leak
between the tenant app and the platform admin). The ingress manifest in this
repo (`apps/kargoflow-ingress/ingress.yaml`) now routes both.

**Why HTTPS isn't up yet:** DNS for both hostnames already exists and resolves,
but to Cloudflare's proxy IPs (`104.21.x.x` / `172.67.x.x`), not to the VM's
own IP. Let's Encrypt's HTTP-01 challenge (used to prove domain ownership and
issue the cert) needs to reach the VM directly — it hits Cloudflare's edge
instead and gets a 404, so the certificates (`kargoflow-app-tls`,
`kargoflow-admin-tls`) stay stuck in `Issuing`.

The app is reachable right now over plain HTTP via the VM's current IP
(`34.93.77.0` — **this IP is ephemeral and changes if the VM stops/restarts**,
since the GCP project is on the free trial, which doesn't allow reserving a
static external IP).

Pick one of the two options below. Both end with a working `https://kargoflow.net`.

---

## Option A — Static IP + direct DNS (recommended, needs billing enabled)

Simplest and most standard setup. Requires moving the GCP project off the free
trial onto a billing account (reserving a static IP is a paid feature).

**Steps:**
1. Enable billing on `project-96045fb3-d331-4605-a48`.
2. Reserve the VM's current ephemeral IP as static:
   ```
   gcloud compute addresses create kargoflow-ip --project=project-96045fb3-d331-4605-a48 \
     --region=asia-south1 --addresses=<current-ip>
   ```
   (or reserve a new static IP and re-point the VM's network interface to it)
3. In your DNS provider (wherever `kargoflow.net` is registered/managed — looks
   like Cloudflare today):
   - Update the `A` record for `app.kargoflow.net` and `admin.kargoflow.net` to
     point at the static IP.
   - If using Cloudflare for DNS, set the record to **DNS only** (grey cloud),
     not **Proxied** (orange cloud) — the orange-cloud proxy is what's
     currently blocking the HTTP-01 challenge.
4. Wait for DNS propagation (`nslookup kargoflow.net 8.8.8.8` should show the
   static IP).
5. Nothing else to do — cert-manager is already configured (`ClusterIssuer
   letsencrypt`, HTTP-01 via the Traefik ingress) and will automatically detect
   the fixed DNS and issue the certificate within a few minutes. No manifest
   changes needed for this option.

**Trade-off:** loses Cloudflare's CDN/caching/DDoS protection in front of the
site, since traffic goes straight to the VM.

---

## Option B — Keep Cloudflare proxy (orange cloud), switch to DNS-01

Keeps Cloudflare's proxy/CDN/DDoS protection in front of the app. Requires a
one-time reconfiguration of cert-manager to prove domain ownership via DNS
instead of HTTP, which works fine behind a proxy. Does not require GCP billing
or a static IP (though the VM's IP still changing on restart means you'd want
to keep DNS pointed at *something* stable in front of it regardless, e.g. via
a GCP network load balancer, or just accept re-pointing the Cloudflare-proxied
record on restart).

**Steps:**
1. In Cloudflare, create an API token scoped to `kargoflow.net` only, with
   permission **Zone → DNS → Edit** (Cloudflare dashboard → My Profile → API
   Tokens → Create Token → "Edit zone DNS" template, restrict to this zone).
2. Store it as a Kubernetes secret on the cluster:
   ```
   kubectl create secret generic cloudflare-api-token -n cert-manager \
     --from-literal=api-token=<the-token>
   ```
3. Replace the existing `ClusterIssuer` (currently HTTP-01 only) with a DNS-01
   solver for the `kargoflow.net` domains:
   ```yaml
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
         - dns01:
             cloudflare:
               apiTokenSecretRef:
                 name: cloudflare-api-token
                 key: api-token
           selector:
             dnsZones:
               - "kargoflow.net"
   ```
   (apply with `kubectl apply -f`, or add it into this repo under GitOps if you
   want ArgoCD to manage it going forward — this covers both `app.` and
   `admin.` subdomains automatically since the zone is `kargoflow.net`)
4. Keep DNS records **Proxied** (orange cloud) in Cloudflare for
   `app.kargoflow.net` and `admin.kargoflow.net`, pointed at whatever the
   current VM IP is.
5. cert-manager will create a short-lived `TXT` record via the Cloudflare API
   to prove ownership — no HTTP traffic involved, works fine through the proxy.
   Certificate should issue within a few minutes of applying the new
   `ClusterIssuer`.

**Trade-off:** one extra credential to manage (the Cloudflare API token, kept
in the cluster, not committed to git); DNS record still needs to be manually
re-pointed if the VM's IP changes on restart (same caveat as today, just with
HTTPS intact in front of whatever IP is live).

---

## Either way

Nothing about the app itself (backend, frontend, database, CI/CD) needs to
change for either option — this is purely a DNS + cert-manager decision. Let
me know which one the team picks and I'll do the Kubernetes-side part (Option
A needs none; Option B needs the `ClusterIssuer` + secret applied).
