#!/usr/bin/env bats
# SPDX-FileCopyrightText: 2026 The provider-checkmarx authors
#
# SPDX-License-Identifier: Apache-2.0

load helpers

setup() {
  setup_stubs
  cd "$BATS_TEST_TMPDIR"
}

example() {
  mkdir -p "examples/namespaced/$1/v1alpha1"
  printf 'kind: X\nmetadata:\n  annotations:\n%s\n' "${3:-    a: b}" > "examples/namespaced/$1/v1alpha1/$2.yaml"
}

@test "live mode writes the provider credentials from the environment" {
  cp -r "$ROOT/test/harness" harness
  stub kind
  E2E_TARGET=live CHECKMARX_BASE_URL=https://eu.ast.checkmarx.net CHECKMARX_IAM_URL=https://eu.iam.checkmarx.net \
    CHECKMARX_TENANT=acme CHECKMARX_API_KEY=a.b.c run harness/up.sh
  [ "$status" -eq 0 ]
  [ "$(jq -c . harness/.out/credentials.json)" = '{"baseUrl":"https://eu.ast.checkmarx.net","iamUrl":"https://eu.iam.checkmarx.net","tenant":"acme","apiKey":"a.b.c"}' ]
}

@test "kind mode writes credentials for a tenant that does not exist" {
  cp -r "$ROOT/test/harness" harness
  stub kind
  run harness/up.sh
  [ "$status" -eq 0 ]
  [ "$(jq -c . harness/.out/credentials.json)" = '{"baseUrl":"https://ast.checkmarx.invalid","iamUrl":"https://iam.checkmarx.invalid","tenant":"e2e","apiKey":"e2e"}' ]
}

@test "lists every example except manual intervention" {
  example project project
  example application application
  example group group '    upjet.upbound.io/manual-intervention: needs a tenant'
  run "$ROOT/test/harness/examples.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'examples/namespaced/application/v1alpha1/application.yaml\nexamples/namespaced/project/v1alpha1/project.yaml')" ]
}

stub_harness_environment() {
  mkdir -p test/harness/.out apis internal cmd/provider package cluster/images
  touch go.mod go.sum
  cp "$ROOT/test/harness/e2e.sh" "$ROOT/test/harness/examples.sh" "$ROOT/test/harness/setup.sh" "$ROOT/test/harness/runtimeconfig.yaml" test/harness/
  echo '{"baseUrl":"b","iamUrl":"i","tenant":"t","apiKey":"k"}' > test/harness/.out/credentials.json
  example project project
  example application application
  stub kind
  stub make
  stub kubectl 'if [ "${*: -2}" = "-f -" ]; then cat >> applied.yaml; fi; if [ "$1" = get ]; then echo provider-checkmarx-abc123; fi'
}

e2e() {
  stub_harness_environment
  E2E_PACKAGE=xpkg.upbound.io/cliftonz/provider-checkmarx:v9.9.9 run test/harness/e2e.sh
}

assert_calls_in_order() {
  local prev=0 n
  for pattern in "$@"; do
    n=$(grep -n -m1 -F -- "$pattern" "$CALLS" | cut -d: -f1)
    { [ -n "$n" ] && [ "$n" -gt "$prev" ]; } || { echo "missing or out of order: $pattern"; return 1; }
    prev=$n
  done
}

@test "package mode installs the given package instead of building" {
  e2e
  [ "$status" -eq 0 ]
  grep -q 'package: xpkg.upbound.io/cliftonz/provider-checkmarx:v9.9.9' applied.yaml
  grep -q 'kind: DeploymentRuntimeConfig' applied.yaml
  grep '^kubectl .*wait.* provider-checkmarx' "$CALLS" | grep -q Healthy
  ! grep -q '^make build' "$CALLS"
  ! grep -q '^make local.xpkg.init' "$CALLS"
}

