#!/usr/bin/env bash
# Offline: real Git; mock oc/curl. No jq or Python.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/reseal-tests.XXXXXXXX")
trap 'rm -rf -- "$TEST_DIR"' EXIT
mkdir "$TEST_DIR/bin" "$TEST_DIR/tmp"
cp "$ROOT/tests/mocks/oc" "$ROOT/tests/mocks/curl" "$TEST_DIR/bin/"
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
  [[ -z $(git -C "$TEST_DIR/checkout-b" status --porcelain) ]] || fail 'Second checkout changed on generation failure'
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
git clone -q --bare "$TEST_DIR/remote.git" "$TEST_DIR/remote-b.git"
git clone -q "$TEST_DIR/remote-b.git" "$TEST_DIR/checkout-b"
cp -R "$ROOT/templates" "$TEST_DIR/templates"
cp "$ROOT/reseal-config.conf" "$TEST_DIR/config.conf"
# These are test-owned paths, emitted as quoted Bash assignments.
printf '\nCREATE_PR=false\nPAUSE_AFTER_PR=false\nAPPLICATIONS=("app-a|./checkout" "app-b|./checkout-b")\nHARBOR_REGISTRY=harbor.example.test\nHARBOR_TEST_IMAGE="harbor.example.test/private/{application}:test"\n' >> "$TEST_DIR/config.conf"
printf 'SEALED_SECRETS_WEB_URL=https://seal.example.test\nENVIRONMENTS=()\nOUTPUT_PATH="overlays/{namespace}/secrets/{secret}.yaml"\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE" "override|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH")\n' >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/original.conf"
# Old configuration names must fail instead of silently selecting the current cluster.
printf '\nTARGETS=("ota|https://api.ota.example.test:6443|secrets/{secret}_ota.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Rename TARGETS to ENVIRONMENTS' "$TEST_DIR/run.log" >/dev/null || fail 'Old config name silently accepted'
[[ ! -e $MOCK_LOG ]] || fail 'Old config contacted a cluster'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
run || fail 'Mixed batch'
[[ $(git --git-dir="$TEST_DIR/remote.git" rev-list --count main) == 2 ]] || fail 'No pushed commit'
[[ $(git -C "$TEST_DIR/checkout" diff-tree --no-commit-id --name-only -r HEAD | wc -l) == 2 ]] || fail 'Wrong file count'
[[ $(grep -c '^image-info$' "$MOCK_LOG") == 2 ]] || fail 'Missing oc image info checks'
[[ $(grep -c '^validate$' "$MOCK_LOG") == 4 ]] || fail 'Missing web API validation'
[[ $(grep -c '^read-source source-ns/' "$MOCK_LOG") == 2 ]] || fail 'Existing secrets not read from source'
[[ $(grep -c '^seal-target test-ns/' "$MOCK_LOG") == 4 ]] || fail 'Secrets not sealed for target'
grep 'namespace: test-ns' "$TEST_DIR/checkout/overlays/test-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Target namespace not written'
if git -C "$TEST_DIR/checkout" grep -E 'test-only-|oldscope|robot\$' HEAD -- overlays; then fail 'Plaintext committed'; fi
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Temporary files leaked'
[[ $(git --git-dir="$TEST_DIR/remote-b.git" rev-list --count main) == 2 ]] || fail 'Second repo not pushed'
[[ $(git -C "$TEST_DIR/checkout-b" diff-tree --no-commit-id --name-only -r HEAD | wc -l) == 2 ]] || fail 'Second repo file count'
[[ ! -e $TEST_DIR/checkout/overlays/test-ns/secrets/app-b-secret.yaml ]] || fail 'App B leaked into app A repo'
[[ ! -e $TEST_DIR/checkout-b/overlays/test-ns/secrets/app-a-secret.yaml ]] || fail 'App A leaked into app B repo'
printf 'PASS: copy/override modes, robot authentication, manifest check, and one pushed commit per repository.\n'
# Harbor username comes from config; only the token is prompted once per run.
robot_test_username=$HARBOR_USERNAME; robot_test_token=$HARBOR_TOKEN
printf '%s\n' "$robot_test_token" > "$TEST_DIR/credentials-input"
unset HARBOR_USERNAME HARBOR_TOKEN
run < "$TEST_DIR/credentials-input" || fail 'Harbor credentials were not prompted'
if grep 'Harbor robot username:' "$TEST_DIR/run.log"; then fail 'Username was prompted'; fi
[[ $(grep -o 'Harbor robot token/password (hidden):' "$TEST_DIR/run.log" | wc -l) == 1 ]] || fail 'Token prompted more than once'
if grep -F "$robot_test_token" "$TEST_DIR/run.log"; then fail 'Prompt exposed token'; fi
# Local config values work without exported environment variables or prompts.
printf '\nHARBOR_USERNAME=%q\nHARBOR_TOKEN=%q\n' "$robot_test_username" "$robot_test_token" >> "$TEST_DIR/config.conf"
run < /dev/null || fail 'Local config Harbor credentials ignored'
if grep 'Harbor robot username:\|Harbor robot token/password' "$TEST_DIR/run.log"; then fail 'Configured credentials prompted'; fi
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
# Missing input fails clearly before generating empty input or contacting the web API.
before=$(wc -l < "$MOCK_LOG")
expect_failure < /dev/null
grep 'Cannot read Harbor token' "$TEST_DIR/run.log" >/dev/null || fail 'Missing input not explained'
if grep 'Cannot read Secret field' "$TEST_DIR/run.log"; then fail 'Credential failure cascaded into Secret parsing'; fi
[[ $(wc -l < "$MOCK_LOG") == "$before" ]] || fail 'Credential failure contacted a cluster'
# Dry runs do not prompt even with no supplied credentials.
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run < /dev/null > "$TEST_DIR/run.log" 2>&1 || fail 'Dry run prompted for credentials'
export HARBOR_USERNAME=$robot_test_username HARBOR_TOKEN=$robot_test_token
printf "\nHARBOR_USERNAME='invalid:robot'\n" >> "$TEST_DIR/config.conf"
if run; then fail 'Invalid robot username accepted'; fi
grep 'cannot contain a colon' "$TEST_DIR/run.log" >/dev/null || fail 'Harbor render failure missing'
if grep 'Cannot read Secret field' "$TEST_DIR/run.log"; then fail 'Harbor render failure cascaded into Secret parsing'; fi
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
# A missing configured username fails clearly, without asking for it or the token.
printf "\nHARBOR_USERNAME=''\n" >> "$TEST_DIR/config.conf"
expect_failure < /dev/null
grep 'Set HARBOR_USERNAME in your config' "$TEST_DIR/run.log" >/dev/null || fail 'Missing configured username not diagnosed'
if grep 'Harbor robot token/password (hidden):' "$TEST_DIR/run.log"; then fail 'Prompted before checking username'; fi
# Generic override secrets do not need any Harbor credentials.
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
SECRET_VALUE='test-only-generic' HARBOR_TOKEN='' run < /dev/null || fail 'Generic secret requested Harbor credentials'
if grep 'Harbor robot token/password (hidden):' "$TEST_DIR/run.log"; then fail 'Generic secret prompted'; fi
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
run || fail 'Restored environment credentials'  
printf 'PASS: Harbor-only token prompt, configured username, generic/copy skips and no cascading field errors.\n'
# Resolve and print the executable; explicit paths must bypass a broken PATH copy.
grep -F "Using oc: $TEST_DIR/bin/oc" "$TEST_DIR/run.log" >/dev/null || fail 'Resolved oc path not printed'
mkdir "$TEST_DIR/oc tools"
mv "$TEST_DIR/bin/oc" "$TEST_DIR/oc tools/oc.exe"
printf '#!/usr/bin/env bash\nexit 99\n' > "$TEST_DIR/bin/oc"
chmod +x "$TEST_DIR/bin/oc"
printf "\nOC_BIN='./oc tools/oc.exe'\n" >> "$TEST_DIR/config.conf"
run || fail 'Explicit oc executable path with spaces'
grep -F "Using oc: $TEST_DIR/oc tools/oc.exe" "$TEST_DIR/run.log" >/dev/null || fail 'Explicit oc path not printed'
printf "\nOC_BIN='./missing-oc'\n" >> "$TEST_DIR/config.conf"
expect_failure
grep 'oc location is not an executable file' "$TEST_DIR/run.log" >/dev/null || fail 'Invalid oc override not diagnosed'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
rm "$TEST_DIR/bin/oc"
mv "$TEST_DIR/oc tools/oc.exe" "$TEST_DIR/bin/oc.exe"
run || fail 'oc.exe fallback'
grep -F "Using oc: $TEST_DIR/bin/oc.exe" "$TEST_DIR/run.log" >/dev/null || fail 'oc.exe fallback path not printed'
mv "$TEST_DIR/bin/oc.exe" "$TEST_DIR/bin/oc"
printf 'PASS: printed absolute oc path, direct invocation, path with spaces, invalid override, and oc.exe fallback.\n'

