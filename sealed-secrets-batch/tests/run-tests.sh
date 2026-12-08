#!/usr/bin/env bash
# Offline: real Git; mock oc/kubeseal. No jq or Python.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/reseal-tests.XXXXXXXX")
trap 'rm -rf -- "$TEST_DIR"' EXIT
mkdir "$TEST_DIR/bin" "$TEST_DIR/tmp"
cp "$ROOT/tests/mocks/oc" "$ROOT/tests/mocks/kubeseal" "$TEST_DIR/bin/"
chmod +x "$TEST_DIR/bin/"*
export PATH="$TEST_DIR/bin:$PATH" TMPDIR="$TEST_DIR/tmp"
export GIT_CONFIG_GLOBAL="$TEST_DIR/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME='Reseal Test' GIT_AUTHOR_EMAIL='reseal@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export SOURCE_CONTEXT=source-context
export MOCK_LOG="$TEST_DIR/operations.log"
export HARBOR_USERNAME='robot$project+pull' HARBOR_TOKEN='test-only-"token\$!:123'
export MOCK_DOCKER_CONFIG=$(printf '{"auths":{"harbor.example.test":{"auth":"%s"}}}' "$(printf '%s:%s' "$HARBOR_USERNAME" "$HARBOR_TOKEN" | base64 | tr -d '\r\n')")
export MOCK_SOURCE_KEY=$(printf 'source-value\nwith-newline\n' | base64 | tr -d '\r\n')
fail() { cat "$TEST_DIR/run.log" >&2; printf 'FAIL: %s\n' "$*" >&2; exit 1; }
run() { bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" > "$TEST_DIR/run.log" 2>&1; }
expect_failure() {
  if run; then fail 'Expected failure'; fi
  [[ -z $(git -C "$TEST_DIR/checkout" status --porcelain) ]] || fail 'Checkout changed on generation failure'
  [[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Temporary files leaked'
}
git init --bare --initial-branch=main "$TEST_DIR/remote.git" >/dev/null
git init --initial-branch=main "$TEST_DIR/seed" >/dev/null
printf 'keep\n' > "$TEST_DIR/seed/README.md"
git -C "$TEST_DIR/seed" add README.md
git -C "$TEST_DIR/seed" commit -qm initial
git -C "$TEST_DIR/seed" remote add origin "$TEST_DIR/remote.git"
git -C "$TEST_DIR/seed" push -q origin main
git clone -q "$TEST_DIR/remote.git" "$TEST_DIR/checkout"
cp -R "$ROOT/templates" "$TEST_DIR/templates"
cp "$ROOT/reseal-config.conf" "$TEST_DIR/config.conf"
# These are test-owned paths, emitted as quoted Bash assignments.
printf '\nAPPLICATIONS=(app-a app-b)\nHARBOR_REGISTRY=harbor.example.test\nHARBOR_TEST_IMAGE="harbor.example.test/private/{application}:test"\n' >> "$TEST_DIR/config.conf"
printf 'REPO=./checkout\nSECRETS=("existing|{application}-secret|templates/api-key-secret.template|api-key=API_KEY" "override|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH")\n' >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/original.conf"
run || fail 'Mixed batch'
[[ $(git --git-dir="$TEST_DIR/remote.git" rev-list --count main) == 2 ]] || fail 'No pushed commit'
[[ $(git -C "$TEST_DIR/checkout" diff-tree --no-commit-id --name-only -r HEAD | wc -l) == 4 ]] || fail 'Wrong file count'
[[ $(grep -c '^image-info$' "$MOCK_LOG") == 2 ]] || fail 'Missing oc image info checks'
[[ $(grep -c '^validate$' "$MOCK_LOG") == 4 ]] || fail 'Missing controller validation'
[[ $(grep -c '^read-source source-ns/' "$MOCK_LOG") == 2 ]] || fail 'Existing secrets not read from source'
[[ $(grep -c '^seal-target test-ns/' "$MOCK_LOG") == 4 ]] || fail 'Secrets not sealed for target'
grep 'namespace: test-ns' "$TEST_DIR/checkout/apps/app-a/overlays/test-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Target namespace not written'
if git -C "$TEST_DIR/checkout" grep -E 'test-only-|oldscope|robot\$' HEAD -- apps; then fail 'Plaintext committed'; fi
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Temporary files leaked'
printf 'PASS: existing/override modes, robot authentication, manifest check, and one pushed commit.\n'
export MOCK_NO_PROJECT=target
expect_failure
unset MOCK_NO_PROJECT
export CONTROLLER_NAME=custom-sealer CONTROLLER_NAMESPACE=security
run || fail 'Optional controller overrides'
unset CONTROLLER_NAME CONTROLLER_NAMESPACE
MOCK_TARGET_NAMESPACE=changed-ns run || fail 'Selected project not used'
grep 'namespace: changed-ns' "$TEST_DIR/checkout/apps/app-a/overlays/changed-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Namespace not read from login file'
printf 'PASS: project selection controls namespace; missing project rejected; controller defaults and overrides.\n'
for cluster in source target; do
  export MOCK_LOGIN_FAIL=$cluster
  expect_failure
done
unset MOCK_LOGIN_FAIL
printf 'PASS: separate source and destination contexts; namespace migration; expired source/target logins rejected.\n'
for failure in login inspect public; do
  export MOCK_HARBOR_FAIL=$failure
  expect_failure
done
unset MOCK_HARBOR_FAIL
export MOCK_VALIDATE_FAIL=true
expect_failure
unset MOCK_VALIDATE_FAIL
export MOCK_MISSING_SECRET=app-b-secret
expect_failure
unset MOCK_MISSING_SECRET
printf 'PASS: bad credentials, denied pull, public image, source and validation failures.\n'
printf '\nOUTPUT_PATH="../escape/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
expect_failure
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("existing|shared|templates/api-key-secret.template|api-key=API_KEY")\n' >> "$TEST_DIR/config.conf"
expect_failure
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf 'PASS: path traversal and duplicate names rejected.\n'
mkdir "$TEST_DIR/outside"
ln -s "$TEST_DIR/outside" "$TEST_DIR/checkout/escape"
printf '/escape\n' >> "$TEST_DIR/checkout/.git/info/exclude"
printf '\nOUTPUT_PATH="escape/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
expect_failure
[[ -z $(ls -A "$TEST_DIR/outside") ]] || fail 'Wrote through a symlink'
rm "$TEST_DIR/checkout/escape"
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
before=$(wc -l < "$MOCK_LOG")
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'Dry run'
[[ $(wc -l < "$MOCK_LOG") == "$before" ]] || fail 'Dry run contacted a cluster'
printf 'PASS: symlink destination rejected; dry run does not read or seal Secrets.\n'
# Environment values must survive quoting, repeated placeholders, and newlines.
export API_KEY=$'test-only-"key\\$!:value=with=equals\nsecond line'
printf '\nSECRETS=("override|{application}-api-key|templates/api-key-secret.template|api-key=API_KEY")\n' >> "$TEST_DIR/config.conf"
run || fail 'Template type'
unset API_KEY
expect_failure
export API_KEY='test-only-next'
printf '\n  unresolved: "{{TYPO}}"\n' >> "$TEST_DIR/templates/api-key-secret.template"
expect_failure
cp "$ROOT/templates/api-key-secret.template" "$TEST_DIR/templates/api-key-secret.template"
printf 'PASS: environment templates, missing values and unresolved placeholders.\n'
# Override-only runs never need a source connection.
reads_before=$(grep -c '^read-source' "$MOCK_LOG")
MOCK_LOGIN_FAIL=source run || fail 'Override-only unexpectedly used source login'
unset SOURCE_CONTEXT
run || fail 'Override-only required SOURCE_CONTEXT'
export SOURCE_CONTEXT=source-context
[[ $(grep -c '^read-source' "$MOCK_LOG") == "$reads_before" ]] || fail 'Override read source values'
# Existing mode renders from source data, without any environment value.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("existing|{application}-secret|templates/api-key-secret.template|api-key=API_KEY")\n' >> "$TEST_DIR/config.conf"
unset API_KEY
SOURCE_CONTEXT=target-context MOCK_TARGET_CONTEXT=source-context MOCK_SOURCE_NAMESPACE=test-ns MOCK_TARGET_NAMESPACE=source-ns \
  bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" > "$TEST_DIR/run.log" 2>&1 || fail 'Reverse cluster selection'
grep 'namespace: source-ns' "$TEST_DIR/checkout/apps/app-a/overlays/source-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Wrong namespace after reverse selection'
export MOCK_MISSING_KEY=true
expect_failure
unset MOCK_MISSING_KEY
awk '{print} /namespace:/ {print "  annotations:"; print "    sealedsecrets.bitnami.com/cluster-wide: \"true\""}' "$TEST_DIR/templates/api-key-secret.template" > "$TEST_DIR/annotated.template"
cp "$TEST_DIR/annotated.template" "$TEST_DIR/templates/api-key-secret.template"
expect_failure
cp "$ROOT/templates/api-key-secret.template" "$TEST_DIR/templates/api-key-secret.template"
# Existing pull secrets use the same template and validate the copied credentials.
printf '\nSECRETS=("existing|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH")\n' >> "$TEST_DIR/config.conf"
unset HARBOR_USERNAME HARBOR_TOKEN
run || fail 'Existing pull secret required new robot credentials'
printf 'PASS: override-only skips source; cluster selection reverses; missing source keys fail; existing pull credentials are tested.\n'
# Reject a push after adding a new Secret; retain the local commit.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("existing|{application}-new|templates/api-key-secret.template|api-key=API_KEY")\n' >> "$TEST_DIR/config.conf"
printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/remote.git/hooks/pre-receive"
chmod +x "$TEST_DIR/remote.git/hooks/pre-receive"
remote_before=$(git --git-dir="$TEST_DIR/remote.git" rev-parse main)
expect_failure
[[ $(git --git-dir="$TEST_DIR/remote.git" rev-parse main) == "$remote_before" ]] || fail 'Remote changed'
[[ $(git -C "$TEST_DIR/checkout" rev-parse HEAD) != "$remote_before" ]] || fail 'Local commit missing'
expect_failure
printf 'PASS: push rejection preserves local commit and refuses accidental rerun.\n'
printf 'All offline tests passed; no real cluster/Harbor was contacted.\n'
