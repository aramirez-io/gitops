# Hardened DevSecOps Microservice (OpenShift GitOps)

[![Build, Scan, and Push](https://github.com/aramirez-io/gitops/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/aramirez-io/gitops/actions/workflows/ci.yml)

A hardened Python/FastAPI microservice built on Red Hat UBI 9, vulnerability-gated in GitHub Actions with Trivy, published to GitHub Container Registry (GHCR), and deployed declaratively to Single-Node OpenShift (SNO) via Red Hat OpenShift GitOps (Argo CD).

---

## Architecture & Delivery Flow

```text
  Developer (WSL / Podman)
            │
            ▼  git push (main)
  GitHub (aramirez-io/gitops)
            │
            ▼  GitHub Actions (.github/workflows/ci.yml)
  Build UBI 9 Image ──▶ Trivy CVE Gate (CRITICAL, HIGH)
                              │  pass (exit 0)
                              ▼
                  GHCR (ghcr.io/aramirez-io/gitops/devsecops-demo)
                  tags: :latest, :<commit-sha>
                              │
                              ▼  Image pull
  OpenShift SNO 4.x ◀── Argo CD (openshift-gitops)
  namespace: devsecops-demo   syncs deploy/ (prune + self-heal)
    ├── NetworkPolicy (default-deny + ingress-only)
    ├── Deployment (restricted-v2 SCC, read-only rootfs, non-root)
    ├── Service (TCP 8080)
    └── Route (edge TLS termination, HTTP → HTTPS redirect)
```

**Reference Lab Platform:** Single-Node OpenShift 4.x running on Proxmox VE with `htpasswd` authentication, internal image registry enabled, and local DNS/DHCP backed by Pi-hole (Quad9 upstream + DNSSEC).

---

## Security Controls

| Layer | Control | Implementation |
| :--- | :--- | :--- |
| **Container Image** | Minimal enterprise base & pinned deps | `registry.access.redhat.com/ubi9/python-311:latest`; pinned `fastapi==0.115.6` and `uvicorn==0.34.0` |
| **Container Runtime** | Non-root, OpenShift arbitrary-UID ready | `USER 1001` locally; group `0` (`g=u`) permissions on `/opt/app-root/src` |
| **Supply Chain (CI)** | Automated CVE gate before publish | Trivy scan (`aquasecurity/trivy-action@v0.36.0`) fails build (`exit-code: 1`) on fixable `CRITICAL` / `HIGH` CVEs |
| **Pod / SCC Hardening** | OpenShift `restricted-v2` compliance | `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false` |
| **Network Isolation** | Default-deny microsegmentation | `default-deny-ingress` policy paired with explicit allow from `network.openshift.io/policy-group: ingress` on TCP `8080` |
| **Transport Security** | Enforced HTTPS ingress | OpenShift `Route` with `edge` TLS termination and `insecureEdgeTerminationPolicy: Redirect` |
| **Operations (GitOps)** | Declarative drift remediation | Argo CD `automated` sync with `prune: true` and `selfHeal: true` |

---

## Repository Structure

```text
.
├── .dockerignore                  # Excludes VCS, manifests, and secrets from image builds
├── .gitignore                     # Prevents committing caches, .env, kubeconfig, or htpasswd files
├── .github/
│   └── workflows/
│       └── ci.yml                 # Build, Trivy scan gate, and GHCR publish pipeline
├── app/
│   ├── main.py                    # FastAPI service (/healthz, /readyz, /security-check)
│   └── requirements.txt           # Pinned Python dependencies
├── deploy/
│   ├── deployment.yaml            # Hardened Deployment, probes, and resource limits
│   ├── networkpolicy.yaml         # Default-deny ingress + OpenShift router allow rule
│   ├── route.yaml                 # TLS-enforced OpenShift Route
│   └── service.yaml               # ClusterIP Service (8080 → 8080)
├── Containerfile                  # Hardened UBI 9 container definition
└── README.md
```

---

## API Endpoints

| Method & Path | Purpose | Expected Response |
| :--- | :--- | :--- |
| `GET /healthz` | Liveness probe | `{"status": "ok"}` |
| `GET /readyz` | Readiness probe | `{"status": "ready"}` |
| `GET /security-check` | Runtime posture verification | Pod hostname, UID/GID, root filesystem write check, app version |

Example `/security-check` output inside OpenShift (showing an arbitrary OpenShift-assigned UID and immutable root filesystem):

```json
{
  "hostname": "devsecops-demo-xxxxxxxxxx-xxxxx",
  "uid": 1000720000,
  "gid": 0,
  "root_fs_writable": false,
  "app_version": "1.0.0"
}
```

---

## Local Build & Hardened Test (Podman / WSL)

Build the image and run it locally under the same runtime constraints enforced by OpenShift:

```bash
podman build -f Containerfile -t devsecops-demo:1.0.0 .

podman run --rm -d --name devsecops-test \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  -p 127.0.0.1:8080:8080 \
  devsecops-demo:1.0.0
```

Verify the endpoints from WSL (using `127.0.0.1` avoids IPv6 `localhost` binding mismatches with rootless Podman):

```bash
curl -s [http://127.0.0.1:8080/healthz](http://127.0.0.1:8080/healthz)
curl -s [http://127.0.0.1:8080/security-check](http://127.0.0.1:8080/security-check)
```

Expect `"uid": 1001` and `"root_fs_writable": false`. Clean up afterward with `podman stop devsecops-test`.

---

## CI/CD Pipeline

Every push to `main` triggers `.github/workflows/ci.yml`:

1. Authenticates to `ghcr.io` with the repository `GITHUB_TOKEN` (`packages: write`).
2. Builds `./Containerfile` using `docker/build-push-action@v6`.
3. Scans the local image with Trivy (`ignore-unfixed: true`, `severity: CRITICAL,HIGH`, `exit-code: "1"`).
4. Pushes `ghcr.io/aramirez-io/gitops/devsecops-demo:latest` and `ghcr.io/aramirez-io/gitops/devsecops-demo:<commit-sha>` only if the scan passes.

> **Package Visibility:** Newly published GHCR packages default to **Private**. Set the `gitops` package visibility to **Public** under GitHub **Packages → Package settings** (or configure an OpenShift `imagePullSecret`) before deploying.

---

## Deployment (OpenShift GitOps / Argo CD)

Apply the Argo CD `Application` resource to continuously reconcile `deploy/` into the `devsecops-demo` namespace:

```bash
oc apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: devsecops-demo
  namespace: openshift-gitops
spec:
  project: default
  source:
    repoURL: [https://github.com/aramirez-io/gitops.git](https://github.com/aramirez-io/gitops.git)
    targetRevision: main
    path: deploy
  destination:
    server: [https://kubernetes.default.svc](https://kubernetes.default.svc)
    namespace: devsecops-demo
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF
```

### Verify Live Posture

```bash
oc get pods,svc,route,networkpolicy -n devsecops-demo
curl -sk [https://devsecops-demo-devsecops-demo.apps.sno.lab.local/security-check](https://devsecops-demo-devsecops-demo.apps.sno.lab.local/security-check)
```

Replace `apps.sno.lab.local` if your cluster uses a different ingress base domain. Confirm the pod runs with an arbitrary non-zero UID and `"root_fs_writable": false`.

---

## Roadmap

- Pin deployments by immutable SHA256 digest and update tags automatically via CI or image updater
- Sign container images with Cosign and publish SPDX/CycloneDX SBOM artifacts on each run
- Reorganize manifests under `apps/` with Kustomize overlays (`base/` and `overlays/`) as additional lab services are onboarded
- Enforce branch protection and PR-only merges to `main` with required Trivy status checks