export MOCK_NO_PROJECT=target
expect_failure
unset MOCK_NO_PROJECT
export WEB_CA_FILE="$TEST_DIR/company-ca.pem"
printf 'test-ca' > "$WEB_CA_FILE"
run || fail 'Optional web CA'
unset WEB_CA_FILE
MOCK_TARGET_NAMESPACE=changed-ns run || fail 'Selected project not used'
grep 'namespace: changed-ns' "$TEST_DIR/checkout/overlays/changed-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Namespace not read from login file'
printf 'PASS: project selection controls namespace; missing project rejected; optional web CA.\n'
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
export MOCK_SOURCE_ERROR=app-b-secret
expect_failure
unset MOCK_SOURCE_ERROR
# Missing copy input skips only that entry; the next override and app still run.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nOUTPUT_PATH="skip/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
MOCK_MISSING_SECRET=app-a-secret run || fail 'Missing Secret stopped the batch'
grep 'Skipping app-a-secret' "$TEST_DIR/run.log" >/dev/null || fail 'Skip not reported'
[[ ! -e $TEST_DIR/checkout/skip/app-a-secret.yaml ]] || fail 'Missing source produced output'
[[ -f $TEST_DIR/checkout/skip/app-a-harbor-pull.yaml && -f $TEST_DIR/checkout-b/skip/app-b-secret.yaml ]] || fail 'Next entries were skipped'
# An all-missing app makes no commit and leaves existing files untouched.
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
skip_head=$(git -C "$TEST_DIR/checkout-b" rev-parse HEAD)
MOCK_MISSING_SECRET=all run || fail 'All-missing batch failed'
[[ $(git -C "$TEST_DIR/checkout-b" rev-parse HEAD) == "$skip_head" && -f $TEST_DIR/checkout-b/skip/app-b-secret.yaml ]] || fail 'Missing input changed existing output'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf 'PASS: missing Secrets skipped; other errors still fail.\n' 
# Authentication/API errors, raw Secrets and login pages must never reach Git.
api_head_a=$(git --git-dir="$TEST_DIR/remote.git" rev-parse main)
api_head_b=$(git --git-dir="$TEST_DIR/remote-b.git" rev-parse main)
for failure in network unauthorized redirect html raw wrong-name wrong-scope validate-disabled validate-html; do
  export MOCK_WEB_FAIL=$failure
  expect_failure
done
unset MOCK_WEB_FAIL
[[ $(git --git-dir="$TEST_DIR/remote.git" rev-parse main) == "$api_head_a" ]] || fail 'Web failure changed first remote'
[[ $(git --git-dir="$TEST_DIR/remote-b.git" rev-parse main) == "$api_head_b" ]] || fail 'Web failure changed second remote'
if git -C "$TEST_DIR/checkout" grep 'mock-token-' HEAD; then fail 'OpenShift token committed'; fi
if grep 'mock-token-' "$TEST_DIR/run.log"; then fail 'OpenShift token logged'; fi
# A webContext path prefix and trailing slash are supported.
printf '\nSEALED_SECRETS_WEB_URL="https://seal.example.test/prefix/"\n' >> "$TEST_DIR/config.conf"
MOCK_EXPECT_WEB_BASE=https://seal.example.test/prefix run || fail 'Web URL path prefix'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSEALED_SECRETS_WEB_URL="http://seal.example.test"\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Use an HTTPS web GUI base URL' "$TEST_DIR/run.log" >/dev/null || fail 'Insecure web URL not rejected'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf 'PASS: authenticated web API, HTTP/SSO failures, output identity/scope checks, path prefixes, TLS and token cleanup.\n'

