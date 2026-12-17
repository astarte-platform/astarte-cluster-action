#!/usr/bin/env bash

set -euo pipefail

# Manage Helm repositories
helm repo add astarte https://helm.astarte-platform.org
helm repo update

# Install Astarte Operator
helm_args=(
    -n astarte-operator
    --version "$ASTARTE_CHART_VERSION"
    --create-namespace
)
if [[ -n ${ASTARTE_OPERATOR_REPOSITORY:-} ]]; then
    helm_args+=(--set "image.repository=$ASTARTE_OPERATOR_REPOSITORY")
fi
if [[ -n ${ASTARTE_OPERATOR_TAG:-} ]]; then
    helm_args+=(--set "image.tag=$ASTARTE_OPERATOR_TAG")
fi

helm install astarte-operator astarte/astarte-operator "${helm_args[@]}" || exit 1

# Wait for Astarte Operator to settle
echo "Waiting for Astarte Operator to be ready..."
kubectl wait \
    --for=condition=Available deployment \
    --all \
    --namespace astarte-operator \
    --timeout=300s || exit 1

echo "Astarte Operator is ready!"
