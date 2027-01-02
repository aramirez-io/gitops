# gitops

Declarative Kubernetes and OpenShift manifests for a Single Node OpenShift (SNO) cluster managed by **Red Hat OpenShift GitOps (Argo CD)**.

Application source code, `Containerfile` builds, and Trivy CI scans live in separate source repositories—starting with **[aramirez-io/devsecops-demo](https://github.com/aramirez-io/devsecops-demo)**. This repository holds **desired deployment state only** so manifest edits never trigger image rebuilds and `git log` stays strictly a deployment audit trail.

## Architecture

```text
aramirez-io/devsecops-demo            GHCR
  (Source + CI + Trivy) ──────────▶ (Immutable :<commit-sha> images)
                                             │
                                             │ image pull by OpenShift node
                                             ▼
aramirez-io/gitops  ◀── poll (3m) ── Argo CD (openshift-gitops)
  (apps/ + appsets/) ── reconcile ─▶   ├── devsecops-demo-dev  (overlays/dev)
                                       └── devsecops-demo-prod (overlays/prod)
```

Argo CD never builds container images or connects to GHCR—it only reads manifests from this repository and reconciles them against `https://kubernetes.default.svc`. OpenShift pulls container images directly from GHCR.

## Repository Layout

```text
.
├── appsets/
│   ├── dev-apps.yaml                   # Discovers apps/*/overlays/dev  → <app>-dev
│   └── prod-apps.yaml                  # Discovers apps/*/overlays/prod → <app>-prod
├── apps/
│   └── devsecops-demo/
│       ├── base/
│       │   ├── kustomization.yaml
│       │   ├── deployment.yaml         # Hardened Deployment (container: api)
│       │   ├── service.yaml
│       │   ├── route.yaml              # OpenShift Route (omit spec.host to avoid collisions)
│       │   └── networkpolicy.yaml      # default-deny-ingress + allow-from-openshift-ingress
│       └── overlays/
│           ├── dev/
│           │   ├── kustomization.yaml  # nameSuffix: -dev, replicas: 1
│           │   ├── patch-resources.yaml
│           │   └── route-nameref.yaml  # Rewrites Route.spec.to.name when nameSuffix is set
│           └── prod/
│               ├── kustomization.yaml  # nameSuffix: -prod, replicas: 2, pinned SHA tag
│               ├── patch-resources.yaml# requests 100m/128Mi, limits 250m/256Mi
│               └── route-nameref.yaml
└── README.md
```

*Argo CD `ApplicationSet` manifests live under `appsets/` rather than inside `apps/`, keeping every folder under `apps/` standard Kustomize YAML that can be rendered or applied locally with `oc kustomize`.*

## Environments & Overlays

Instead of long-lived `dev` / `prod` Git branches, environments are isolated as **Kustomize overlays** on `main` targeting separate OpenShift namespaces:

| Setting | `base/` | `overlays/dev/` | `overlays/prod/` |
| :--- | :--- | :--- | :--- |
| **Target Namespace** | — | `devsecops-demo-dev` | `devsecops-demo-prod` |
| **Name Suffix** | — | `-dev` | `-prod` |
| **Replicas** | `1` | `1` | `2` |
| **Resources (req / limit)** | `50m`/`64Mi` · `250m`/`128Mi` | Defined in `dev/patch-resources.yaml` | `100m`/`128Mi` · `250m`/`256Mi` |
| **Image Tag** | `ghcr.io/aramirez-io/devsecops-demo` | Pin `newTag` in `kustomization.yaml` | Pinned immutable commit SHA (e.g. `507bba76f9bbac1b89496fd6e8676726c2572859`) |

### Key Manifest Notes
* **Container name matching:** `base/deployment.yaml` names its container `api`. Every `patch-resources.yaml` must reference `metadata.name: devsecops-demo` (base name before `nameSuffix`) and `- name: api`, otherwise Kustomize appends a second container with no `image:` field.
* **OpenShift `Route` suffix handling:** Kustomize's default `nameReference` config does not rewrite `spec.to.name` on `route.openshift.io/v1` `Route` objects. Each overlay includes a local `route-nameref.yaml` so `Route.spec.to.name` stays aligned with the suffixed `Service`. *(Because `dev` and `prod` live in separate namespaces, `nameSuffix` and `route-nameref.yaml` are optional if you later prefer identical unsuffixed object names per namespace.)*
* **Namespace RBAC label:** `ApplicationSet` templates set `managedNamespaceMetadata.labels["argocd.argoproj.io/managed-by"]: openshift-gitops` so newly created namespaces automatically receive the OpenShift GitOps Operator RoleBindings.

## Runtime Security Baseline

Every workload rendered from `apps/devsecops-demo/base/` enforces:
* `automountServiceAccountToken: false`
* `runAsNonRoot: true` and `seccompProfile.type: RuntimeDefault`
* `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, and `capabilities.drop: ["ALL"]`
* HTTP liveness (`/healthz`) and readiness (`/readyz`) probes on port `8080`
* `NetworkPolicy` isolation: `default-deny-ingress` plus `allow-from-openshift-ingress`
* **No plaintext secrets in Git** (if switching a GHCR package or Git repo to private, create cluster Secrets directly via `oc` or adopt an encrypted-in-Git tool such as SOPS or Sealed Secrets)

## Cluster Endpoints (SNO)

| Service | URL |
| :--- | :--- |
| **OpenShift Web Console** | `https://console-openshift-console.apps.sno.lab.local` |
| **OpenShift API** | `https://api.sno.lab.local:6443` |
| **Argo CD UI** | `https://openshift-gitops-server-openshift-gitops.apps.sno.lab.local` |

*(Argo CD UI access maps the OpenShift `cluster-admins` group to `role:admin`.)*

## Operations

### Bootstrap ApplicationSets (One-Time)
```bash
oc apply -f appsets/dev-apps.yaml
oc apply -f appsets/prod-apps.yaml
```

### Validate Overlays Locally Before Pushing
```bash
oc kustomize apps/devsecops-demo/overlays/dev
oc kustomize apps/devsecops-demo/overlays/prod
```

### Promote a Release or Roll Back
1. **Promote to `dev`:** Update `images[].newTag` in `apps/devsecops-demo/overlays/dev/kustomization.yaml` to the passing commit SHA from `aramirez-io/devsecops-demo`.
2. **Promote to `prod`:** Open a pull request against `main` updating `images[].newTag` in `apps/devsecops-demo/overlays/prod/kustomization.yaml` to the same tested SHA and merge once reviewed.
3. **Roll back:** Revert the promotion commit (`git revert <commit-sha>`) and merge via PR—Argo CD reconciles back to the previous image tag automatically.

### Onboarding a New Application
1. Create a source repo with its own `Containerfile` and CI/Trivy workflow pushing immutable `:<commit-sha>` tags to GHCR.
2. Add `apps/<app-name>/base/` and `apps/<app-name>/overlays/{dev,prod}/` here.
3. Push to `main`—`dev-apps` and `prod-apps` automatically discover the new folders and create `<app-name>-dev` and `<app-name>-prod` Applications and namespaces.

### Troubleshooting Commands
```bash
# List active Applications and source paths
oc get applications -n openshift-gitops \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,PATH:.spec.source.path,NAMESPACE:.spec.destination.namespace

# Force an immediate ApplicationSet refresh
oc annotate applicationset dev-apps -n openshift-gitops \
  argocd.argoproj.io/application-set-refresh="$(date +%s)" --overwrite

# Check ApplicationSet generator conditions / errors
oc get applicationset -n openshift-gitops -o jsonpath='{range .items[*]}{.metadata.name}{": "}{.status.conditions[?(@.type=="ErrorOccurred")].message}{"\n"}{end}'

# Inspect deployed resources and runtime hardening
oc get deploy,svc,route,networkpolicy -n devsecops-demo-prod
```
