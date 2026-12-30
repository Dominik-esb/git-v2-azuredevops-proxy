# git-v2-azuredevops-proxy

[![CI](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/actions/workflows/ci.yml/badge.svg)](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/actions/workflows/ci.yml)
[![Security](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/actions/workflows/security.yml/badge.svg)](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/actions/workflows/security.yml)
[![Release](https://img.shields.io/github/v/release/Dominik-esb/git-v2-azuredevops-proxy?logo=github)](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/releases/latest)
[![Docker Pulls](https://img.shields.io/docker/pulls/dominikesb/git-v2-azuredevops-proxy?logo=docker)](https://hub.docker.com/r/dominikesb/git-v2-azuredevops-proxy)
[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/git-v2-azuredevops-proxy)](https://artifacthub.io/packages/search?repo=git-v2-azuredevops-proxy)
[![License](https://img.shields.io/github/license/Dominik-esb/git-v2-azuredevops-proxy)](LICENSE)

A Git Smart HTTP server with **protocol v2** in front of Azure DevOps, which only speaks protocol v1.

Azure DevOps does not support Git protocol v2. Tools that require it — for example
[Grafana Git Sync](docs/grafana.md) — cannot talk to Azure DevOps directly. This proxy keeps a
mirror of your repositories, serves clones and fetches with protocol v2, and forwards pushes to
Azure DevOps.

```
git client (v2)  ──▶  git-v2-azuredevops-proxy  ──▶  Azure DevOps (v1)
```

## Features

- **Protocol v2** clones and fetches, served from a local mirror
- **Push forwarding** — pushes and branch deletions go straight to Azure DevOps
- **Several repositories** per instance — listed, or **discovered** from a whole Azure DevOps organization or project with include/exclude filters, picked up automatically when created
- **Access tokens** per repository, per project, or one for everything (from a Kubernetes Secret)
- **Built for many repositories** — parallel syncs, branch-limited mirrors, and repositories that go away are archived after a grace period instead of deleted
- **Azure DevOps authentication** with a PAT, or with Microsoft Entra (workload identity or client secret) — no PAT to rotate
- **IP allowlist** — limit access to CIDR ranges, also behind an ingress or gateway
- **HTTP and HTTPS**, with an auto-generated self-signed certificate or your own
- **Status page** — a read-only page at `/` with the live data flow, a searchable repository list, and what discovery skipped and why
- **Helm chart** on ghcr.io — Gateway API (HTTPRoute, ListenerSet) and Ingress, Pod Security `restricted`
- **Kubernetes manifests** — a kustomize base plus one overlay per authentication method
- Small Alpine-based, multi-arch image (`linux/amd64`, `linux/arm64`) with SBOM and provenance

## How it works

| Direction | Trigger | Mechanism |
|---|---|---|
| Azure DevOps → proxy | Every `SYNC_INTERVAL` seconds | Background `git fetch` into a mirror |
| Proxy → Azure DevOps | Every client push | A `post-receive` hook forwards the push |

## Quick start

```bash
docker run -d --name git-v2-proxy \
  -p 7080:8080 -p 7443:8443 \
  -e AZURE_DEVOPS_URL=https://dev.azure.com/<org>/<project>/_git/<repo> \
  -e AZURE_PAT=<pat> \
  -v git-repos:/repos \
  dominikesb/git-v2-azuredevops-proxy:2
```

The proxy prints a generated access token per repository to its log:

```bash
docker logs git-v2-proxy | grep -A5 '\[credentials\]'
```

Then clone with protocol v2, using the repository name as user name and the token as password:

```bash
git -c protocol.version=2 clone http://<repo>:<token>@localhost:7080/<repo>.git
```

Pushes to that clone are forwarded to Azure DevOps.

### Several repositories

Mount a `repos.conf` with one repository per line. The local path is derived from the
repository name, so `…/_git/repo1` is served at `/repo1.git`:

```
# <AZURE_DEVOPS_URL>                              <PAT>
https://dev.azure.com/myorg/myproject/_git/repo1  pat1here
https://dev.azure.com/myorg/myproject/_git/repo2  pat2here
```

A line without a PAT uses `AZURE_PAT`, so one PAT can serve several repositories.

With [`docker-compose.yml`](docker-compose.yml):

```bash
cp repos.conf.example repos.conf   # contains PATs: keep it secret, never commit it
docker compose up -d
```

## Discovering repositories

Instead of listing repositories, point the proxy at an Azure DevOps organization or project.
It mirrors every repository that matches the filters, picks up new ones on each scan, and serves
them at `/<project>/<repo>.git`:

```bash
docker run -d --name git-v2-proxy -p 7080:8080 \
  -e DISCOVERY_URL=https://dev.azure.com/<org> \
  -e DISCOVERY_INCLUDE='Grafana/* re:^.*-dashboards$' \
  -e DISCOVERY_EXCLUDE='*/archive-*' \
  -e AZURE_PAT=<pat> \
  -e GIT_PROXY_TOKEN_SCOPE=project \
  -v git-repos:/repos \
  dominikesb/git-v2-azuredevops-proxy:2
```

- **Filters** match `<project>/<repo>`: shell globs (`Grafana/*`), or extended regular expressions
  prefixed with `re:`. `DISCOVERY_EXCLUDE` wins over `DISCOVERY_INCLUDE`.
- **Skipped automatically:** disabled repositories, forks and empty repositories (the last two can
  be switched on). The status page lists every skipped repository with the reason.
- **Repositories that go away** — deleted in Azure DevOps, or no longer matching the filters — keep
  being served for `ARCHIVE_AFTER` (7 days by default), then move to `/repos/.archive`. Nothing is
  ever deleted. If the API call fails, the previous list is kept, so an outage never looks like
  every repository was deleted.
- Repositories listed in `repos.conf` still work alongside discovery and keep their `/<repo>.git` paths.

The identity needs **Code (Read & Write)** on the projects: read to list and mirror, write to
forward pushes.

### Access tokens for many repositories

`GIT_PROXY_TOKEN_SCOPE` decides which token opens which repository:

| Scope | User name | One token for |
|---|---|---|
| `repo` (default) | the repository path, e.g. `Grafana/dashboards` | each repository |
| `project` | the Azure DevOps project | all repositories of a project |
| `global` | `GIT_PROXY_USER` (`git`) | every repository. Set `GIT_PROXY_TOKEN` to supply it, e.g. from a Kubernetes Secret that Grafana reads too |

Generated tokens are kept in the volume and printed to the log once. A token only opens the
repositories its scope covers.

### Large repositories

- `MIRROR_BRANCHES` mirrors only the listed branches (`main release/*`); `MIRROR_TAGS=false` skips tags.
- `SYNC_PARALLEL` fetches several repositories at once.
- A blob-less ("partial") mirror is not offered: git refuses to serve clients from one.

## Status page

Open the proxy's root URL (e.g. `http://localhost:7080/`) for a read-only status page. Each
repository is drawn as Azure DevOps → mirror → clients; an edge turns blue after a sync, orange
after a forwarded push and red when the last one failed, labelled with how long ago it happened.
Below that, a searchable table lists the last sync and push of every repository, with a filter
for failing ones and ones going away, and — with discovery — the repositories that were skipped
and why. With more than 12 repositories the graph shows one row per project. The page refreshes
itself every few seconds.

![Status page with the animated data flow and per-repository sync and push times](docs/images/status-page.jpg)

![Status page with discovery: one graph row per project, one project with a failing repository](docs/images/status-page-discovery.jpg)

The page and its data (`/status.json`) show repository names, timestamps and short failure
reasons only — no URLs, tokens or repository content — and need no login. Set `STATUS_PAGE=off` to disable both.

## Configuration

| Variable | Default | Description |
|---|---|---|
| `AZURE_DEVOPS_URL` | — | Single-repo mode: the repository URL, used when no `repos.conf` is mounted |
| `AZURE_PAT` | — | Single-repo mode: the PAT for `AZURE_DEVOPS_URL` |
| `REPOS_CONF` | `/etc/git-proxy/repos.conf` | Path of the multi-repo config |
| `SYNC_INTERVAL` | `60` | Seconds between background fetches from Azure DevOps |
| `DISCOVERY_URL` | — | Mirror every repository of `https://dev.azure.com/<org>` or `https://dev.azure.com/<org>/<project>` that matches the filters |
| `DISCOVERY_INCLUDE` | `*` | Patterns for `<project>/<repo>`, comma- or space-separated: globs, or `re:<regex>` |
| `DISCOVERY_EXCLUDE` | — | Same syntax; wins over `DISCOVERY_INCLUDE` |
| `DISCOVERY_INTERVAL` | `300` | Seconds between scans |
| `DISCOVERY_INCLUDE_FORKS` | `false` | Also mirror forks |
| `DISCOVERY_INCLUDE_EMPTY` | `false` | Also mirror empty repositories |
| `ARCHIVE_AFTER` | `604800` | Seconds a repository that is no longer configured or discovered is still served before it moves to `/repos/.archive`. `0`: never |
| `GIT_PROXY_TOKEN_SCOPE` | `repo` | `repo`, `project` or `global` — see [Access tokens](#access-tokens-for-many-repositories) |
| `GIT_PROXY_USER` | `git` | User name for the `global` scope |
| `GIT_PROXY_TOKEN` | — | Token for the `global` scope; generated when empty |
| `MIRROR_BRANCHES` | — | Mirror only these branches, e.g. `main release/*`. Empty: every ref |
| `MIRROR_TAGS` | `true` | Mirror tags |
| `SYNC_PARALLEL` | `4` | Repositories fetched at the same time |
| `GIT_PROXY_AUTH` | `basic` | `basic`: access tokens (see `GIT_PROXY_TOKEN_SCOPE`), printed to the log. `none`: no authentication on the git endpoints — anyone who can reach the proxy can then **push** to Azure DevOps as its identity, so only use it behind a NetworkPolicy (see [`k8s/components/network-policy`](k8s/components/network-policy)) |
| `ALLOWED_CIDRS` | — | Only these client addresses may use the git endpoints and the status page: IPv4/IPv6 addresses or CIDR ranges, comma- or space-separated. Empty: every address — see [IP allowlist](#ip-allowlist) |
| `TRUSTED_PROXIES` | — | Reverse proxies whose `X-Forwarded-For` header is believed, same syntax |
| `UPSTREAM_AUTH` | `auto` | `auto`: Entra when its variables are complete, otherwise PAT. Set `pat` or `entra` to choose explicitly — recommended on AKS, where the workload identity webhook injects the `AZURE_*` variables into any labelled pod |
| `AZURE_CLIENT_ID` | — | Entra: client ID of the app registration or managed identity |
| `AZURE_TENANT_ID` | — | Entra: tenant ID |
| `AZURE_FEDERATED_TOKEN_FILE` | — | Entra workload identity: path of the projected service account token |
| `AZURE_CLIENT_SECRET` | — | Entra client secret. Ignored when `AZURE_FEDERATED_TOKEN_FILE` is set |
| `AZURE_AUTHORITY_HOST` | `https://login.microsoftonline.com/` | Entra authority, for sovereign clouds |
| `STATUS_PAGE` | `on` | `on`: read-only status page at `/` and `/status.json`. `off`: both return 404 |
| `HTTP_PORT` | `8080` | HTTP port inside the container. Ports below 1024 only work where the runtime lets unprivileged processes bind them |
| `HTTPS_PORT` | `8443` | HTTPS port inside the container |

## Authenticating to Azure DevOps

| Method | Use when | Variables |
|---|---|---|
| Personal Access Token | Anywhere; simplest | `AZURE_PAT`, or per repository in `repos.conf` |
| Entra workload identity | Kubernetes with a public OIDC issuer (e.g. AKS) — no secret at all | `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_FEDERATED_TOKEN_FILE` |
| Entra client secret | Docker, or Kubernetes without workload identity | `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_CLIENT_SECRET` |

**PAT** — needs **Code → Read & Write** on the repository.

**Entra** — the proxy exchanges its credential for an Azure DevOps access token, sends it as a
bearer header only to the Azure DevOps hosts in `repos.conf`, and refreshes it before it expires.
`repos.conf` lines need only the URL. The identity must be added to the Azure DevOps organization
with **Contribute** on the repository: with Read only, mirroring works but every push fails with
`TF401027 ... 'GenericContribute' permission`.

For workload identity you also need an Entra app registration or managed identity with a
federated credential for the proxy's service account (audience `api://AzureADTokenExchange`).
Complete examples: [`k8s/entra-workload-identity`](k8s/entra-workload-identity) and
[`k8s/entra-client-secret`](k8s/entra-client-secret).

## HTTPS

HTTPS is served on container port `8443`. On first start the proxy generates a self-signed
certificate (valid 10 years):

```bash
git -c http.sslVerify=false clone https://<repo>:<token>@localhost:7443/<repo>.git
```

To use your own certificate, mount `tls.crt` and `tls.key` into `/etc/git-proxy/tls/` (see the
commented lines in [`docker-compose.yml`](docker-compose.yml)).

## Kubernetes

### Helm

```bash
helm install git-proxy oci://ghcr.io/dominik-esb/charts/git-v2-azuredevops-proxy \
  --namespace git-proxy --create-namespace \
  --set 'repos[0]=https://dev.azure.com/<org>/<project>/_git/<repo>' \
  --set upstream.pat.value=<pat>
```

The chart supports all three authentication methods, several repositories, Gateway API
(an HTTPRoute, or its own ListenerSet on a shared Gateway) and Ingress, and meets Pod Security
`restricted`. See the [chart README](charts/git-v2-azuredevops-proxy/README.md) for every option.

### Kustomize

[`k8s/`](k8s) is a kustomize base with one overlay per authentication method. The Deployment
lives in the base; each overlay only adds its credential.

| Path | Contents |
|---|---|
| [`k8s/base`](k8s/base) | Namespace, PVC, Service and Deployment, shared by all overlays |
| [`k8s/pat`](k8s/pat) | Adds `AZURE_PAT` from a Secret |
| [`k8s/entra-workload-identity`](k8s/entra-workload-identity) | Adds a ServiceAccount, the projected token and the workload identity variables |
| [`k8s/entra-client-secret`](k8s/entra-client-secret) | Adds the Entra variables and `AZURE_CLIENT_SECRET` from a Secret |
| [`k8s/components/network-policy`](k8s/components/network-policy) | Optional: admits traffic only from Grafana pods. Recommended with `GIT_PROXY_AUTH=none` |
| [`k8s/components/gateway-listenerset`](k8s/components/gateway-listenerset) | Optional, Gateway API ≥ v1.5: a ListenerSet with the proxy's own hostname and TLS certificate on a shared Gateway, plus its HTTPRoute |
| [`k8s/components/gateway-httproute`](k8s/components/gateway-httproute) | Optional, Gateway API: an HTTPRoute on a listener of an existing Gateway |

```bash
# 1. Set AZURE_DEVOPS_URL (and the image tag, if needed) in k8s/base/deployment.yaml
# 2. Fill in the overlay's secret.yaml or <client-id>/<tenant-id> — see its kustomization.yaml
kubectl apply -k k8s/pat      # or k8s/entra-workload-identity, k8s/entra-client-secret
```

Components are enabled in the overlay's `kustomization.yaml` (`components: [../components/…]`);
each component's `kustomization.yaml` lists what to fill in. For a ListenerSet, the shared
Gateway has to allow it once with `spec.allowedListeners.namespaces.from`.

For several repositories, mount a `repos.conf` Secret outside `/etc/git-proxy` and point
`REPOS_CONF` at it. The proxy writes its certificate and Entra token to `/etc/git-proxy`, so that
directory must stay writable.

The Service is `ClusterIP`; add an Ingress or use `LoadBalancer` to expose it outside the cluster.

## Security

The container runs as an unprivileged user (uid/gid `10001`) with no Linux capabilities, and
writes only to `/repos`, `/etc/git-proxy` and `/tmp`, so the root filesystem can be read-only.
The Kubernetes examples meet Pod Security `restricted` (`runAsNonRoot`, all capabilities dropped,
`readOnlyRootFilesystem`, `seccompProfile: RuntimeDefault`).

nginx, fcgiwrap and the entrypoint share that one user, so the web server can read the proxy's
credentials (the per-repository access tokens, a PAT or the Entra access token). Limit who can
reach the proxy — e.g. with an [IP allowlist](#ip-allowlist) or
[`k8s/components/network-policy`](k8s/components/network-policy) — and keep the volume private.

### IP allowlist

`ALLOWED_CIDRS` limits who can clone, push and see the status page, in addition to the access
tokens:

```bash
-e ALLOWED_CIDRS="10.0.0.0/8, 192.168.1.20, 2001:db8::/32"
```

Everyone else gets a 403. `/health` always answers, so probes and load balancers keep working. An
entry that is not an address or CIDR range stops the container at startup with an error.

The proxy has to see the client's own address:

- **Behind a reverse proxy** (ingress, gateway, load balancer) every connection comes from that
  proxy. Set `TRUSTED_PROXIES` to its addresses, and the client is taken from `X-Forwarded-For`
  instead. List only the reverse proxies: anyone at those addresses can claim to be any client.
  The header is ignored from everyone else.
- **Docker Desktop and rootless Docker** can replace the client's address with the Docker network's
  gateway. The access log (`docker logs`) shows the address the proxy sees.
- **Kubernetes:** see the [chart README](charts/git-v2-azuredevops-proxy/README.md#security).

> [!WARNING]
> **Upgrading from 1.x:** 2.0 listens on **8080** instead of 80, and a `/repos` volume written by
> a 1.x image must be re-owned by uid 10001 once. See [Upgrading to 2.0](docs/upgrading-to-v2.md).

Please report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## Guides

- [Grafana Git Sync with Azure DevOps](docs/grafana.md) — sync dashboards between Grafana and an Azure DevOps repository through the proxy
- [Upgrading to 2.0 (non-root)](docs/upgrading-to-v2.md) — port change and one-time volume ownership fix

## Troubleshooting

- **Verify protocol v2:** `GIT_TRACE_PACKET=1 git -C <repo> fetch 2>&1 | grep 'version 2'`
- **Logs:** `docker logs -f git-v2-proxy`, or `kubectl logs -n git-proxy deploy/git-proxy`
- **Push fails with `TF401027`:** the identity has Read but not Contribute on the repository
- **Shallow clones** (`git clone --depth 1`) are not supported yet and fail with `expected 'packfile', received 'shallow-info'`

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). Please report security
issues privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