@test "kind mode applies the ProviderConfig with the harness credentials and waits for it to reconcile, running no example" {
  e2e
  [ "$status" -eq 0 ]
  grep -qx 'apiVersion: checkmarx.m.clifton.quest/v1beta1' applied.yaml
  grep -qx 'kind: ProviderConfig' applied.yaml
  grep -qx 'kind: ClusterProviderConfig' applied.yaml
  [ "$(grep -A3 'secretRef:' applied.yaml | grep -c '^ *namespace: ')" -eq "$(grep -c 'secretRef:' applied.yaml)" ]
  grep '^kubectl .*create secret' "$CALLS" | grep -qF '{"baseUrl":"b","iamUrl":"i","tenant":"t","apiKey":"k"}'
  grep '^kubectl .*wait.*providerconfig.checkmarx.m.clifton.quest/default' "$CALLS" | grep -q in-use.crossplane.io
  ! grep -q '^make uptest' "$CALLS"
}

@test "live mode runs uptest once per example instead of the ProviderConfig check" {
  E2E_TARGET=live e2e
  [ "$status" -eq 0 ]
  [ "$(grep -c '^make uptest' "$CALLS")" -eq 2 ]
  grep -q '^make uptest.*examples/namespaced/application/v1alpha1/application.yaml' "$CALLS"
  grep -q '^make uptest.*examples/namespaced/project/v1alpha1/project.yaml' "$CALLS"
  ! grep -q 'wait.*providerconfig' "$CALLS"
}

@test "kind mode deletes the chart default activation policy once Crossplane is available and before the Provider is applied" {
  e2e
  [ "$status" -eq 0 ]
  assert_calls_in_order 'kubectl -n crossplane-system wait --for=condition=Available deployment --all' \
    'kubectl delete managedresourceactivationpolicy.apiextensions.crossplane.io default' \
    'kubectl apply -f -'
  ! grep -q 'ignore-not-found' "$CALLS"
}

@test "local build mode runs local.xpkg.init before deleting the default activation policy" {
  stub_harness_environment
  run test/harness/e2e.sh
  [ "$status" -eq 0 ]
  assert_calls_in_order 'kubectl -n crossplane-system wait --for=condition=Available deployment --all' \
    'make local.xpkg.init' \
    'kubectl delete managedresourceactivationpolicy.apiextensions.crossplane.io default' \
    'make e2e.provider'
}

@test "kind mode proves the runtime waits at zero replicas until the Project MRD is activated and scales up before the ProviderConfig check" {
  e2e
  [ "$status" -eq 0 ]
  assert_calls_in_order 'kubectl wait provider.pkg provider-checkmarx --for condition=Healthy' \
    'kubectl wait providerrevision.pkg -l pkg.crossplane.io/package=provider-checkmarx --for=jsonpath={.status.conditions[?(@.type=="RuntimeActive")].reason}=AwaitingActivation' \
    'kubectl get provider.pkg provider-checkmarx -o jsonpath={.status.currentRevision}' \
    'kubectl -n crossplane-system wait deployment/provider-checkmarx-abc123 --for=jsonpath={.spec.replicas}=0' \
    'kubectl apply -f test/harness/mrap.yaml' \
    'kubectl wait managedresourceactivationpolicy.apiextensions.crossplane.io runtime-activation --for condition=Healthy' \
    'kubectl -n crossplane-system wait deployment/provider-checkmarx-abc123 --for=jsonpath={.status.availableReplicas}=1' \
    'kubectl wait providerrevision.pkg -l pkg.crossplane.io/package=provider-checkmarx --for condition=RuntimeActive --timeout' \
    'create secret generic provider-secret' \
    'in-use.crossplane.io'
}

@test "mrap.yaml activates only the Project MRD" {
  grep -qx '  name: runtime-activation' "$ROOT/test/harness/mrap.yaml"
  [ "$(grep -c '^ *- ' "$ROOT/test/harness/mrap.yaml")" -eq 1 ]
  mrd=$(grep '^ *- ' "$ROOT/test/harness/mrap.yaml" | sed 's/^ *- //')
  grep -qx "  name: $mrd" "$ROOT/package/crds/project.checkmarx.m.clifton.quest_projects.yaml"
}

@test "live mode keeps the chart default activation policy and asserts nothing about the runtime" {
  E2E_TARGET=live e2e
  [ "$status" -eq 0 ]
  ! grep -q -E 'managedresourceactivationpolicy|mrap.yaml|RuntimeActive|replicas' "$CALLS"
}