printf '\nOUTPUT_PATH="../escape/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
expect_failure
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|shared|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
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
export SECRET_VALUE=$'test-only-"key\\$!:value=with=equals\nsecond line'
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
run || fail 'Template type'
unset SECRET_VALUE
expect_failure
export SECRET_VALUE='test-only-next'
printf '\n  unresolved: "{{TYPO}}"\n' >> "$TEST_DIR/templates/sealed-secret.template"
expect_failure
cp "$ROOT/templates/sealed-secret.template" "$TEST_DIR/templates/sealed-secret.template"
printf 'PASS: environment templates, missing values and unresolved placeholders.\n'
# Override-only runs never need a source connection.
reads_before=$(grep -c '^read-source' "$MOCK_LOG")
MOCK_LOGIN_FAIL=source run || fail 'Override-only unexpectedly used source login'
unset SOURCE_CONTEXT
run || fail 'Override-only required SOURCE_CONTEXT'
export SOURCE_CONTEXT=source-context
[[ $(grep -c '^read-source' "$MOCK_LOG") == "$reads_before" ]] || fail 'Override read source values'
# Copy mode renders from source data, without any environment value.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
unset SECRET_VALUE
SOURCE_CONTEXT=target-context MOCK_TARGET_CONTEXT=source-context MOCK_SOURCE_NAMESPACE=test-ns MOCK_TARGET_NAMESPACE=source-ns \
  bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" > "$TEST_DIR/run.log" 2>&1 || fail 'Reverse cluster selection'
grep 'namespace: source-ns' "$TEST_DIR/checkout/overlays/source-ns/secrets/app-a-secret.yaml" >/dev/null || fail 'Wrong namespace after reverse selection'
export MOCK_MISSING_KEY=true
expect_failure
unset MOCK_MISSING_KEY
# Old/custom templates with wide-scope annotations are normalized before resealing.
sed '/^  namespace:/a\
  annotations:\
    sealedsecrets.bitnami.com/cluster-wide: "true"\
    sealedsecrets.bitnami.com/namespace-wide: "true"' "$ROOT/templates/sealed-secret.template" > "$TEST_DIR/templates/sealed-secret.template"
run || fail 'Legacy annotations were not removed for strict sealing'
if grep 'sealedsecrets.bitnami.com/.*wide:' "$TEST_DIR/checkout/overlays/test-ns/secrets/app-a-secret.yaml"; then fail 'Strict output retained a wide scope'; fi
cp "$ROOT/templates/sealed-secret.template" "$TEST_DIR/templates/sealed-secret.template"
# Copy mode for pull secrets use the same template and validate the copied credentials.
printf '\nSECRETS=("copy|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH")\n' >> "$TEST_DIR/config.conf"
unset HARBOR_USERNAME HARBOR_TOKEN
run || fail 'Copied pull secret required new robot credentials'
printf 'PASS: override-only skips source; cluster selection reverses; missing source keys fail; existing pull credentials are tested.\n'
# Custom key names drive both template rendering and source lookup.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|custom-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
MOCK_SECRET_KEY=custom-key run || fail 'Custom copied key'
export SECRET_VALUE='test-only-custom'
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|custom-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
MOCK_SECRET_KEY=custom-key run || fail 'Custom override key'
unset SECRET_VALUE
# Same output path is fine across repositories; duplicate app/repo entries are not.
printf '\nOUTPUT_PATH="overlays/{namespace}/secret.yaml"\n' >> "$TEST_DIR/config.conf"
export SECRET_VALUE='test-only-custom'
MOCK_SECRET_KEY=custom-key run || fail 'Same path in different repos'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE")\nAPPLICATIONS=("app-a|./checkout" "app-b|./checkout")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Each application must use a different repository' "$TEST_DIR/run.log" >/dev/null || fail 'Wrong duplicate repository failure' 
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE")\nAPPLICATIONS=("app-a|./checkout" "app-a|./checkout-b")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Duplicate application' "$TEST_DIR/run.log" >/dev/null || fail 'Wrong duplicate application failure' 
unset SECRET_VALUE
printf 'PASS: configurable keys, separate repositories, repeated relative paths, duplicate app/repo rejection.\n'
# Git URLs clone automatically; explicit branches do not change the default branch.
git clone -q --bare "$TEST_DIR/remote.git" "$TEST_DIR/url-a.git"
git clone -q --bare "$TEST_DIR/remote-b.git" "$TEST_DIR/url-b.git"
git --git-dir="$TEST_DIR/url-b.git" branch deploy main
url_b_main=$(git --git-dir="$TEST_DIR/url-b.git" rev-parse main)
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nAPPLICATIONS=("app-a|file://%s/url-a.git" "app-b|file://%s/url-b.git|deploy")\nSECRETS=("copy|{application}-new|templates/sealed-secret.template|api-key=SECRET_VALUE")\nOUTPUT_PATH="url/{secret}.yaml"\n' "$TEST_DIR" "$TEST_DIR" >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/url.conf"
MOCK_WEB_FAIL=validate-cert-url run || fail 'Git URL batch with certificate-only web service'
grep 'controller decryption was not verified' "$TEST_DIR/run.log" >/dev/null || fail 'Missing certificate-only warning'
grep 'Checking out app-a into' "$TEST_DIR/run.log" >/dev/null || fail 'Checkout location missing'
grep 'Temporary repository checkouts removed' "$TEST_DIR/run.log" >/dev/null || fail 'Checkout cleanup not explained' 
git --git-dir="$TEST_DIR/url-a.git" cat-file -e main:url/app-a-new.yaml || fail 'Default branch output missing'
git --git-dir="$TEST_DIR/url-b.git" cat-file -e deploy:url/app-b-new.yaml || fail 'Named branch output missing'
[[ $(git --git-dir="$TEST_DIR/url-b.git" rev-parse main) == "$url_b_main" ]] || fail 'Wrong branch updated'
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Successful clone not cleaned up'
# Dry run must not contact even a nonexistent repository.
printf '\nAPPLICATIONS=("app-a|file:///nonexistent/reseal-test.git")\n' >> "$TEST_DIR/config.conf"
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'URL dry run cloned repo'
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Dry-run clone directory leaked'
cp "$TEST_DIR/url.conf" "$TEST_DIR/config.conf"
# A source error stops the failed app; the earlier app has no new changes here.
url_a_before=$(git --git-dir="$TEST_DIR/url-a.git" rev-parse main)
url_b_before=$(git --git-dir="$TEST_DIR/url-b.git" rev-parse deploy)
export MOCK_SOURCE_ERROR=app-b-new
expect_failure
unset MOCK_SOURCE_ERROR
[[ $(git --git-dir="$TEST_DIR/url-a.git" rev-parse main) == "$url_a_before" ]] || fail 'Unchanged earlier app created another commit'
# Missing branch and duplicate URL both fail before publication.
printf '\nAPPLICATIONS=("app-a|file://%s/url-a.git|missing-branch")\n' "$TEST_DIR" >> "$TEST_DIR/config.conf"
expect_failure
cp "$TEST_DIR/url.conf" "$TEST_DIR/config.conf"
printf '\nAPPLICATIONS=("app-a|file://%s/url-a.git" "app-b|file://%s/url-a.git")\n' "$TEST_DIR" "$TEST_DIR" >> "$TEST_DIR/config.conf"
expect_failure
grep 'Each application must use a different repository' "$TEST_DIR/run.log" >/dev/null || fail 'Duplicate URL not detected'
# Commit-only mode keeps the clones, without changing either remote.
cp "$TEST_DIR/url.conf" "$TEST_DIR/config.conf"
printf '\nPUSH=false\nOUTPUT_PATH="review/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
run || fail 'URL commit-only mode'
retained=$(sed -n 's/^Clones retained at: //p' "$TEST_DIR/run.log")
[[ -d $retained/app-a/.git && -d $retained/app-b/.git ]] || fail 'Commit-only clones not retained'
[[ $(git --git-dir="$TEST_DIR/url-a.git" rev-parse main) == "$url_a_before" ]] || fail 'Commit-only mode pushed'
[[ $(git --git-dir="$TEST_DIR/url-b.git" rev-parse deploy) == "$url_b_before" ]] || fail 'Commit-only mode pushed second repo'
git -C "$retained/app-a" cat-file -e HEAD:review/app-a-new.yaml || fail 'Commit-only output missing'
rm -rf -- "$retained"
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Secret temp files leaked in commit-only mode'
# Reject the second push: first push succeeds, second commit stays recoverable.
cp "$TEST_DIR/url.conf" "$TEST_DIR/config.conf"
printf '\nOUTPUT_PATH="rejected/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/url-b.git/hooks/pre-receive"
chmod +x "$TEST_DIR/url-b.git/hooks/pre-receive"
if run; then fail 'Expected URL push rejection'; fi
retained=$(sed -n 's/^Clones retained at: //p' "$TEST_DIR/run.log")
[[ -d $retained/app-b/.git ]] || fail 'Rejected commit clone deleted'
[[ $(git --git-dir="$TEST_DIR/url-a.git" rev-parse main) != "$url_a_before" ]] || fail 'First URL repo not pushed'
[[ $(git --git-dir="$TEST_DIR/url-b.git" rev-parse deploy) == "$url_b_before" ]] || fail 'Rejected remote changed'
[[ $(git -C "$retained/app-b" rev-parse HEAD^) == "$url_b_before" ]] || fail 'Rejected commit parent wrong'
git -C "$retained/app-b" cat-file -e HEAD:rejected/app-b-new.yaml || fail 'Rejected commit lost'
rm -rf -- "$retained"
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Secret temp files leaked on push rejection'
printf 'PASS: Git URLs, default/named branches, per-app validation, dry run, clone cleanup, commit-only mode and rejected push recovery.\n'

