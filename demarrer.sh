#!/bin/sh
# Recrée tout : le cluster kind, l'API signée, Kyverno et la politique.
# Prérequis : docker, kind, kubectl, helm. Supprimer : kind delete cluster --name orchestration
set -eu
cd "$(dirname "$0")"
kind create cluster --config kind.yaml
kubectl wait --for=condition=Ready node --all --timeout=180s
kubectl apply -f k8s/api.yaml
kubectl rollout status deploy/sysinfo --timeout=180s

helm repo add kyverno https://kyverno.github.io/kyverno/ >/dev/null 2>&1 || true
helm repo update kyverno >/dev/null
helm install kyverno kyverno/kyverno --version 3.9.2 -n kyverno --create-namespace \
	-f k8s/kyverno-values.yaml --wait --timeout 5m
kubectl apply -f k8s/politique-signature.yaml

echo "Prêt : curl 127.0.0.1:8080/api/v1/sysinfo   (disponibilité : outils/sonder.sh 30)"
