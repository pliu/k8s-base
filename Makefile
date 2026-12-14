.DEFAULT_GOAL := kind_create

CLUSTER_NAME ?= agenty
HTTP_PORT ?= 8080
REGISTRY_PORT ?= 5001
HOST_DIR ?=
ENVOY_GATEWAY_VERSION ?= v1.10.0
PROMETHEUS_CHART_VERSION ?= 31.2.0
VECTOR_CHART_VERSION ?= 0.63.0
ELASTICSEARCH_EXPORTER_CHART_VERSION ?= 8.3.0
ALERTMANAGER_VERSION ?= v0.35.1
ALERTMANAGER_CONFIG ?= kind/monitoring/alertmanager.yml

KIND_KUBECONFIG := $(CURDIR)/kind/.kubeconfig-$(CLUSTER_NAME)
KUBECTL = kubectl --kubeconfig "$(KIND_KUBECONFIG)"
ENVOY_NAMESPACE := envoy-gateway-system
DEX_NAMESPACE := dex
MONITORING_NAMESPACE := monitoring
LOGGING_NAMESPACE := logging
PYTHON_SERVER_APP := apps/python-server
PYTHON_SERVER_REPOSITORY = localhost:$(REGISTRY_PORT)/python-server
IMAGE_TAG ?= dev

export HTTP_PORT HOST_DIR

# Append the optional mount to the worker at the end of the kind config.
define render_kind_config
case "$$HTTP_PORT" in ''|0*|*[!0-9]*) echo 'HTTP_PORT must be an integer from 1 to 65535' >&2; exit 1;; esac; \
if [ "$${#HTTP_PORT}" -gt 5 ] || [ "$$HTTP_PORT" -gt 65535 ]; then \
	echo 'HTTP_PORT must be an integer from 1 to 65535' >&2; exit 1; \