# One supplied value creates OTA and PRD files with the same Secret name.
git clone -q --bare "$TEST_DIR/remote.git" "$TEST_DIR/targets-a.git"
git clone -q --bare "$TEST_DIR/remote-b.git" "$TEST_DIR/targets-b.git"
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nAPPLICATIONS=("app-a|file://%s/targets-a.git" "app-b|file://%s/targets-b.git")\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE")\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|secrets/{secret}_ota.yaml" "prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}_prd.yaml")\n' "$TEST_DIR" "$TEST_DIR" >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/targets.conf"
export SECRET_VALUE='test-only-same-value-for-both-clusters'
export MOCK_MULTI_TARGETS=true
logins_before=$(grep -c '^login ' "$MOCK_LOG" || true)
before_a=$(git --git-dir="$TEST_DIR/targets-a.git" rev-list --count main)
before_b=$(git --git-dir="$TEST_DIR/targets-b.git" rev-list --count main)
run || fail 'OTA/PRD batch'
[[ $(grep -c '^login ' "$MOCK_LOG") == $((logins_before + 2)) ]] || fail 'Expected one login per cluster, not per app'
[[ $(cat "$MOCK_LOG.context") == prd-context/app-b-prd ]] || fail 'Login did not finish on PRD'
for app in a b; do
  grep "^project prd-context/app-$app-prd$" "$MOCK_LOG" >/dev/null || fail 'App project not selected'
  grep "^token-context prd-context/app-$app-prd$" "$MOCK_LOG" >/dev/null || fail 'Selected context not used for sealing'
done
# OTA must still be sealed correctly even though PRD is now the current context.
[[ $(git --git-dir="$TEST_DIR/targets-a.git" rev-list --count main) == $((before_a + 1)) ]] || fail 'Expected one commit for both app A targets'
[[ $(git --git-dir="$TEST_DIR/targets-b.git" rev-list --count main) == $((before_b + 1)) ]] || fail 'Expected one commit for both app B targets'
for app in a b; do
  for target in ota prd; do
    sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/app-$app-api-key_$target.yaml")
    [[ $sealed == *"name: app-$app-api-key"* ]] || fail 'Secret name changed between targets'
    expected_ns="app-$app-$target"
    if [[ $target == ota ]]; then
      expected_ns=ota-selected
      [[ $sealed == *'sealedsecrets.bitnami.com/cluster-wide:'* ]] || fail 'OTA must be cluster-wide'
    else
      [[ $sealed != *'sealedsecrets.bitnami.com/cluster-wide:'* ]] || fail 'PRD must be strict'
    fi
    [[ $sealed != *'sealedsecrets.bitnami.com/namespace-wide:'* ]] || fail 'Unexpected namespace-wide annotation'
    if [[ $target == ota ]]; then
      [[ $sealed != *"namespace: $expected_ns"* ]] || fail 'OTA must omit both metadata namespaces when unconfigured'
      [[ $sealed == *'namespace: MOCK_ENCRYPTED_NAMESPACE_KEY'* ]] || fail 'Encrypted key named namespace was removed'
    else
      [[ $sealed == *"namespace: $expected_ns"* ]] || fail 'Wrong target namespace'
    fi
    [[ $sealed == *"MOCK_${target}-context_${expected_ns}"* ]] || fail 'Wrong sealing cluster'
    grep "^validate-context $target-context/$expected_ns$" "$MOCK_LOG" >/dev/null || fail 'Wrong validation cluster'
  done
