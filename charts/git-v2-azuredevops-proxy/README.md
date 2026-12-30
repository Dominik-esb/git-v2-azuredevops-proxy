# git-v2-azuredevops-proxy

[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/git-v2-azuredevops-proxy)](https://artifacthub.io/packages/search?repo=git-v2-azuredevops-proxy)

A Git Smart HTTP server with **protocol v2** in front of Azure DevOps, which only speaks protocol
v1. It mirrors your repositories, serves clones and fetches with protocol v2, and forwards pushes
to Azure DevOps — for example so that [Grafana Git Sync](https://github.com/Dominik-esb/git-v2-azuredevops-proxy/blob/main/docs/grafana.md)
can work with Azure DevOps.

Source and full documentation: <https://github.com/Dominik-esb/git-v2-azuredevops-proxy>

## Install

```bash
helm install git-proxy oci://ghcr.io/dominik-esb/charts/git-v2-azuredevops-proxy \
  --namespace git-proxy --create-namespace \
  --set 'repos[0]=https://dev.azure.com/<org>/<project>/_git/<repo>' \
  --set upstream.pat.value=<pat>
```

The release notes print the in-cluster URL and how to read the generated access tokens.

## Mirroring a whole organization or project

```yaml
# values.yaml - every Grafana repository of an organization, one token for all of them
discovery:
  enabled: true
  url: https://dev.azure.com/myorg          # or https://dev.azure.com/myorg/myproject
  include: ["Grafana/*", "re:^.*-dashboards$"]
  exclude: ["*/archive-*"]
proxyToken:
  scope: global
  existingSecret: grafana-git-token         # Grafana reads the same Secret
upstream:
  auth: entraWorkloadIdentity
  entra:
    clientId: 00000000-0000-0000-0000-000000000000
    tenantId: 00000000-0000-0000-0000-000000000000
```

New repositories are mirrored on the next scan and served at `/<project>/<repo>.git`. Disabled
repositories, forks and empty ones are skipped, and the status page lists everything that was
skipped and why. A repository that is deleted or stops matching is served for `archiveAfter`
(7 days), then moved to `/repos/.archive`; nothing is deleted. `proxyToken.scope` can also be
`project` (one token per Azure DevOps project) or `repo` (the default).

## Authentication to Azure DevOps

| `upstream.auth` | You provide |
|---|---|
| `pat` (default) | `upstream.pat.value`, or `upstream.pat.existingSecret` |
| `entraWorkloadIdentity` | `upstream.entra.clientId` and `tenantId`, plus a federated credential for `system:serviceaccount:<namespace>:<service account>` with audience `api://AzureADTokenExchange`. No secret at all. |
| `entraClientSecret` | `upstream.entra.clientId`, `tenantId` and `clientSecret.value` (or `clientSecret.existingSecret`) |

The identity needs **Contribute** on the repositories (a PAT: **Code → Read & Write**). With read
access only, mirroring works but every push fails with `TF401027`.

```yaml
# values.yaml — workload identity, several repositories
repos:
  - https://dev.azure.com/myorg/myproject/_git/grafana-dashboards
  - https://dev.azure.com/myorg/myproject/_git/alerting-rules
upstream:
  auth: entraWorkloadIdentity
  entra:
    clientId: 00000000-0000-0000-0000-000000000000
    tenantId: 00000000-0000-0000-0000-000000000000
```

## Exposing the proxy

Inside the cluster, clients use the Service: `http://<release>-git-v2-azuredevops-proxy.<namespace>.svc.cluster.local/<repo>.git`.

### Gateway API

Requires Gateway API v1.5 or later for ListenerSet.

**Attach to an existing Gateway listener** with an HTTPRoute:

```yaml
gateway:
  httpRoute:
    enabled: true
    parentRefs:
      - name: shared-gateway
        namespace: gateway-system
        sectionName: https
    hostnames:
      - git.example.com
    timeouts:
      request: 600s   # large clones and pushes can take minutes
```

**Bring your own listener with a ListenerSet.** The chart creates a ListenerSet with its own
hostname, port and TLS certificate, attached to a shared Gateway, and routes it to the proxy. The
platform team doesn't need to edit the Gateway for each application — it only has to allow
ListenerSets once:

```yaml
# on the shared Gateway (platform team, once)
spec:
  allowedListeners:
    namespaces:
      from: All        # or Same, or Selector with a namespace label selector
```

```yaml
# values.yaml
gateway:
  listenerSet:
    enabled: true
    parentRef:
      name: shared-gateway
      namespace: gateway-system
    listeners:
      - name: https
        hostname: git.example.com
        port: 443
        protocol: HTTPS
        tls:
          mode: Terminate
          certificateRefs:
            - name: git-proxy-tls   # a TLS Secret in the release namespace
```

### Ingress

`ingress.enabled: true` with the usual `className`, `hosts` and `tls` settings.

## Security

**Pod Security Standards:** the chart meets the **`restricted`** profile out of the box and is
tested in CI by installing every configuration into a namespace that enforces it:

```bash
kubectl label namespace git-proxy pod-security.kubernetes.io/enforce=restricted
```

The pod runs as uid/gid `10001` with `runAsNonRoot`, all capabilities dropped,
`allowPrivilegeEscalation: false`, a read-only root filesystem and the `RuntimeDefault` seccomp
profile. The service account token is not mounted.

**Access:** with the default `proxyAuth: basic`, each repository gets its own generated access
token (user name = repository name), printed to the pod log. `proxyAuth: none` turns that off —
anyone who can reach the Service can then push to Azure DevOps as the proxy's identity, so only
use it with `networkPolicy.enabled: true`, which by default only admits Grafana pods.

**IP allowlist:** `allowedCidrs` limits the git endpoints and the status page to the listed
addresses, in addition to the access tokens. Everyone else gets a 403; `/health` stays open for the
probes.

```yaml
allowedCidrs:
  - 10.0.0.0/8          # company network - and the pod CIDR, if Grafana runs in the cluster
  - 2001:db8::/32
trustedProxies:         # only behind an ingress or gateway: the addresses of its pods
  - 10.244.7.0/24
```

The proxy has to see the client's address for this to work:

- **Ingress or Gateway API:** connections come from the ingress controller or gateway. List its
  addresses in `trustedProxies`, and the client is taken from `X-Forwarded-For` instead. Keep that
  list narrow: anyone at those addresses can claim to be any client.
- **`service.type: LoadBalancer` or `NodePort`:** set `service.externalTrafficPolicy: Local`;
  otherwise Kubernetes may replace the client's address with a node's.
- **`kubectl port-forward`** connects from `127.0.0.1`; add it if you use port-forward.

`networkPolicy` is separate and applies first: a client has to be admitted by both.

## Values

| Key | Default | Description |
|---|---|---|
| `repos` | `[]` | Azure DevOps repository URLs; each is served at `/<repo>.git`. Required unless discovery is enabled |
| `discovery.enabled` / `.url` | `false` / `""` | Mirror every matching repository of an organization or project, at `/<project>/<repo>.git` |
| `discovery.include` / `.exclude` | `["*"]` / `[]` | Patterns for `<project>/<repo>`: globs or `re:<regex>`; exclude wins |
| `discovery.interval` | `300` | Seconds between scans |
| `discovery.includeForks` / `.includeEmpty` | `false` | Also mirror forks / empty repositories |
| `archiveAfter` | `604800` | Seconds a repository that went away is still served before it moves to `/repos/.archive`; `0`: never |
| `mirror.branches` / `.tags` | `[]` / `true` | Mirror only these branches (e.g. `["main", "release/*"]`); mirror tags |
| `syncInterval` | `60` | Seconds between background fetches |
| `syncParallel` | `4` | Repositories fetched at the same time |
| `proxyToken.scope` | `repo` | `repo`, `project` or `global` |
| `proxyToken.user` | `git` | User name for the `global` scope |
| `proxyToken.value` / `.existingSecret` / `.existingSecretKey` | `""` / `""` / `GIT_PROXY_TOKEN` | Token for the `global` scope; generated when empty |
| `proxyAuth` | `basic` | `basic` or `none` (see Security) |
| `allowedCidrs` | `[]` | Client addresses or CIDR ranges that may use the proxy; empty: all (see Security) |
| `trustedProxies` | `[]` | Reverse proxies whose `X-Forwarded-For` header is believed |
| `statusPage.enabled` | `true` | Read-only status page at `/` |
| `upstream.auth` | `pat` | `pat`, `entraWorkloadIdentity` or `entraClientSecret` |
| `upstream.pat.value` / `.existingSecret` / `.existingSecretKey` | `""` / `""` / `AZURE_PAT` | PAT, or a Secret holding it |
| `upstream.entra.clientId` / `.tenantId` | `""` | Entra application (client) and tenant ID |
| `upstream.entra.authorityHost` | `""` | Only for sovereign clouds |
| `upstream.entra.clientSecret.value` / `.existingSecret` / `.existingSecretKey` | `""` / `""` / `AZURE_CLIENT_SECRET` | Client secret, or a Secret holding it |
| `upstream.entra.workloadIdentity.audience` | `api://AzureADTokenExchange` | Audience of the projected token |
| `image.repository` / `.tag` / `.pullPolicy` | `dominikesb/git-v2-azuredevops-proxy` / appVersion / `IfNotPresent` | Image |
| `serviceAccount.create` / `.name` / `.annotations` | `true` / `""` / `{}` | Service account |
| `service.type` / `.port` / `.httpsPort` | `ClusterIP` / `80` / `8443` | Service |
| `service.externalTrafficPolicy` | `""` | `Local` keeps the client's address with `LoadBalancer` / `NodePort` |
| `gateway.httpRoute.*` | disabled | HTTPRoute: `parentRefs`, `hostnames`, `timeouts`, `annotations` |
| `gateway.listenerSet.*` | disabled | ListenerSet: `parentRef`, `listeners`, `annotations` |
| `ingress.*` | disabled | Ingress: `className`, `annotations`, `hosts`, `tls` |
| `tls.existingSecret` | `""` | TLS Secret for the proxy's own HTTPS port (self-signed otherwise) |
| `persistence.enabled` / `.size` / `.storageClass` / `.existingClaim` | `true` / `10Gi` / `""` / `""` | Volume for the mirrors and access tokens; kept on uninstall |
| `networkPolicy.enabled` / `.from` | `false` / Grafana pods | Restrict who can reach the proxy |
| `tmpSizeLimit` | `1Gi` | Size limit of `/tmp`, where push uploads are buffered |
| `resources`, `podSecurityContext`, `securityContext` | see `values.yaml` | Restricted-compliant defaults |
| `nodeSelector`, `tolerations`, `affinity`, `podAnnotations`, `podLabels` | empty | Scheduling and metadata |
| `extraEnv`, `extraVolumes`, `extraVolumeMounts` | `[]` | Escape hatches |

All values are validated by `values.schema.json`.
