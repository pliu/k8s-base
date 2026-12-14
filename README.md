# Local Kubernetes cluster

Install Docker Desktop, kind v0.27 or newer, kubectl, Helm, OpenSSL and curl 7.76 or newer. Start Docker Desktop, then run `make kind_create` to create the `agenty` cluster, start a writable registry and [image caches](#public-image-caches), and install Envoy Gateway, [Dex](#shared-login-with-dex), Prometheus, Alertmanager and [centralized logging](#container-logs). The cluster has one control-plane node and one worker. The Mac's `127.0.0.1:8080` forwards to the worker's Envoy NodePort `30000`.

```sh
make kind_create
kubectl get nodes
```

Cluster startup adds the Kind context to `~/.kube/config` and makes it current. Run `make kind_use_context` to switch back to this cluster later. If your shell sets `KUBECONFIG`, unset it to use `~/.kube/config`.

`make kind_create` can be rerun to finish setup or reapply Envoy, Dex, monitoring and logging. Set `CLUSTER_NAME` to choose a separate cluster and `HTTP_PORT` to change the Mac port. The port and host directory are set when kind creates the worker. To change them on an existing cluster, create a cluster with a different name or delete and recreate it. `make kind_destroy` deletes the cluster and its Kubernetes resources.

## Shared login with Dex

`make kind_create` installs the [Dex chart](kind/dex/) as a separate Helm release named `dex` in the `dex` namespace. `make dex_apply` installs or updates it on an existing cluster. The default issuer path and client registration are compatible with Agenty. The example Python server remains unauthenticated. See the [discovery document](http://127.0.0.1:8080/agenty-idp/.well-known/openid-configuration) for the default port.

Use these public test accounts only on a trusted local cluster. Enter the short username in Dex's email field.

| Username | Password | Groups |
| --- | --- | --- |
| `test1` | `password1` | `developers`, `team-a` |
| `test2` | `password2` | `developers`, `team-b` |

The [chart values](kind/dex/values.yaml) define user IDs, bcrypt password hashes, group memberships and OAuth clients. To register another application, add an entry under `clients` with its client ID, display name and exact callback path. For example, keep the existing `agenty` entry, add `dashboard` under the same `clients` key and rerun `make dex_apply`.

```yaml
clients:
  dashboard:
    name: Dashboard
    callbackPath: /dashboard/auth/callback
```

The chart generates a separate `dex-client-<id>` Secret per client and reuses it on upgrades. Give each application only its own `client-secret` key. The browser uses the gateway origin and the actual published port. A pod can reach the same provider at `http://dex.dex.svc:5556/agenty-idp`. Validate tokens against the public issuer. Dex keeps signing keys and authorization codes in memory, so a restart can interrupt an in-progress login.

## Monitoring and alert routing

Prometheus, kube-state-metrics and Alertmanager run in the `monitoring` namespace. The commands below use the default `agenty` cluster. For a different cluster, pass `CLUSTER_NAME=<name>` to the apply targets. Make uses the cluster-specific kubeconfig, independently of the current kubectl context.

Edit [alertmanager.yml](kind/monitoring/alertmanager.yml) to change receivers, grouping and routing. The default `local` receiver keeps alerts visible in Alertmanager without sending notifications. Keep credentials and private webhook URLs out of this file. It is tracked in Git and published in a ConfigMap.

```sh
make alertmanager_check
make alertmanager_apply
```

The first command runs `amtool check-config` in Docker. It checks the YAML and routing configuration locally, including references to undefined receivers. It needs no cluster and sends no notifications. The second command repeats validation before updating the `alertmanager-config` ConfigMap. Kubernetes projects it into the pod and the reload sidecar applies the new routing in place. This can take a minute or two after Make returns. Saving a local edit alone has no effect.

Edit [values.yaml](kind/monitoring/values.yaml) for Prometheus settings and alert rules, then run `make monitoring_apply`. This also reapplies the routing file. The included `PythonServerUnavailable` rule checks for an existing `python-server` Deployment with no available replicas for two minutes.

Envoy serves [Prometheus](http://127.0.0.1:8080/prometheus/) and [Alertmanager](http://127.0.0.1:8080/alertmanager/) through two HTTPRoutes on the local gateway port. If you chose a different `HTTP_PORT`, use the URLs printed by Make. The monitoring UIs and APIs are unauthenticated. The [Alertmanager status page](http://127.0.0.1:8080/alertmanager/#/status) shows the active configuration.

Monitoring data, indexed logs and Vector checkpoints are cleared by `make kind_destroy`.

## Container logs

Open [Kibana Discover](http://127.0.0.1:8080/kibana/app/discover) to browse container logs. Select the `logs-kubernetes-kind` data view and adjust the time range. To filter by namespace and message, try this KQL query.

```kql
kubernetes.pod_namespace : "kube-system" and message : "error"
```

Envoy serves [Kibana](http://127.0.0.1:8080/kibana/) under `/kibana`. For a custom port, use the URL printed by Make. Elasticsearch is internal to the cluster. Kibana has no login and includes administrative tools, so keep it on a trusted local cluster.

Cluster creation installs [Elasticsearch](kind/logging/elasticsearch/), [Kibana](kind/logging/kibana/), [Vector](kind/logging/vector.yaml) and the [Prometheus exporter](kind/logging/exporter.yaml) in the `logging` namespace. Use `make logging_apply` to reapply Envoy and logging. Make generates a `kibana-encryption` Secret once per cluster for encrypted saved objects. The [setup script](kind/logging/configure-kibana.sh) creates the data view on first use and preserves edits on subsequent runs.

Vector runs on every node, including the control plane. It reads container stdout and stderr from `/var/log/pods`, excludes its own pods and keeps checkpoints in `/var/lib/vector` on each node. Elasticsearch stores the `logs-kubernetes-kind` data stream on a 5 GiB claim. The [index template](kind/logging/template.json) sets two-day retention. Cleanup runs after backing indices roll over, so older messages can remain visible.

To query the Elasticsearch API directly, run `kubectl -n logging port-forward svc/elasticsearch 9200:9200` and use `http://127.0.0.1:9200` while the command is running.

Prometheus discovers the exporter's annotated Service and scrapes its internal `/metrics` endpoint. Run these queries individually in [Prometheus](http://127.0.0.1:8080/prometheus/query).

| Query | What to check |
| --- | --- |
| `up{service="elasticsearch-exporter"}` | A value of 1 means the exporter is reachable. |
| `elasticsearch_cluster_health_status == 1` | The `color` label gives the current cluster health. |
| `sum(rate(elasticsearch_indices_indexing_index_total[5m]))` | Indexing operations per second across the cluster. |

## Public image caches

`make kind_create` configures [pull-through caches](https://distribution.github.io/distribution/recipes/mirror/) before installing add-ons. Run `make kind_cache` to configure them on an existing cluster without redeploying anything. Keep using the original public image names in manifests and charts.

| Upstream | Cache container and Docker volume | Images used here |
| --- | --- | --- |
| `docker.io` | `agenty-cache-docker-io` | Envoy Gateway, Envoy, Vector |
| `ghcr.io` | `agenty-cache-ghcr-io` | Dex |
| `quay.io` | `agenty-cache-quay-io` | Prometheus, Alertmanager, config reloader, Elasticsearch exporter |
| `docker.elastic.co` | `agenty-cache-docker-elastic-co` | Elasticsearch, Kibana |
| `registry.k8s.io` | `agenty-cache-registry-k8s-io` | kube-state-metrics |

[Cache setup](kind/image-cache.sh) starts one Registry container per upstream on Docker's `kind` network. No host ports are published. Both nodes use [containerd mirrors](https://github.com/containerd/containerd/blob/main/docs/hosts.md) to try the local cache first and retain the upstream as a fallback. Only use these anonymous HTTP mirrors on a trusted local network.

The first request downloads missing layers. Clusters share the caches across resets, with a 30-day cache lifetime. Pulling by tag can still contact the upstream to check for changes. Images already present on a node do not automatically populate the cache.

Docker Desktop supplies the kind node image. It bundles core Kubernetes components such as etcd, CoreDNS, kube-proxy and the scheduler. The mirrors apply to node image pulls after setup. Docker builds, host-side commands and Helm chart downloads use their own connections.

To see the caches and inspect a pull, run the following with the default cluster name.

```sh
docker ps --filter label=agenty.cache.upstream
docker logs --tail 10 agenty-cache-quay-io
docker exec agenty-worker curl -fsS http://agenty-cache-quay-io:5000/v2/_catalog
```

## Build and pull local images

`make kind_create` starts the registry on `localhost:5001`, configures each kind node to pull from it, and builds and pushes each image defined by `images/<name>/Dockerfile`. The build context is `images/<name>`, and the published image is `localhost:5001/<name>:dev`. Use a lowercase Docker repository name for `<name>`. `make images_push` rebuilds and pushes those images without reinstalling Envoy.

From the directory with your Dockerfile, build and push using the registry address:

```sh
docker build -t localhost:5001/my-app:dev .
docker push localhost:5001/my-app:dev
```

Use the same image reference in your pod or Deployment's container spec:

```yaml
image: localhost:5001/my-app:dev
imagePullPolicy: Always
```

When you push a new build under `:dev`, recreate the pod or restart the Deployment so Kubernetes pulls the new build. Set `REGISTRY_PORT` on `make kind_create` if you need another host port, and use that port in your image tags. Clusters using the same registry port share its images. The registry and its Docker volume persist across `make kind_destroy`, so the images are available when you recreate the cluster.

## Try the Claude Code and Codex image

`images/agent-tools/Dockerfile` packages the latest Claude Code and Codex CLI published to npm, plus Git and ripgrep. The image runs as a non-root user from `/workspace`. Provide login credentials at runtime through a Kubernetes Secret.

```sh
make kind_create
kubectl --kubeconfig kind/.kubeconfig-agenty run agent-tools-check \
  --image=localhost:5001/agent-tools:dev --image-pull-policy=Always \
  --restart=Never --rm -i --command -- bash -c 'claude --version && codex --version'
```

Set `IMAGE_TAG` to publish the images under a different tag. Recreate pods using the `:dev` tag after a push so they pick up the new image.

## Deploy the example Python server

`make python_server_install` starts kind if needed, builds the image from `apps/python-server`, pushes it to the local registry, and installs or upgrades the Helm release. Each invocation uses a fresh image tag so Helm rolls out a new build. The chart creates a Deployment, a Service, and an `HTTPRoute` through Envoy.

```sh
make python_server_install
curl --fail http://127.0.0.1:8080/python-server
curl --fail http://127.0.0.1:8080/python-server/healthz
```

The Python app uses the standard library. It serves a JSON greeting at `/` and a health response at `/healthz`. Envoy strips the `/python-server` prefix before forwarding requests.

To uninstall just the example release:

```sh
helm uninstall python-server --kubeconfig kind/.kubeconfig-agenty --namespace default
```

## Route HTTP to a Service

Envoy Gateway uses the Kubernetes Gateway API. Apply an `HTTPRoute` like this in the namespace of your Service, replacing `my-app` and `80` with the Service name and port. This example routes all paths to that Service.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: my-app
spec:
  parentRefs:
    - name: local
      namespace: envoy-gateway-system
      sectionName: http
  rules:
    - backendRefs:
        - name: my-app
          port: 80
```

```sh
kubectl --kubeconfig kind/.kubeconfig-agenty apply -f my-route.yaml
curl http://127.0.0.1:8080/
```

## Mount a Mac directory into a pod

Pass an existing absolute path that Docker Desktop can access through its file-sharing settings. The example creates an empty directory under your home directory.

```sh
mkdir -p "$HOME/agenty-data"
make kind_create HOST_DIR="$HOME/agenty-data"
```

kind bind-mounts the Mac directory at `/mnt/host` on the worker. A pod uses a `hostPath` volume to mount that worker path and a `nodeSelector` to land on the worker. This pod mounts it read-only at `/data`. If you need write access, remove `readOnly: true` and ensure the container user has permission to write to the Mac directory.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: read-mac-files
spec:
  nodeSelector:
    agenty.local/worker: "true"
  containers:
    - name: reader
      image: busybox:1.37
      command: ["sleep", "3600"]
      volumeMounts:
        - name: mac-files
          mountPath: /data
          readOnly: true
  volumes:
    - name: mac-files
      hostPath:
        path: /mnt/host
        type: Directory
```