done
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Multi-target temp files leaked'
# An explicitly empty OTA namespace (||) behaves like the three-field shorthand.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443||secrets/{secret}_ota.yaml" "prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}_prd.yaml")\n' >> "$TEST_DIR/config.conf"
MOCK_MISSING_SECRET=all run || fail 'Empty OTA namespace override without source Secrets'
for app in a b; do
  sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/app-$app-api-key_ota.yaml")
  [[ $sealed != *'namespace: ota-selected'* && $sealed == *'cluster-wide:'* ]] || fail 'Empty OTA namespace leaked logged-in project'
done
# Filename patterns are independent from metadata.name and retain environment directories.
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE|Sealer-secret-harbor-pull_{target}.yaml")\n' >> "$TEST_DIR/config.conf"
run || fail 'Independent output filename'
for app in a b; do
  for target in ota prd; do
    sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/Sealer-secret-harbor-pull_$target.yaml")
    [[ $sealed == *"name: app-$app-api-key"* ]] || fail 'Filename changed metadata.name'
  done
done
# Two PRD namespaces must retain their distinct environment filename suffixes.
printf '\nENVIRONMENTS=("prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}_prd.yaml" "prd|https://api.prd.example.test:6443|new-prd-namespace|secrets/{secret}_namespace2_prd.yaml")\n' >> "$TEST_DIR/config.conf"
run || fail 'Two PRD namespaces with a shared Secret filename pattern'
for app in a b; do
  for suffix in prd namespace2_prd; do
    sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/Sealer-secret-harbor-pull_$suffix.yaml")
    expected_ns="app-$app-prd"
    if [[ $suffix == namespace2_prd ]]; then expected_ns=new-prd-namespace; fi
    [[ $sealed == *"name: app-$app-api-key"* && $sealed == *"namespace: $expected_ns"* ]] || fail 'Wrong PRD identity'
    [[ $sealed == *"MOCK_prd-context_$expected_ns"* ]] || fail 'Sealed for the wrong PRD namespace'
    [[ $sealed != *'cluster-wide:'* && $sealed != *'namespace-wide:'* ]] || fail 'PRD must remain strict'
  done
done
# Both PRD destinations also work without the optional Secret filename field.
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
run || fail 'Two PRD namespaces without a Secret filename override'
for app in a b; do
  for suffix in prd namespace2_prd; do
    sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/app-$app-api-key_$suffix.yaml")
    expected_ns="app-$app-prd"
    if [[ $suffix == namespace2_prd ]]; then expected_ns=new-prd-namespace; fi
    [[ $sealed == *"name: app-$app-api-key"* && $sealed == *"namespace: $expected_ns"* ]] || fail 'Environment filename changed PRD identity'
  done
done
printf 'PASS: repeated PRD entries keep distinct filenames and namespaces with the same Secret name.\n'
# Hyphenated environment suffixes must not bring the metadata name into the filename.
printf '\nENVIRONMENTS=("prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}-test-sim_prd.yaml" "prd|https://api.prd.example.test:6443|new-prd-namespace|secrets/{secret}-namespace2_prd.yaml")\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE|secret-x-_{target}.yaml")\n' >> "$TEST_DIR/config.conf"
run || fail 'Hyphenated environment suffix with Secret filename'
for app in a b; do
  for suffix in test-sim_prd namespace2_prd; do
    sealed=$(git --git-dir="$TEST_DIR/targets-$app.git" show "main:secrets/secret-x-$suffix.yaml") || fail 'Environment suffix duplicated the Secret name or separator'
    expected_ns="app-$app-prd"
    if [[ $suffix == namespace2_prd ]]; then expected_ns=new-prd-namespace; fi
    [[ $sealed == *"name: app-$app-api-key"* && $sealed == *"namespace: $expected_ns"* ]] || fail 'Filename composition changed Secret identity'
  done
done
# The normal single-hyphen join resolves to the same filenames.
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE|secret-x-{target}.yaml")\n' >> "$TEST_DIR/config.conf"
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'Single-hyphen filename join'
for suffix in test-sim_prd namespace2_prd; do
  grep " -> secrets/secret-x-$suffix.yaml$" "$TEST_DIR/run.log" >/dev/null || fail 'Wrong single-hyphen filename'
