#!/usr/bin/env bash

set -euo pipefail

if ! declare -F apply_with_retry >/dev/null; then
    apply_with_retry() {
        local attempts=10
        local delay=3
        local i

        for ((i = 1; i <= attempts; i++)); do
            if "$@"; then
                return 0
            fi
            if ((i < attempts)); then
                echo "Command failed (attempt $i/$attempts), retrying in ${delay}s: $*"
                sleep "$delay"
            fi
        done

        echo "Command failed after $attempts attempts: $*"
        return 1
    }
fi

# Manage Helm repositories
helm repo add jetstack https://charts.jetstack.io
helm repo add haproxytech https://haproxytech.github.io/helm-charts
helm repo update

install_cert_manager() {
    # Install cert-manager
    kubectl create namespace cert-manager
    helm upgrade --install cert-manager jetstack/cert-manager --namespace cert-manager --version "$CERT_MANAGER_VERSION" --set crds.enabled=true || exit 1
}

wait_cert_manager() {
    # Wait for cert-manager to settle
    echo "Waiting for cert-manager to be ready..."
    kubectl wait --namespace cert-manager \
        --for=condition=Available deployment \
        --all \
        --timeout=300s || exit 1
}

install_haproxy() {
    # Install HAProxy Ingress Controller
    helm upgrade --install haproxy-kubernetes-ingress haproxytech/kubernetes-ingress \
        --version "$HAPROXY_VERSION" \
        --namespace haproxy-controller \
        --create-namespace \
        --set controller.service.externalTrafficPolicy=Local \
        --set controller.service.type=NodePort \
        --set controller.service.nodePorts.http=32080 \
        --set controller.service.nodePorts.https=32443 \
        --set controller.service.enablePorts.quic=false || exit 1
}

wait_haproxy() {
    # Wait for haproxy to settle
    echo "Waiting for HAProxy Ingress Controller to be ready..."
    kubectl wait --namespace haproxy-controller \
        --for=condition=Available deployment \
        --all \
        --timeout=300s || exit 1
}

install_rabbitmq_operator() {
    # Install RabbitMQ Cluster Operator (manifest includes Namespace/rabbitmq-system)
    kubectl apply -f https://github.com/rabbitmq/cluster-operator/releases/download/"$RABBITMQ_OPERATOR_VERSION"/cluster-operator.yml
}

wait_rabbitmq_operator() {
    echo "Waiting for RabbitMQ Operator to be ready..."
    if kubectl get certificate -n rabbitmq-system cluster-operator-serving-cert >/dev/null 2>&1; then
        kubectl wait --namespace rabbitmq-system \
            --for=condition=Ready certificate/cluster-operator-serving-cert \
            --timeout=300s || exit 1
    fi

    kubectl rollout status --namespace rabbitmq-system \
        deployment/rabbitmq-cluster-operator \
        --timeout=300s || exit 1
}

deploy_rabbitmq_cluster() {
    # Create a RabbitMQ cluster once the operator and webhook are ready
    apply_with_retry kubectl apply -n rabbitmq-system -f "$ACTION_PATH/manifests/prerequisites/rabbitmq-cluster.yaml"
}

wait_rabbitmq_cluster() {
    # Wait for RabbitMQ nodes to be ready
    echo "Waiting for RabbitMQ nodes to be created..."
    kubectl wait --namespace rabbitmq-system \
        --for=create pod \
        --selector=app.kubernetes.io/name=rabbitmq \
        --timeout=300s || exit 1

    echo "Waiting for RabbitMQ nodes to be ready..."
    kubectl wait --namespace rabbitmq-system \
        --for=condition=ready pod \
        --selector=app.kubernetes.io/name=rabbitmq \
        --timeout=300s || exit 1
}

install_scylla_operator() {
    # Install Scylla Operator
    kubectl create namespace scylla-operator
    kubectl apply --server-side -f https://raw.githubusercontent.com/scylladb/scylla-operator/"$SCYLLA_OPERATOR_VERSION"/deploy/operator.yaml -n scylla-operator
    # Replicas is set to 2
    kubectl scale -n scylla-operator deployment scylla-operator --replicas 1
}

wait_scylla_operator() {
    echo "Waiting for Scylla Operator to be ready..."
    kubectl wait --namespace scylla-operator \
        --for=condition=Available deployment \
        --all \
        --timeout=300s || exit 1
}

deploy_scylla_cluster() {
    kubectl apply -n scylla-operator -f "$ACTION_PATH/manifests/prerequisites/scylla-config.yaml"

    kubectl wait --namespace scylla-operator \
        --for=create configmap scylladb-config \
        --timeout=300s || exit 1

    apply_with_retry kubectl apply -n scylla-operator -f "$ACTION_PATH/manifests/prerequisites/scylla-cluster.yaml"
}

wait_scylla_cluster() {
    # Wait for Scylla nodes to be ready
    echo "Waiting for Scylla nodes to be created..."
    kubectl wait --namespace scylla-operator \
        --for=create pod \
        --selector=scylla-operator.scylladb.com/pod-type=scylladb-node \
        --timeout=300s || exit 1

    echo "Waiting for Scylla nodes to be ready..."
    kubectl wait --namespace scylla-operator \
        --for=condition=ready pod \
        --selector=scylla-operator.scylladb.com/pod-type=scylladb-node \
        --timeout=300s || exit 1
}

install_rv_openbao() {
    if [[ "${DISABLE_FDO:-false}" != "true" ]]; then
        kubectl apply -n "$ASTARTE_NAMESPACE" -f "$ACTION_PATH/manifests/prerequisites/openbao.yaml"
        kubectl apply -n "$ASTARTE_NAMESPACE" -f "$ACTION_PATH/manifests/prerequisites/rendezvous.yaml"
    fi
}

wait_rv_openbao() {
    if [[ "${DISABLE_FDO:-false}" != "true" ]]; then
        kubectl rollout status --namespace "$ASTARTE_NAMESPACE" \
            deployment/openbao \
            --timeout=300s || exit 1

        kubectl rollout status --namespace "$ASTARTE_NAMESPACE" \
            deployment/fdo-rendezvous \
            --timeout=300s || exit 1
    fi
}

# Phase 1: Base installs (no cert-manager dependency)
install_cert_manager
install_haproxy
install_rv_openbao

# Phase 2: Wait for cert-manager before operators that create Certificates/Issuers
wait_cert_manager

# Phase 3: Install operators in parallel
install_rabbitmq_operator
install_scylla_operator

# Phase 4: Wait for operators and deploy cluster CRs concurrently
wait_rabbitmq_operator
deploy_rabbitmq_cluster
wait_scylla_operator
deploy_scylla_cluster

# Phase 5: Wait for all cluster workloads to be ready
wait_haproxy
wait_rabbitmq_cluster
wait_scylla_cluster
wait_rv_openbao

echo "Dependencies installed successfully!"