fi; \
if [ -n "$$HOST_DIR" ]; then \
	case "$$HOST_DIR" in /*) ;; *) echo 'HOST_DIR must be an absolute path' >&2; exit 1;; esac; \
	if [ ! -d "$$HOST_DIR" ]; then echo "Directory does not exist: $$HOST_DIR" >&2; exit 1; fi; \
fi; \
sed "s/@HTTP_PORT@/$$HTTP_PORT/" kind/config.yaml.in; \
if [ -n "$$HOST_DIR" ]; then \
	escaped_path=$$(printf '%s' "$$HOST_DIR" | sed "s/'/''/g"); \
	printf "    extraMounts:\n      - hostPath: '%s'\n        containerPath: /mnt/host\n" "$$escaped_path"; \
fi
endef

.PHONY: kind_create kind_cluster kind_config kind_use_context kind_cache kind_registry envoy_apply kind_destroy images_push python_server_install
.PHONY: dex_apply monitoring_apply alertmanager_check alertmanager_apply logging_apply

kind_create: dex_apply monitoring_apply logging_apply images_push
	@printf 'Image registry: localhost:%s\n' "$(REGISTRY_PORT)"
	@printf 'Kubeconfig: %s\n' "$(KIND_KUBECONFIG)"

kind_config:
	@set -e; $(render_kind_config)

kind_cluster:
	@set -e; \
	render_config() { $(render_kind_config); }; \
	config="$$(render_config)"; \
	clusters="$$(kind get clusters)"; \
	if printf '%s\n' "$$clusters" | grep -Fxq -- "$(CLUSTER_NAME)"; then \
		kind export kubeconfig --name "$(CLUSTER_NAME)" --kubeconfig "$(KIND_KUBECONFIG)"; \
	else \
		printf '%s\n' "$$config" | kind create cluster --name "$(CLUSTER_NAME)" \
			--kubeconfig "$(KIND_KUBECONFIG)" --config=- --wait 5m; \
	fi
	$(MAKE) kind_use_context

kind_use_context:
	kind export kubeconfig --name "$(CLUSTER_NAME)" --kubeconfig "$$HOME/.kube/config"

kind_cache: kind_cluster
	sh kind/image-cache.sh "$(CLUSTER_NAME)"

kind_registry: kind_cache
	sh kind/registry.sh "$(CLUSTER_NAME)" "$(REGISTRY_PORT)" "$(KIND_KUBECONFIG)"

envoy_apply: kind_registry
	helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm \
		--version "$(ENVOY_GATEWAY_VERSION)" --namespace "$(ENVOY_NAMESPACE)" \
		--kubeconfig "$(KIND_KUBECONFIG)" --create-namespace --wait --timeout 5m
	$(KUBECTL) wait --for=condition=Established --timeout=2m \
		crd/envoyproxies.gateway.envoyproxy.io crd/gatewayclasses.gateway.networking.k8s.io \
		crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io
	$(KUBECTL) apply -f kind/gateway.yaml
	$(KUBECTL) wait --namespace "$(ENVOY_NAMESPACE)" --for=condition=Programmed \
		--timeout=5m gateway/local

dex_apply: envoy_apply
	@address="$$(docker port "$(CLUSTER_NAME)-worker" 30000/tcp)" && \
	helm upgrade --install dex kind/dex --namespace "$(DEX_NAMESPACE)" \
		--kubeconfig "$(KIND_KUBECONFIG)" --create-namespace \
		--set-string "publicURL=http://$$address" --wait --timeout 3m
	$(KUBECTL) wait --namespace "$(DEX_NAMESPACE)" --timeout=1m \
		--for='jsonpath={.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' httproute/dex
	$(KUBECTL) wait --namespace "$(DEX_NAMESPACE)" --timeout=1m \
		--for='jsonpath={.status.parents[0].conditions[?(@.type=="ResolvedRefs")].status}=True' httproute/dex

monitoring_apply: envoy_apply
	$(KUBECTL) create namespace "$(MONITORING_NAMESPACE)" --dry-run=client -o yaml | $(KUBECTL) apply -f -
	$(MAKE) alertmanager_apply
	@address="$$(docker port "$(CLUSTER_NAME)-worker" 30000/tcp)" && \
	helm upgrade --install prometheus oci://ghcr.io/prometheus-community/charts/prometheus \
		--version "$(PROMETHEUS_CHART_VERSION)" --namespace "$(MONITORING_NAMESPACE)" \
		--kubeconfig "$(KIND_KUBECONFIG)" --values kind/monitoring/values.yaml \
		--set-string "server.baseURL=http://$$address/prometheus" \
		--set-string "alertmanager.baseURL=http://$$address/alertmanager" \
		--set-string alertmanager.image.tag="$(ALERTMANAGER_VERSION)" --wait --timeout 5m
	$(KUBECTL) wait --namespace "$(MONITORING_NAMESPACE)" --timeout=1m \
		--for='jsonpath={.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' \
		httproute/prometheus-server httproute/prometheus-alertmanager
	@address="$$(docker port "$(CLUSTER_NAME)-worker" 30000/tcp)" && \
		printf 'Prometheus: http://%s/prometheus/\nAlertmanager: http://%s/alertmanager/\n' "$$address" "$$address"

logging_apply: envoy_apply
	$(KUBECTL) create namespace "$(LOGGING_NAMESPACE)" --dry-run=client -o yaml | $(KUBECTL) apply -f -
	# Remove the public API route from clusters created before Kibana was installed.
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" delete httproute/elasticsearch --ignore-not-found
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" apply -f kind/logging/elasticsearch/
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" rollout status deployment/elasticsearch --timeout=10m
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" exec -i deployment/elasticsearch -- \
		curl --fail-with-body --silent --show-error --retry 5 --max-time 40 -w '\n' \
			-X PUT -H 'Content-Type: application/json' --data-binary @- \
			http://localhost:9200/_index_template/kind-logs < kind/logging/template.json
	@set -e; \
	secret="$$( $(KUBECTL) -n "$(LOGGING_NAMESPACE)" get secret kibana-encryption --ignore-not-found -o name )"; \
	if [ -z "$$secret" ]; then \
		key="$$(openssl rand -hex 32)"; \
		printf '%s' "$$key" | $(KUBECTL) -n "$(LOGGING_NAMESPACE)" create secret generic kibana-encryption --from-file=key=/dev/stdin; \
	fi
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" apply -f kind/logging/kibana/
	helm upgrade --install vector vector --repo https://helm.vector.dev \
		--version "$(VECTOR_CHART_VERSION)" --namespace "$(LOGGING_NAMESPACE)" \
		--kubeconfig "$(KIND_KUBECONFIG)" --values kind/logging/vector.yaml --wait --timeout 5m
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" rollout status daemonset/vector --timeout=5m
	helm upgrade --install elasticsearch-exporter oci://ghcr.io/prometheus-community/charts/prometheus-elasticsearch-exporter \
		--version "$(ELASTICSEARCH_EXPORTER_CHART_VERSION)" --namespace "$(LOGGING_NAMESPACE)" \
		--kubeconfig "$(KIND_KUBECONFIG)" --values kind/logging/exporter.yaml --wait --timeout 5m
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" rollout status deployment/kibana --timeout=10m
	$(KUBECTL) -n "$(LOGGING_NAMESPACE)" wait --timeout=1m \
		--for='jsonpath={.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' httproute/kibana
	@address="$$(docker port "$(CLUSTER_NAME)-worker" 30000/tcp)" && \
		sh kind/logging/configure-kibana.sh "http://$$address/kibana"

alertmanager_check:
	docker run --rm -i --network none --entrypoint /bin/amtool \
		quay.io/prometheus/alertmanager:$(ALERTMANAGER_VERSION) check-config /dev/stdin < "$(ALERTMANAGER_CONFIG)"

alertmanager_apply: alertmanager_check
	$(KUBECTL) --namespace "$(MONITORING_NAMESPACE)" create configmap alertmanager-config \
		--from-file=alertmanager.yml="$(ALERTMANAGER_CONFIG)" --dry-run=client -o yaml | $(KUBECTL) apply -f -

kind_destroy:
	kind delete cluster --name "$(CLUSTER_NAME)" --kubeconfig "$(KIND_KUBECONFIG)"

images_push: kind_registry
	@set -e; \
	for dockerfile in images/*/Dockerfile; do \
		[ -f "$$dockerfile" ] || continue; \
		directory="$${dockerfile%/Dockerfile}"; \
		image="localhost:$(REGISTRY_PORT)/$${directory##*/}:$(IMAGE_TAG)"; \
		printf 'Building and pushing %s\n' "$$image"; \
		docker build --pull --no-cache --tag "$$image" "$$directory"; \
		docker push "$$image"; \
	done

python_server_install: kind_create
	@set -e; \
	tag="dev-$$(date -u +%Y%m%d%H%M%S)-$$$$"; \
	image="$(PYTHON_SERVER_REPOSITORY):$$tag"; \
	docker build --tag "$$image" "$(PYTHON_SERVER_APP)"; \
	docker push "$$image"; \
	helm upgrade --install python-server "$(PYTHON_SERVER_APP)/chart" \
		--kubeconfig "$(KIND_KUBECONFIG)" --namespace default --wait --timeout 3m \
		--set-string image.repository="$(PYTHON_SERVER_REPOSITORY)" --set-string image.tag="$$tag"
	$(KUBECTL) wait --namespace default --timeout=1m \
		--for='jsonpath={.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' \
		httproute/python-server
	@address="$$(docker port "$(CLUSTER_NAME)-worker" 30000/tcp)" && \
		printf 'Python server: http://%s/python-server\n' "$$address"