done
printf 'PASS: hyphenated environment suffixes compose with Secret filenames without duplicate names or separators.\n'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
# It can also use the Secret name, matching the original environment filename.
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE|{secret}_{target}.yaml")\n' >> "$TEST_DIR/config.conf"
run || fail 'Filename derived from Secret name'
printf '\nSECRETS=("override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE|../escape.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'optional filename must not contain directories' "$TEST_DIR/run.log" >/dev/null || fail 'Unsafe filename not rejected'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
head_a=$(git --git-dir="$TEST_DIR/targets-a.git" rev-parse main)
head_b=$(git --git-dir="$TEST_DIR/targets-b.git" rev-parse main)
# A local output patch failure must prevent publication.
MOCK_PATCH_FAIL=true expect_failure
[[ $(git --git-dir="$TEST_DIR/targets-a.git" rev-parse main) == "$head_a" ]] || fail 'Patch failure published output'
# OTA may omit its namespace, but the selected project must be usable as metadata.
export MOCK_OTA_PROJECT=''
expect_failure
grep 'OTA has no selected project' "$TEST_DIR/run.log" >/dev/null || fail 'Missing OTA project not rejected'
unset MOCK_OTA_PROJECT
# PRD must still supply an explicit namespace.
printf '\nENVIRONMENTS=("prd|https://api.prd.example.test:6443||secrets/{secret}_prd.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Use environment|https://cluster:port' "$TEST_DIR/run.log" >/dev/null || fail 'Missing PRD namespace not rejected'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
# A failed project switch must stop before publishing.
export MOCK_PROJECT_FAIL=app-a-prd
expect_failure
unset MOCK_PROJECT_FAIL
grep 'Cannot select project app-a-prd on prd' "$TEST_DIR/run.log" >/dev/null || fail 'Project selection failure not diagnosed'
# A missing login or failed PRD validation must publish neither target.
export MOCK_LOGIN_FAIL=prd-context
expect_failure
unset MOCK_LOGIN_FAIL
export MOCK_VALIDATE_CONTEXT_FAIL=prd-context
expect_failure
unset MOCK_VALIDATE_CONTEXT_FAIL
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|secrets/{secret}_ota.yaml" "prd||{application}-prd|secrets/{secret}_prd.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Use environment|https://cluster:port' "$TEST_DIR/run.log" >/dev/null || fail 'Missing cluster not rejected'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
# Same filename in one repo would overwrite another target; reject it.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|{application}-ota|secrets/{secret}.yaml" "prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Duplicate output path:' "$TEST_DIR/run.log" >/dev/null || fail 'Target path collision not rejected'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
# Different filenames must not conceal a duplicate destination Secret.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|{application}-ota|secrets/{secret}_ota.yaml" "ota|https://api.ota.example.test:6443|{application}-ota|secrets/{secret}-other.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'Duplicate Secret:' "$TEST_DIR/run.log" >/dev/null || fail 'Duplicate destination not rejected'
[[ $(git --git-dir="$TEST_DIR/targets-a.git" rev-parse main) == "$head_a" ]] || fail 'App A changed after target failure'
[[ $(git --git-dir="$TEST_DIR/targets-b.git" rev-parse main) == "$head_b" ]] || fail 'App B changed after target failure'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
before=$(wc -l < "$MOCK_LOG")
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'Multi-target dry run'
[[ $(wc -l < "$MOCK_LOG") == "$before" ]] || fail 'Multi-target dry run contacted clusters'
# An explicit OTA metadata namespace still produces cluster-wide ciphertext.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|ota|secrets/{secret}_ota.yaml" "prd|https://api.prd.example.test:6443|{application}-prd|secrets/{secret}_prd.yaml")\n' >> "$TEST_DIR/config.conf"
MOCK_OTA_PROJECT='' run || fail 'Explicit OTA metadata namespace'
sealed=$(git --git-dir="$TEST_DIR/targets-a.git" show main:secrets/app-a-api-key_ota.yaml)
[[ $sealed == *'namespace: ota'* && $sealed == *'sealedsecrets.bitnami.com/cluster-wide:'* ]] || fail 'Explicit OTA namespace changed its scope'
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
# Copy mode uses OTA as the source and only writes PRD.
printf '\nSECRETS=("copy|{application}-secret|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
unset SECRET_VALUE
MOCK_SOURCE_NAMESPACE=ota-selected MOCK_SOURCE_CONTEXT=ota-context run || fail 'Copy source from OTA to PRD'
# Harbor copy uses the same ENVIRONMENTS entries: OTA source, new PRD namespace destination.
git clone -q --bare "$TEST_DIR/remote.git" "$TEST_DIR/copy-a.git"
git clone -q --bare "$TEST_DIR/remote-b.git" "$TEST_DIR/copy-b.git"
cp "$TEST_DIR/targets.conf" "$TEST_DIR/config.conf"
printf '\nAPPLICATIONS=("app-a|file://%s/copy-a.git" "app-b|file://%s/copy-b.git")\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|old-ota-namespace|copy-case/{secret}_ota.yaml" "prd|https://api.prd.example.test:6443|new-prd-namespace|copy-case/{secret}_prd.yaml")\nSECRETS=("copy|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH")\n' "$TEST_DIR" "$TEST_DIR" >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/harbor-copy.conf"
unset SOURCE_CONTEXT
export MOCK_SOURCE_CONTEXT=ota-context MOCK_SOURCE_NAMESPACE=old-ota-namespace
before_logins=$(grep -c '^login ' "$MOCK_LOG")
run || fail 'Integrated Harbor copy to new namespace'
grep '^project ota-context/old-ota-namespace$' "$MOCK_LOG" >/dev/null || fail 'OTA source project not selected'
grep '^project prd-context/new-prd-namespace$' "$MOCK_LOG" >/dev/null || fail 'PRD project not selected'
[[ $(cat "$MOCK_LOG.context") == prd-context/new-prd-namespace ]] || fail 'Fixed project not active after login' 
[[ $(grep -c '^login ' "$MOCK_LOG") == $((before_logins + 2)) ]] || fail 'Copy required an extra login'
for app in a b; do
  sealed=$(git --git-dir="$TEST_DIR/copy-$app.git" show "main:copy-case/app-$app-harbor-pull_prd.yaml")
  [[ $sealed == *"name: app-$app-harbor-pull"* && $sealed == *'namespace: new-prd-namespace'* ]] || fail 'Copy identity/namespace wrong'
  [[ $sealed != *'sealedsecrets.bitnami.com/namespace-wide:'* && $sealed != *'sealedsecrets.bitnami.com/cluster-wide:'* ]] || fail 'Copy scope wrong'
  [[ $(git --git-dir="$TEST_DIR/copy-$app.git" diff-tree --no-commit-id --name-only -r main | wc -l) == 1 ]] || fail 'Copy should only change PRD file'
  if git --git-dir="$TEST_DIR/copy-$app.git" cat-file -e "main:copy-case/app-$app-harbor-pull_ota.yaml" 2>/dev/null; then fail 'Copy created an OTA file'; fi
  grep "^read-source old-ota-namespace/app-$app-harbor-pull$" "$MOCK_LOG" >/dev/null || fail 'Wrong source namespace'
done
printf '\nSECRETS=("copy|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH|Sealer-secret-harbor-pull_{target}.yaml")\n' >> "$TEST_DIR/config.conf"
run || fail 'Harbor copy with independent filename'
for app in a b; do
  sealed=$(git --git-dir="$TEST_DIR/copy-$app.git" show main:copy-case/Sealer-secret-harbor-pull_prd.yaml)
  [[ $sealed == *"name: app-$app-harbor-pull"* ]] || fail 'Custom filename changed copied Secret name'
