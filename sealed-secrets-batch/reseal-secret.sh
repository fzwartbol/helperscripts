#!/usr/bin/env bash
# macOS Bash 3.2+ or Windows Git Bash. No jq, skopeo, Python, or Java.
set +x
set -euo pipefail
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
need() { local tool; for tool in "$@"; do command -v "$tool" >/dev/null 2>&1 || die "Missing command: $tool"; done; }
b64() { base64 | tr -d '\r\n'; }
expand() {
  local value=$1 application=$2 secret=${3:-}
  value=${value//\{application\}/$application}
  value=${value//\{namespace\}/$NAMESPACE}
  value=${value//\{secret\}/$secret}
  value=${value//\{target\}/${TARGET:-}}
  printf '%s' "$value"
}
valid_namespace() { [[ ${#1} -le 63 && $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; }
valid_name() {
  local label
  [[ -n $1 && ${#1} -le 253 && $1 != .* && $1 != *. && $1 != *..* ]] || return 1
  local -a labels
  IFS=. read -r -a labels <<< "$1"
  for label in "${labels[@]}"; do valid_namespace "$label" || return 1; done
}
source_oc() { "$OC_BIN" --context="$SOURCE_CONTEXT" "$@"; }
target_oc() { "$OC_BIN" --context="$TARGET_CONTEXT" "$@"; }
seal() {
  local -a options=(--context="$TARGET_CONTEXT" --namespace="$NAMESPACE")
  if [[ -n ${CONTROLLER_NAME:-} ]]; then options+=(--controller-name="$CONTROLLER_NAME"); fi
  if [[ -n ${CONTROLLER_NAMESPACE:-} ]]; then options+=(--controller-namespace="$CONTROLLER_NAMESPACE"); fi
  kubeseal "${options[@]}" "$@"
}
# Inspect a local Secret using oc's JSONPath printer; nothing is applied.
secret_field() {
  target_oc create --dry-run=client --validate=false -f - -o "jsonpath=$1" "${@:2}" 2>/dev/null \
    || die 'Cannot read Secret field. Check the template and key mappings.'
}
render_template() {
  local mode=$1 name=$2 application=$3 template=$4 bindings=$5
  local content raw='' binding key variable placeholder value escaped
  local -a pairs
  content=$(cat "$template")
  content=${content//\{\{SECRET_NAME\}\}/$name}
  content=${content//\{\{NAMESPACE\}\}/$NAMESPACE}
  content=${content//\{\{APPLICATION\}\}/$application}
  if [[ $mode == existing ]]; then
    : "${SOURCE_CONTEXT:?Set SOURCE_CONTEXT from the source login before running existing mode.}"
    raw=$(source_oc -n "${SOURCE_NAMESPACE:-$(source_oc project -q)}" get secret "$name" -o json)
  fi
  IFS=' ' read -r -a pairs <<< "$bindings"
  for binding in "${pairs[@]}"; do
    key=${binding%%=*}; variable=${binding#*=}
    [[ $binding == *=* && $key =~ ^[A-Za-z0-9._-]+$ && $variable =~ ^[A-Z][A-Z0-9_]*$ ]] || die "Use key=VARIABLE mappings."
    content=${content//\{\{SECRET_KEY\}\}/$key}
    placeholder="{{${variable}_BASE64}}"
    [[ $content == *"$placeholder"* ]] || die "Unused or duplicate mapping: $binding"
    if [[ $mode == existing ]]; then
      escaped=${key//./\\.}
      value=$(printf '%s' "$raw" | secret_field "{.data.$escaped}" --allow-missing-template-keys=false)
    elif [[ $variable == HARBOR_AUTH && -z ${HARBOR_AUTH:-} ]]; then
      value=$(harbor_auth | b64)
    else
      [[ -n ${!variable:-} ]] || die "Set environment variable $variable."
      value=$(printf '%s' "${!variable}" | b64)
    fi
    content=${content//"$placeholder"/$value}
  done
  [[ $content != *'{{'* ]] || die "Unresolved placeholder in $template."
  printf '%s\n' "$content"
}
harbor_auth() {
  local content auth
  [[ ${HARBOR_REGISTRY:-} =~ ^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?$ ]] || die 'Set HARBOR_REGISTRY to hostname[:port].'
  : "${HARBOR_USERNAME:?Set HARBOR_USERNAME}" "${HARBOR_TOKEN:?Set HARBOR_TOKEN}"
  [[ $HARBOR_USERNAME != *:* ]] || die 'Robot username cannot contain a colon.'
  [[ $HARBOR_USERNAME$HARBOR_TOKEN != *$'\n'* && $HARBOR_USERNAME$HARBOR_TOKEN != *$'\r'* ]] || die 'Harbor credentials must be single-line.'
  auth=$(printf '%s:%s' "$HARBOR_USERNAME" "$HARBOR_TOKEN" | b64)
  content=$(cat "$HARBOR_AUTH_TEMPLATE")
  content=${content//\{\{REGISTRY\}\}/$HARBOR_REGISTRY}
  content=${content//\{\{ROBOT_AUTH_BASE64\}\}/$auth}
  [[ $content != *'{{'* ]] || die 'Unresolved Harbor auth placeholder.'
  printf '%s' "$content"
}
check_pull_secret() {
  local raw=$1 application=$2 name=$3 image encoded
  local -a options=(--filter-by-os="${HARBOR_PLATFORM:-linux/amd64}")
  image=$(expand "$HARBOR_TEST_IMAGE" "$application" "$name")
  [[ $image == "$HARBOR_REGISTRY/"* ]] || die 'Test image must be in HARBOR_REGISTRY.'
  encoded=$(printf '%s' "$raw" | secret_field '{.data.\.dockerconfigjson}' --allow-missing-template-keys=false)
  printf '%s' "$encoded" | base64 "$DECODE_FLAG" > "$WORK_DIR/docker.json"
  printf '{}' > "$WORK_DIR/anonymous.json"
  if [[ -n ${HARBOR_CA_FILE:-} ]]; then options+=(--certificate-authority="$HARBOR_CA_FILE"); fi
  printf 'Checking pull access: %s\n' "$image" >&2
  if target_oc image info "${options[@]}" --registry-config="$WORK_DIR/anonymous.json" "$image" > /dev/null 2>&1; then
    die 'Choose a private test image; this image allows anonymous access.'
  fi
  target_oc image info "${options[@]}" --registry-config="$WORK_DIR/docker.json" "$image" > /dev/null \
    || die 'Pull check failed. Check credentials, image path, platform, and CA trust.'
  rm -f -- "$WORK_DIR/docker.json" "$WORK_DIR/anonymous.json"
}
seal_input() {
  local name=$1 application=$2 raw identity expected kind
  raw=$(cat)
  identity=$(printf '%s' "$raw" | secret_field '{.apiVersion}{"\t"}{.kind}{"\t"}{.metadata.name}{"\t"}{.metadata.namespace}{"\t"}{.metadata.annotations.sealedsecrets\.bitnami\.com/cluster-wide}{.stringData}')
  expected=$(printf 'v1\tSecret\t%s\t%s\t' "$name" "$NAMESPACE")
  [[ $identity == "$expected" ]] || die 'Template must produce one matching Secret, with no cluster-wide annotation or stringData.'
  kind=$(printf '%s' "$raw" | secret_field '{.type}')
  if [[ $kind == kubernetes.io/dockerconfigjson ]]; then check_pull_secret "$raw" "$application" "$name"; fi
  printf '%s\n' "$raw" | seal --scope="$SCOPE" --allow-empty-data --format=yaml
}

WORK_DIR=''; CLONE_DIR=''; KEEP_CLONES=false
cleanup() {
  [[ -z $WORK_DIR ]] || rm -rf -- "$WORK_DIR"
  if [[ -n $CLONE_DIR ]]; then
    if [[ $KEEP_CLONES == true ]]; then
      printf 'Clones retained at: %s\n' "$CLONE_DIR" >&2
    else
      rm -rf -- "$CLONE_DIR"
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
check_output() {
  local relative=$1 current=$CHECKOUT component
  local -a components
  [[ $relative =~ ^[A-Za-z0-9_./-]+\.ya?ml$ && $relative != /* && $relative != *//* ]] || die "Unsafe output path: $relative"
  IFS=/ read -r -a components <<< "$relative"
  for component in "${components[@]}"; do
    case "$component" in ''|.|..|.[gG][iI][tT]) die "Unsafe output path: $relative" ;; esac
    current="$current/$component"
    [[ ! -L $current && ! -e $current/.git ]] || die "Symlink or nested repository: $relative"
  done
  [[ ! -e $current || -f $current ]] || die "Output is not a regular file: $relative"
}
main() {
  local config=$1 dry=${2:-} application entry repo definition mode name template bindings extra relative branch root index staged requested_branch repo_id target_definition target_output identity cluster
  local seen_names='|' seen_paths='|' seen_apps='|'
  local -a paths=() repositories=() applications=() branches=() repo_ids=() clone_options=() resolved_targets=()
  cd -- "$(dirname -- "$config")"
  TARGETS=()
  source "./$(basename -- "$config")" # Trusted Bash config.
  set +x
  set -euo pipefail
  OC_BIN=${OC_BIN:-$(type -P oc || type -P oc.exe || true)}
  [[ -n $OC_BIN ]] || die 'oc location: not found in Bash PATH. Set OC_BIN to its executable path in your config.'
  if [[ $OC_BIN != */* ]]; then
    OC_BIN=$(type -P "$OC_BIN") || die 'Cannot resolve OC_BIN. Set it to the full executable path.'
  fi
  [[ -f $OC_BIN && -x $OC_BIN ]] || die "oc location is not an executable file: $OC_BIN"
  OC_BIN="$(cd -- "$(dirname -- "$OC_BIN")" && pwd -P)/$(basename -- "$OC_BIN")"
  printf 'Using oc: %s\n' "$OC_BIN" >&2
  need kubeseal git base64 tr
  # Without TARGETS, keep the single currently selected cluster/project workflow.
  if [[ -z ${TARGETS[*]:-} ]]; then
    TARGET_CONTEXT=$("$OC_BIN" config current-context)
    NAMESPACE=$(target_oc project -q)
    valid_namespace "$NAMESPACE" || die 'Run oc project NAMESPACE first.'
    resolved_targets=("current|$TARGET_CONTEXT|$NAMESPACE|$OUTPUT_PATH")
  else
    # Log in once per target, before processing apps; retain the resulting contexts.
    for target_definition in "${TARGETS[@]}"; do
      IFS='|' read -r TARGET cluster NAMESPACE target_output extra <<< "$target_definition"
      valid_namespace "$TARGET" || die 'Invalid target name.'
      # OTA accepts target|cluster|output: its namespace does not bind encryption.
      if [[ $TARGET == ota && -z $target_output && -z $extra ]]; then
        target_output=$NAMESPACE; NAMESPACE=''
      fi
      [[ $cluster == https://?* && ( $TARGET == ota || -n $NAMESPACE ) && -n $target_output && -z $extra ]] \
        || die 'Use target|https://cluster:port|namespace|output-path (OTA may omit namespace).'
      TARGET_CONTEXT=$cluster # A dry run identifies targets without logging in.
      if [[ $dry != --dry-run ]]; then
        printf 'Logging in to %s: %s\n' "$TARGET" "$cluster" >&2
        "$OC_BIN" login "$cluster"
        TARGET_CONTEXT=$("$OC_BIN" config current-context)
        [[ -n $TARGET_CONTEXT ]] || die "No login context returned for $TARGET."
      fi
      if [[ $TARGET == ota && -z $NAMESPACE ]]; then
        NAMESPACE=ota # Dry-run placeholder; the real run uses the OTA login's project.
        if [[ $dry != --dry-run ]]; then NAMESPACE=$(target_oc project -q); fi
        valid_namespace "$NAMESPACE" || die 'OTA has no selected project. Add a manifest namespace to its target entry.'
      fi
      resolved_targets+=("$TARGET|$TARGET_CONTEXT|$NAMESPACE|$target_output")
    done
  fi
  [[ ${#APPLICATIONS[@]} -gt 0 && ${#SECRETS[@]} -gt 0 ]] || die 'The batch is empty.'
  [[ $PUSH == true || $PUSH == false ]] || die 'PUSH must be true or false.'
  if [[ $dry != --dry-run ]]; then
    umask 077
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/reseal-secrets.XXXXXXXX")
    DECODE_FLAG=--decode
    if ! printf '' | base64 --decode >/dev/null 2>&1; then DECODE_FLAG=-D; fi
  fi
  # Expand and process each entry once. Only ciphertext goes into the output directory.
  for entry in "${APPLICATIONS[@]}"; do
    IFS='|' read -r application repo requested_branch extra <<< "$entry"
    valid_namespace "$application" || die 'Invalid application name.'
    [[ -n $repo && -z $extra ]] || die 'Use application|git-url|optional-branch entries.'
    [[ $seen_apps != *"|$application|"* ]] || die 'Duplicate application.'
    seen_apps="$seen_apps$application|"
    branch=''; repo_id=$repo
    case "$repo" in
      https://*|ssh://*|*@*:*|file://*)
        if [[ -z $CLONE_DIR ]]; then
          umask 077
          CLONE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/reseal-repos.XXXXXXXX")
        fi
        CHECKOUT="$CLONE_DIR/$application"
        if [[ $dry != --dry-run ]]; then
          clone_options=(--single-branch)
          if [[ -n $requested_branch ]]; then clone_options+=(--branch="$requested_branch"); fi
          git clone "${clone_options[@]}" -- "$repo" "$CHECKOUT"
          branch=$(git -C "$CHECKOUT" symbolic-ref --short HEAD)
        fi
        ;;
      *)
        [[ -z $requested_branch ]] || die 'For local checkouts, select the branch before running.'
        CHECKOUT=$(cd -- "$repo" && pwd -P)
        repo_id=$CHECKOUT
        if [[ $dry != --dry-run ]]; then
          root=$(git -C "$CHECKOUT" rev-parse --show-toplevel)
          [[ $(cd -- "$root" && pwd -P) == "$CHECKOUT" ]] || die 'Repository path must point to the Git checkout root.'
          [[ -z $(git -C "$CHECKOUT" status --porcelain --untracked-files=all) ]] || die 'Commit or stash repo changes first.'
          branch=$(git -C "$CHECKOUT" symbolic-ref --short HEAD)
          if [[ $PUSH == true ]]; then
            git -C "$CHECKOUT" fetch origin "refs/heads/$branch"
            git -C "$CHECKOUT" merge-base --is-ancestor HEAD FETCH_HEAD || die 'Push or resolve existing local commits first.'
            git -C "$CHECKOUT" merge --ff-only FETCH_HEAD
          fi
        fi
        ;;
    esac
    for root in "${repo_ids[@]+"${repo_ids[@]}"}"; do
      [[ $root != "$repo_id" ]] || die 'Each application must use a different repository.'
    done
    repo_ids+=("$repo_id")
    repositories+=("$CHECKOUT"); applications+=("$application"); branches+=("$branch")
    seen_paths='|'
    for target_definition in "${resolved_targets[@]}"; do
      IFS='|' read -r TARGET TARGET_CONTEXT NAMESPACE target_output extra <<< "$target_definition"
      valid_namespace "$TARGET" || die 'Invalid target name.'
      SCOPE=namespace-wide
      if [[ $TARGET == ota ]]; then SCOPE=cluster-wide; fi
      NAMESPACE=${NAMESPACE//\{application\}/$application}
      valid_namespace "$NAMESPACE" || die "Invalid namespace for $TARGET."
      if [[ $dry != --dry-run ]]; then target_oc whoami >/dev/null; fi
      for definition in "${SECRETS[@]}"; do
        IFS='|' read -r mode name template bindings extra <<< "$definition"
        [[ -z $extra && -n $template && -n $bindings ]] || die 'Use mode|name|template|key=VARIABLE mappings.'
        name=$(expand "$name" "$application")
        template=$(expand "$template" "$application" "$name")
        relative=$(expand "$target_output" "$application" "$name")
        valid_name "$name" || die "Invalid Secret name: $name"
        check_output "$relative"
        case "$mode" in existing|override) ;; *) die "Use existing or override: $mode" ;; esac
        identity="$TARGET_CONTEXT/$NAMESPACE/$name"
        [[ $seen_names != *"|$identity|"* && $seen_paths != *"|$relative|"* ]] || die 'Duplicate Secret name or output path.'
        seen_names="$seen_names$identity|"; seen_paths="$seen_paths$relative|"
        paths+=("$application/$relative")
        printf '[%s/%s] %s/%s -> %s\n' "$TARGET" "$mode" "$NAMESPACE" "$name" "$relative" >&2
        [[ $dry != --dry-run ]] || continue
        mkdir -p -- "$WORK_DIR/output/$application/$(dirname -- "$relative")"
        render_template "$mode" "$name" "$application" "$template" "$bindings" \
          | seal_input "$name" "$application" > "$WORK_DIR/output/$application/$relative"
        [[ -s $WORK_DIR/output/$application/$relative ]] || die 'kubeseal returned empty output.'
        seal --validate < "$WORK_DIR/output/$application/$relative" > /dev/null
      done
    done
  done
  [[ $dry != --dry-run ]] || return 0
  # Validate the whole batch first; then commit and push once per app repository.
  for ((index=0; index<${#repositories[@]}; index++)); do
    CHECKOUT=${repositories[$index]}; application=${applications[$index]}; branch=${branches[$index]}
    local -a repo_paths=()
    for staged in "${paths[@]}"; do
      [[ $staged == "$application/"* ]] || continue
      relative=${staged#*/}
      check_output "$relative"
      mkdir -p -- "$CHECKOUT/$(dirname -- "$relative")"
      cp -- "$WORK_DIR/output/$staged" "$CHECKOUT/$relative"
      repo_paths+=("$relative")
    done
    git --literal-pathspecs -C "$CHECKOUT" add -- "${repo_paths[@]}"
    if git -C "$CHECKOUT" diff --cached --quiet; then printf 'No changes: %s\n' "$application"; continue; fi
    KEEP_CLONES=true
    git -C "$CHECKOUT" commit -m "${COMMIT_MESSAGE:-Update sealed secrets}"
    if [[ $PUSH == true ]]; then
      git -C "$CHECKOUT" -c push.followTags=false push origin "HEAD:refs/heads/$branch" \
        || die "Push failed for $application. Its local commit is retained; earlier repositories may already be pushed."
    fi
  done
  if [[ $PUSH == true ]]; then KEEP_CLONES=false; fi
}
# One optional config argument; create and replace follow the same path.
if (( $# > 2 )) || [[ -n ${2:-} && $2 != --dry-run ]]; then
  printf 'Usage: bash reseal-secret.sh [config.conf] [--dry-run]\n' >&2; exit 1
fi
main "${1:-reseal-config.conf}" "${2:-}"