done
cp "$TEST_DIR/harbor-copy.conf" "$TEST_DIR/config.conf"
# Failures must not publish partial copied credentials.
copy_before=$(git --git-dir="$TEST_DIR/copy-a.git" rev-parse main)
export MOCK_SOURCE_ERROR=app-b-harbor-pull
expect_failure
unset MOCK_SOURCE_ERROR
export MOCK_HARBOR_FAIL=inspect
expect_failure
unset MOCK_HARBOR_FAIL
[[ $(git --git-dir="$TEST_DIR/copy-a.git" rev-parse main) == "$copy_before" ]] || fail 'Copy failure changed remote'
# Copy needs a target besides its OTA source.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|old-ota-namespace|copy-case/{secret}_ota.yaml")\n' >> "$TEST_DIR/config.conf"
expect_failure
grep 'copy needs a destination environment besides ota' "$TEST_DIR/run.log" >/dev/null || fail 'Source-only copy not rejected'
cp "$TEST_DIR/harbor-copy.conf" "$TEST_DIR/config.conf"
before=$(wc -l < "$MOCK_LOG")
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'Copy dry run'
[[ $(wc -l < "$MOCK_LOG") == "$before" ]] || fail 'Copy dry run contacted clusters'
# A mixed batch copies Harbor only to PRD and overrides a new value on both targets.
printf '\nENVIRONMENTS=("ota|https://api.ota.example.test:6443|ota-selected|mixed/{secret}_ota.yaml" "prd|https://api.prd.example.test:6443|new-prd-namespace|mixed/{secret}_prd.yaml")\nSECRETS=("copy|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH" "override|{application}-api-key|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
export SECRET_VALUE=test-only-mixed MOCK_SOURCE_NAMESPACE=ota-selected
run || fail 'Mixed integrated copy/override batch'
for app in a b; do
  [[ $(git --git-dir="$TEST_DIR/copy-$app.git" diff-tree --no-commit-id --name-only -r main | wc -l) == 3 ]] || fail 'Mixed batch must write three files per app'
  git --git-dir="$TEST_DIR/copy-$app.git" cat-file -e "main:mixed/app-$app-api-key_ota.yaml" || fail 'Missing OTA override'
  git --git-dir="$TEST_DIR/copy-$app.git" cat-file -e "main:mixed/app-$app-api-key_prd.yaml" || fail 'Missing PRD override'
  git --git-dir="$TEST_DIR/copy-$app.git" cat-file -e "main:mixed/app-$app-harbor-pull_prd.yaml" || fail 'Missing PRD copy'
done
unset SECRET_VALUE MOCK_SOURCE_CONTEXT MOCK_SOURCE_NAMESPACE
export SOURCE_CONTEXT=source-context
printf 'PASS: integrated OTA Harbor copy to new PRD namespace, same name, no robot re-entry, destination-only commits, mixed copy/override batch.\n'
unset MOCK_MULTI_TARGETS
printf 'PASS: automatic OTA/PRD login once per cluster, underscore filenames, same name/value, OTA cluster-wide / PRD strict scope, per-target namespace/context validation, one commit per app, target failures and collision protection.\n'

# Reject a push after adding a new Secret; retain the local commit.
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nSECRETS=("copy|{application}-new|templates/sealed-secret.template|api-key=SECRET_VALUE")\n' >> "$TEST_DIR/config.conf"
printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/remote.git/hooks/pre-receive"
chmod +x "$TEST_DIR/remote.git/hooks/pre-receive"
remote_before=$(git --git-dir="$TEST_DIR/remote.git" rev-parse main)
expect_failure
[[ $(git --git-dir="$TEST_DIR/remote.git" rev-parse main) == "$remote_before" ]] || fail 'Remote changed'
[[ $(git -C "$TEST_DIR/checkout" rev-parse HEAD) != "$remote_before" ]] || fail 'Local commit missing'
expect_failure
printf 'PASS: push rejection preserves local commit and refuses accidental rerun.\n'
# Git server PR links: real Git hooks/clones/pushes; no Bitbucket HTTP calls.
export MOCK_PR_REPOS="$TEST_DIR/pr-repos"
unset BITBUCKET_TOKEN
mkdir "$MOCK_PR_REPOS"
for app in a b; do
  git clone -q --bare "$TEST_DIR/remote-b.git" "$MOCK_PR_REPOS/app-$app.git"
  printf '#!/usr/bin/env bash\nwhile read -r old new ref; do\n  case "$ref" in refs/heads/feature/sealed-secret-*) printf "Create pull request: https://review.example.test/%s?branch=%%s\\n" "$ref" ;; esac\ndone\n' "app-$app" > "$MOCK_PR_REPOS/app-$app.git/hooks/post-receive"
  chmod +x "$MOCK_PR_REPOS/app-$app.git/hooks/post-receive"
done
git --git-dir="$MOCK_PR_REPOS/app-b.git" branch deploy main
pr_base=$(git --git-dir="$MOCK_PR_REPOS/app-a.git" rev-parse main)
git config --file "$GIT_CONFIG_GLOBAL" url."file://$MOCK_PR_REPOS/app-a.git".insteadOf 'ssh://git@bitbucket.example.test:7999/TEAM/app-a.git'
git config --file "$GIT_CONFIG_GLOBAL" url."file://$MOCK_PR_REPOS/app-b.git".insteadOf 'https://bitbucket.example.test/bitbucket/scm/TEAM/app-b.git'
cp "$TEST_DIR/original.conf" "$TEST_DIR/config.conf"
printf '\nCREATE_PR=true\nAPPLICATIONS=("app-a|ssh://git@bitbucket.example.test:7999/TEAM/app-a.git" "app-b|https://bitbucket.example.test/bitbucket/scm/TEAM/app-b.git|deploy")\nSECRETS=("copy|{application}-new|templates/sealed-secret.template|api-key=SECRET_VALUE")\nOUTPUT_PATH="pr/{secret}.yaml"\n' >> "$TEST_DIR/config.conf"
cp "$TEST_DIR/config.conf" "$TEST_DIR/pr.conf"
run || fail 'Sequential Bitbucket branch batch'
pr_branch=$(git --git-dir="$MOCK_PR_REPOS/app-a.git" for-each-ref --format='%(refname)' 'refs/heads/feature/sealed-secret-*')
[[ $pr_branch =~ ^refs/heads/feature/sealed-secret-[0-9a-f]{6}$ ]] || fail 'Expected one feature/sealed-secret branch with a six-character suffix'
grep 'remote:.*Create pull request: https://review.example.test/app-a' "$TEST_DIR/run.log" >/dev/null || fail 'First remote PR link missing'
grep 'remote:.*Create pull request: https://review.example.test/app-b' "$TEST_DIR/run.log" >/dev/null || fail 'Second remote PR link missing'
if grep '^Create pull request' "$TEST_DIR/run.log"; then fail 'Script generated a duplicate link'; fi
for app in a b; do
  git --git-dir="$MOCK_PR_REPOS/app-$app.git" cat-file -e "$pr_branch:pr/app-$app-new.yaml" || fail 'Link source branch not pushed'
done
pr_line=$(grep -n 'remote:.*Create pull request: https://review.example.test/app-a' "$TEST_DIR/run.log" | cut -d: -f1)
next_line=$(grep -n 'Checking out app-b' "$TEST_DIR/run.log" | cut -d: -f1)
(( pr_line < next_line )) || fail 'Next app started before first PR link'
[[ $(git --git-dir="$MOCK_PR_REPOS/app-a.git" rev-parse main) == "$pr_base" ]] || fail 'PR mode pushed base branch'
[[ $(git --git-dir="$MOCK_PR_REPOS/app-b.git" rev-parse deploy) == "$pr_base" ]] || fail 'PR mode changed named base'
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'PR batch leaked temp files'
# All-missing first app gets no link or branch, but the next app still runs.
MOCK_MISSING_SECRET=app-a-new run || fail 'Missing first app stopped processing'
if grep 'remote:.*Create pull request: https://review.example.test/app-a' "$TEST_DIR/run.log"; then fail 'Empty app printed a PR link'; fi
grep 'remote:.*Create pull request: https://review.example.test/app-b' "$TEST_DIR/run.log" >/dev/null || fail 'Second app did not get a link'
[[ $(git --git-dir="$MOCK_PR_REPOS/app-a.git" for-each-ref --format='%(refname)' 'refs/heads/feature/sealed-secret-*') == "$pr_branch" ]] || fail 'Empty app pushed another branch'
# A later source failure does not undo the first published branch/link.
if MOCK_SOURCE_ERROR=app-b-new run; then fail 'Expected source read failure'; fi
grep 'remote:.*Create pull request: https://review.example.test/app-a' "$TEST_DIR/run.log" >/dev/null || fail 'First link waited for second app'
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Completed push left temporary clones'
# A failed push must not print a link or proceed to the next app.
printf '#!/bin/sh\nexit 1\n' > "$MOCK_PR_REPOS/app-a.git/hooks/pre-receive"
chmod +x "$MOCK_PR_REPOS/app-a.git/hooks/pre-receive"
if run; then fail 'Expected branch push rejection'; fi
if grep 'Checking out app-b\|Create pull request' "$TEST_DIR/run.log"; then fail 'Continued after push failure or printed false link'; fi
retained=$(sed -n 's/^Clones retained at: //p' "$TEST_DIR/run.log")
[[ -d $retained/app-a/.git ]] || fail 'Push failure lost recovery checkout'
[[ $(ls -A "$TEST_DIR/tmp") == "${retained##*/}" ]] || fail 'Secret temporary files leaked'
rm -rf -- "$retained"
rm "$MOCK_PR_REPOS/app-a.git/hooks/pre-receive"
# Review pause: Enter continues, q or EOF stops before the next application.
printf '\nPAUSE_AFTER_PR=true\n' >> "$TEST_DIR/config.conf"
printf 'q\n' > "$TEST_DIR/review-input"
run < "$TEST_DIR/review-input" || fail 'Review stop failed'
grep 'Stopped after app-a' "$TEST_DIR/run.log" >/dev/null || fail 'Quit not acknowledged'
if grep 'Checking out app-b' "$TEST_DIR/run.log"; then fail 'Quit proceeded to next app'; fi
run < /dev/null || fail 'EOF stop failed'
if grep 'Checking out app-b' "$TEST_DIR/run.log"; then fail 'EOF silently continued'; fi
printf '\n\n' > "$TEST_DIR/review-input"
run < "$TEST_DIR/review-input" || fail 'Enter did not continue'
[[ $(grep -c 'Press Enter to continue' "$TEST_DIR/run.log") == 2 ]] || fail 'Missing pause after a PR link'
grep 'remote:.*Create pull request: https://review.example.test/app-b' "$TEST_DIR/run.log" >/dev/null || fail 'Enter did not reach next app'
[[ -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'Review pause leaked temporary files'
# Dry run never clones or reads a Secret.
before=$(wc -l < "$MOCK_LOG")
bash "$ROOT/reseal-secret.sh" "$TEST_DIR/config.conf" --dry-run > "$TEST_DIR/run.log" 2>&1 || fail 'PR dry run'
[[ $(wc -l < "$MOCK_LOG") == "$before" && -z $(ls -A "$TEST_DIR/tmp") ]] || fail 'PR dry run made changes'
printf 'PASS: Git-provided PR links without duplicates or tokens, review pauses, untouched base branches, missing-input skips and push recovery.\n'
# Configurable branch pattern and literal commit message; existing defaults are covered above.
cp "$TEST_DIR/pr.conf" "$TEST_DIR/config.conf"
cat >> "$TEST_DIR/config.conf" <<'CONFIG'
BRANCH_NAME='feature/rotate-{id}'
COMMIT_MESSAGE='Rotate Harbor credentials: $HOME stays literal'
CONFIG
run || fail 'Custom branch pattern and commit message'
custom_branch=$(git --git-dir="$MOCK_PR_REPOS/app-a.git" for-each-ref --format='%(refname)' 'refs/heads/feature/rotate-*')
[[ $custom_branch =~ ^refs/heads/feature/rotate-[0-9a-f]{6}$ ]] || fail 'Custom branch pattern not expanded'
for app in a b; do
  [[ $(git --git-dir="$MOCK_PR_REPOS/app-$app.git" log -1 --format=%B "$custom_branch") == 'Rotate Harbor credentials: $HOME stays literal' ]] || fail 'Configured commit message changed'
  [[ $(git --git-dir="$MOCK_PR_REPOS/app-$app.git" rev-parse "$custom_branch^") == "$pr_base" ]] || fail 'Custom branch used wrong base'
done
printf '\nBRANCH_NAME="feature/SEC-123"\n' >> "$TEST_DIR/config.conf"
run || fail 'Exact configured branch name'
for app in a b; do
  git --git-dir="$MOCK_PR_REPOS/app-$app.git" cat-file -e 'refs/heads/feature/SEC-123:pr/'"app-$app-new.yaml" || fail 'Exact branch not pushed'
done
for invalid_branch in 'bad branch' HEAD '-option' '@{-1}'; do
  printf '\nBRANCH_NAME="%s"\n' "$invalid_branch" >> "$TEST_DIR/config.conf"
  before=$(wc -l < "$MOCK_LOG")
  expect_failure
  grep 'Invalid BRANCH_NAME:' "$TEST_DIR/run.log" >/dev/null || fail 'Invalid branch not diagnosed'
  [[ $(wc -l < "$MOCK_LOG") == "$before" ]] || fail 'Invalid branch contacted cluster'
done
printf 'PASS: configurable branch patterns, exact branch names, literal commit messages and early invalid-name rejection.\n'
printf 'All offline tests passed; no real cluster/Harbor/Bitbucket was contacted.\n'
