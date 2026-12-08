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
select_project() {
  valid_namespace "$NAMESPACE" || die "Invalid namespace for $TARGET."
  target_oc project "$NAMESPACE" || die "Cannot select project $NAMESPACE on $TARGET."
  # oc project can create/switch contexts; capture the selected one for subsequent calls.
  TARGET_CONTEXT=$("$OC_BIN" config current-context)
  [[ -n $TARGET_CONTEXT && $(target_oc project -q) == "$NAMESPACE" ]] \
    || die "Project selection did not select $NAMESPACE on $TARGET."
}
web_api() {
  local endpoint=$1 token status response="$WORK_DIR/web-response" headers="$WORK_DIR/web-headers"
  local -a options=()
  token=$(target_oc whoami -t)
  [[ -n $token && $token != *$'\n'* && $token != *$'\r'* ]] || die 'No usable OpenShift login token.'
  printf 'Authorization: Bearer %s\n' "$token" > "$headers"
  unset token
  if [[ -n ${WEB_CA_FILE:-} ]]; then options+=(--cacert="$WEB_CA_FILE"); fi
  # No redirects or curlrc: never forward credentials/body to a login page.
  status=$(curl --disable --silent --proto '=https' --connect-timeout 10 --max-time 60 \
    "${options[@]+"${options[@]}"}" --request POST --header "@$headers" \
    --header 'Accept: application/yaml' --header 'Content-Type: application/yaml' \
    --data-binary @- --output "$response" --write-out '%{http_code}' \
    "$WEB_URL/api/$endpoint") || die "Web API connection failed for $TARGET. Check its URL and CA trust."
  rm -f -- "$headers"
  if [[ $endpoint == validate && $status == 409 && $(cat "$response") == "validate can't be used with CertURL ("*")" ]]; then
    rm -f -- "$response"
    return 3 # Certificate-only web service cannot check controller decryption.
  fi
  [[ $status == 200 ]] || die "Web API $endpoint failed for $TARGET (HTTP $status). Check token access and whether validation is enabled."
  cat "$response"
  rm -f -- "$response"
}
# Inspect identity and scope without displaying Secret data on errors.
manifest_identity() {
  secret_field '{.apiVersion}{"\t"}{.kind}{"\t"}{.metadata.name}{"\t"}{.metadata.namespace}{"\t"}{.metadata.annotations.sealedsecrets\.bitnami\.com/cluster-wide}{"\t"}{.metadata.annotations.sealedsecrets\.bitnami\.com/namespace-wide}{"\t"}{.stringData}{.spec.template.data}{.spec.template.stringData}'
}
expected_identity() {
  local api=$1 kind=$2 name=$3 cluster_scope='' namespace_scope=''
  if [[ $SCOPE == cluster-wide ]]; then cluster_scope=true; else namespace_scope=true; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t' "$api" "$kind" "$name" "$NAMESPACE" "$cluster_scope" "$namespace_scope"
}
validate_sealed() {
  local file=$1 name=$2 identity expected result status
  identity=$(manifest_identity < "$file")
  expected=$(expected_identity bitnami.com/v1alpha1 SealedSecret "$name")
  [[ $identity == "$expected" ]] || die 'Web API returned an unexpected name, namespace, scope, or document type.'
  if result=$(web_api validate < "$file"); then
    :
  else
    status=$?
    [[ $status == 3 ]] || return "$status"
    printf 'Warning: %s uses an external certificate; controller decryption was not verified. Continuing with manifest checks only.\n' "$TARGET" >&2
    return 0
  fi
  [[ $result == OK ]] || die 'Web API did not confirm validation; check the URL and SSO access.'
}
# Inspect a local Secret using oc's JSONPath printer; nothing is applied.
secret_field() {
  target_oc create --dry-run=client --validate=false -f - -o "jsonpath=$1" "${@:2}" 2>/dev/null \
    || die 'Cannot read Secret field. Check the template and key mappings.'
}
read_source() {
  local name=$1 application=$2 source_namespace
  : "${SOURCE_CONTEXT:?copy requires an ota environment (or an explicit SOURCE_CONTEXT).}"
  source_namespace=${SOURCE_NAMESPACE:-$(source_oc project -q)}
  source_namespace=${source_namespace//\{application\}/$application}
  valid_namespace "$source_namespace" || die 'Invalid source namespace.'
  source_oc -n "$source_namespace" get secret "$name" --ignore-not-found -o json
}
render_template() {
  local mode=$1 name=$2 application=$3 template=$4 bindings=$5
  local content raw=${6:-} binding key variable placeholder value escaped
  local -a pairs
  content=$(cat "$template")
  content=${content//\{\{SECRET_NAME\}\}/$name}
  content=${content//\{\{NAMESPACE\}\}/$NAMESPACE}
  content=${content//\{\{APPLICATION\}\}/$application}
  content=${content//\{\{SCOPE\}\}/$SCOPE}
  IFS=' ' read -r -a pairs <<< "$bindings"
  for binding in "${pairs[@]}"; do
    key=${binding%%=*}; variable=${binding#*=}
    [[ $binding == *=* && $key =~ ^[A-Za-z0-9._-]+$ && $variable =~ ^[A-Z][A-Z0-9_]*$ ]] || die "Use key=VARIABLE mappings."
    content=${content//\{\{SECRET_KEY\}\}/$key}
    placeholder="{{${variable}_BASE64}}"
    [[ $content == *"$placeholder"* ]] || die "Unused or duplicate mapping: $binding"
    if [[ $mode == copy ]]; then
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
  identity=$(printf '%s' "$raw" | manifest_identity)
  expected=$(expected_identity v1 Secret "$name")
  [[ $identity == "$expected" ]] || die 'Template must produce one matching Secret with the requested scope annotation and no stringData.'
  kind=$(printf '%s' "$raw" | secret_field '{.type}')
  if [[ $kind == kubernetes.io/dockerconfigjson ]]; then check_pull_secret "$raw" "$application" "$name"; fi
  printf '%s\n' "$raw" | web_api kubeseal
}

# Company Bitbucket (Server/Data Center): derive API coordinates from the Git URL.
bitbucket_repository() {
  local remote=$1 host path prefix=''
  case "$remote" in
    https://*)
      path=${remote#https://}; host=${path%%/*}; path=${path#*/}
      [[ $path == scm/* || $path == */scm/* ]] || die 'Expected a Bitbucket HTTPS clone URL containing /scm/.'
      if [[ $path == */scm/* ]]; then prefix=/${path%/scm/*}; fi
      path=${path##*scm/}
      ;;
    ssh://*) path=${remote#ssh://}; host=${path%%/*}; path=${path#*/}; host=${host##*@}; host=${host%%:*} ;;
    *@*:*) host=${remote%%:*}; host=${host##*@}; path=${remote#*:} ;;
    *) die 'PR creation requires a company Bitbucket Git URL.' ;;
  esac
  host=${host##*@}
  [[ $host != bitbucket.org && $host != github.com ]] || die 'PR creation supports company Bitbucket Server/Data Center.'
  BB_BASE=${BITBUCKET_URL:-https://$host$prefix}; BB_BASE=${BB_BASE%/}
  [[ $BB_BASE == https://?* && $BB_BASE != *'@'* && $BB_BASE != *'?'* && $BB_BASE != *'#'* && ! $BB_BASE =~ [[:space:]] ]] || die 'Use an HTTPS BITBUCKET_URL without credentials or query parameters.'
  BB_PROJECT=${path%%/*}; BB_REPO=${path#*/}; BB_REPO=${BB_REPO%.git}
  [[ $path == */* && $BB_PROJECT =~ ^[A-Za-z0-9_~-]+$ && $BB_REPO =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die 'Cannot read Bitbucket project/repository from Git URL.'
}
# Extract only the top-level numeric PR id; ignore nested ids and quoted braces.
pr_id() {
  awk '
    { for (i=1; i<=length($0); i++) {
      c=substr($0,i,1)
      if (quoted) {
        if (escaped) { escaped=0; continue }
        if (c=="\\") { escaped=1; continue }
        if (c=="\"") { quoted=0; if (depth==1 && wantkey) { key=word; wantkey=0 } }
        else word=word c
        continue
      }
      if (c=="\"") { quoted=1; word=""; continue }
      if (c=="{" || c=="[") { depth++; if (depth==1) wantkey=1 }
      if (c=="}" || c=="]") depth--
      if (depth==1 && c==",") wantkey=1
      if (depth==1 && c==":" && key=="id") reading=1
      else if (reading && c ~ /[0-9]/) id=id c
      else if (reading && c !~ /[[:space:]]/) { if (c!="," && c!="}") bad=1; reading=0 }
    } }
    END { if (!bad && depth==0 && !quoted && id ~ /^[0-9]+$/) print id; else exit 1 }
  '
}
create_pr() {
  local application=$1 base_branch=$2 source_branch=$3 status id
  local headers="$WORK_DIR/pr-headers" response="$WORK_DIR/pr-response"
  local -a options=()
  [[ -n ${BITBUCKET_TOKEN:-} && ! $BITBUCKET_TOKEN =~ [[:cntrl:]] ]] || die 'Set BITBUCKET_TOKEN locally to create PRs.'
  printf 'Authorization: Bearer %s\n' "$BITBUCKET_TOKEN" > "$headers"
  if [[ -n ${BITBUCKET_CA_FILE:-} ]]; then options+=(--cacert="$BITBUCKET_CA_FILE"); fi
  base_branch=${base_branch//\"/\\\"}
  status=$(printf '{"title":"Update sealed secrets for %s","fromRef":{"id":"refs/heads/%s","repository":{"slug":"%s","project":{"key":"%s"}}},"toRef":{"id":"refs/heads/%s","repository":{"slug":"%s","project":{"key":"%s"}}}}' "$application" "$source_branch" "$BB_REPO" "$BB_PROJECT" "$base_branch" "$BB_REPO" "$BB_PROJECT" \
    | curl --disable --silent --proto '=https' --connect-timeout 10 --max-time 60 \
      "${options[@]+"${options[@]}"}" --request POST --header "@$headers" \
      --header 'Accept: application/json' --header 'Content-Type: application/json' \
      --data-binary @- --output "$response" --write-out '%{http_code}' \
      "$BB_BASE/rest/api/1.0/projects/$BB_PROJECT/repos/$BB_REPO/pull-requests") \
    || die "PR request failed for $application. Branch $source_branch is pushed; check Bitbucket before retrying."
  rm -f -- "$headers"
  [[ $status == 201 ]] || die "Bitbucket PR failed for $application (HTTP $status). Branch $source_branch is pushed; check Bitbucket before retrying."
  id=$(pr_id < "$response") || die "Cannot read PR link for $application. Check Bitbucket before retrying."
  rm -f -- "$response"
  printf 'PR [%s]: %s/projects/%s/repos/%s/pull-requests/%s\n' "$application" "$BB_BASE" "$BB_PROJECT" "$BB_REPO" "$id"
}

WORK_DIR=''; CLONE_DIR=''; KEEP_CLONES=false
cleanup() {
  [[ -z $WORK_DIR ]] || rm -rf -- "$WORK_DIR"
  if [[ -n $CLONE_DIR ]]; then
    if [[ $KEEP_CLONES == true ]]; then
      printf 'Clones retained at: %s\n' "$CLONE_DIR" >&2
    else
      rm -rf -- "$CLONE_DIR"
      printf 'Temporary repository checkouts removed: %s\n' "$CLONE_DIR" >&2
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
  local config=$1 dry=${2:-} application entry repo definition mode name template bindings extra relative branch root staged requested_branch repo_id environment_definition environment_output identity cluster web_url source_secret base_branch pr_branch
  local ota_context='' ota_namespace='' has_destination=false
  local seen_names='|' seen_paths='|' seen_apps='|'
  local -a paths=() repo_ids=() clone_options=() resolved_environments=()
  cd -- "$(dirname -- "$config")"
  ENVIRONMENTS=()
  CREATE_PR=true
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
  if declare -p TARGETS >/dev/null 2>&1; then
    die 'Rename TARGETS to ENVIRONMENTS in your config.'
  fi
  need curl git base64 tr awk
  [[ $CREATE_PR == true || $CREATE_PR == false ]] || die 'CREATE_PR must be true or false.'
  pr_branch="sealed-secrets/$(date -u +%Y%m%d%H%M%S)-$$-$RANDOM"
  # Without ENVIRONMENTS, keep the single currently selected cluster/project workflow.
  if [[ -z ${ENVIRONMENTS[*]:-} ]]; then
    TARGET_CONTEXT=$("$OC_BIN" config current-context)
    NAMESPACE=$(target_oc project -q)
    valid_namespace "$NAMESPACE" || die 'Run oc project NAMESPACE first.'
    : "${SEALED_SECRETS_WEB_URL:?Set SEALED_SECRETS_WEB_URL for the current-project workflow.}"
    resolved_environments=("current|$TARGET_CONTEXT|$NAMESPACE|$OUTPUT_PATH|$SEALED_SECRETS_WEB_URL")
  else
    # Log in once per environment, before processing apps; retain the resulting contexts.
    for environment_definition in "${ENVIRONMENTS[@]}"; do
      IFS='|' read -r TARGET cluster NAMESPACE environment_output extra <<< "$environment_definition"
      valid_namespace "$TARGET" || die 'Invalid environment name.'
      # OTA accepts environment|cluster|output: its namespace does not bind encryption.
      if [[ $TARGET == ota && -z $environment_output && -z $extra ]]; then
        environment_output=$NAMESPACE; NAMESPACE=''
      fi
      [[ $cluster == https://?* && ( $TARGET == ota || -n $NAMESPACE ) && -n $environment_output && -z $extra ]] \
        || die 'Use environment|https://cluster:port|namespace|output-path (OTA may omit namespace).'
      case "$TARGET" in
        ota) web_url=${OTA_WEB_URL:-} ;;
        prd) web_url=${PRD_WEB_URL:-} ;;
        *) web_url=${SEALED_SECRETS_WEB_URL:-} ;;
      esac
      if [[ -z $web_url ]]; then
        [[ $cluster == https://api.* ]] || die 'Set OTA_WEB_URL or PRD_WEB_URL when the API hostname does not start with api.'
        web_url=${cluster#https://api.}; web_url=${web_url%%:*}; web_url=${web_url%/}
        web_url="https://sealedsecrets.apps.$web_url"
      fi
      TARGET_CONTEXT=$cluster # A dry run identifies environments without logging in.
      if [[ $dry != --dry-run ]]; then
        printf 'Logging in to %s: %s\n' "$TARGET" "$cluster" >&2
        "$OC_BIN" login "$cluster" --web
        TARGET_CONTEXT=$("$OC_BIN" config current-context)
        [[ -n $TARGET_CONTEXT ]] || die "No login context returned for $TARGET."
        if [[ -n $NAMESPACE && $NAMESPACE != *'{application}'* ]]; then select_project; fi
      fi
      if [[ $TARGET == ota && -z $NAMESPACE ]]; then
        NAMESPACE=ota # Dry-run placeholder; the real run uses the OTA login's project.
        if [[ $dry != --dry-run ]]; then NAMESPACE=$(target_oc project -q); fi
        valid_namespace "$NAMESPACE" || die 'OTA has no selected project. Add a manifest namespace to its environment entry.'
      fi
      if [[ $TARGET == ota ]]; then
        ota_context=$TARGET_CONTEXT; ota_namespace=$NAMESPACE
      else
        has_destination=true
      fi
      resolved_environments+=("$TARGET|$TARGET_CONTEXT|$NAMESPACE|$environment_output|$web_url")
    done
  fi
  # In copy mode the configured OTA environment is the source; other environments receive it.
  if [[ -n $ota_context ]]; then
    SOURCE_CONTEXT=$ota_context
    SOURCE_NAMESPACE=$ota_namespace
    for definition in "${SECRETS[@]}"; do
      if [[ ${definition%%|*} == copy && $has_destination == false ]]; then
        die 'copy needs a destination environment besides ota.'
      fi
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
          printf 'Checking out %s into %s\n' "$application" "$CHECKOUT" >&2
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
    if [[ $CREATE_PR == true && $PUSH == true ]]; then
      if [[ $dry == --dry-run && $repo != /* && ( $repo == *://* || $repo == *@*:* ) ]]; then
        bitbucket_repository "$repo"
      else
        bitbucket_repository "$(git -C "$CHECKOUT" config --get remote.origin.url)"
      fi
    fi
    paths=()
    seen_paths='|'
    for environment_definition in "${resolved_environments[@]}"; do
      IFS='|' read -r TARGET TARGET_CONTEXT NAMESPACE environment_output WEB_URL extra <<< "$environment_definition"
      valid_namespace "$TARGET" || die 'Invalid environment name.'
      WEB_URL=${WEB_URL%/}
      [[ $WEB_URL == https://?* && $WEB_URL != *'@'* && $WEB_URL != *'?'* && $WEB_URL != *'#'* && -z $extra ]] || die 'Use an HTTPS web GUI base URL without credentials or query parameters.'
      SCOPE=namespace-wide
      if [[ $TARGET == ota ]]; then SCOPE=cluster-wide; fi
      if [[ $NAMESPACE == *'{application}'* ]]; then
        NAMESPACE=${NAMESPACE//\{application\}/$application}
        if [[ $dry != --dry-run ]]; then select_project; fi
      fi
      valid_namespace "$NAMESPACE" || die "Invalid namespace for $TARGET."
      if [[ $dry != --dry-run ]]; then target_oc whoami >/dev/null; fi
      for definition in "${SECRETS[@]}"; do
        IFS='|' read -r mode name template bindings extra <<< "$definition"
        [[ -z $extra && -n $template && -n $bindings ]] || die 'Use mode|name|template|key=VARIABLE mappings.'
        # OTA is read-only for copy entries. Override entries still generate all environments.
        if [[ $mode == copy && $TARGET == ota ]]; then continue; fi
        name=$(expand "$name" "$application")
        template=$(expand "$template" "$application" "$name")
        relative=$(expand "$environment_output" "$application" "$name")
        valid_name "$name" || die "Invalid Secret name: $name"
        check_output "$relative"
        case "$mode" in copy|override) ;; *) die "Use copy or override: $mode" ;; esac
        identity="$TARGET_CONTEXT/$NAMESPACE/$name"
        [[ $seen_names != *"|$identity|"* && $seen_paths != *"|$relative|"* ]] || die 'Duplicate Secret name or output path.'
        seen_names="$seen_names$identity|"; seen_paths="$seen_paths$relative|"
        printf '[%s/%s] %s/%s -> %s\n' "$TARGET" "$mode" "$NAMESPACE" "$name" "$relative" >&2
        [[ $dry != --dry-run ]] || continue
        source_secret=''
        if [[ $mode == copy ]]; then
          source_secret=$(read_source "$name" "$application")
          if [[ -z $source_secret ]]; then
            printf 'Skipping %s: source Secret not found for %s.\n' "$name" "$application" >&2
            continue
          fi
        fi
        paths+=("$application/$relative")
        mkdir -p -- "$WORK_DIR/output/$application/$(dirname -- "$relative")"
        render_template "$mode" "$name" "$application" "$template" "$bindings" "$source_secret" \
          | seal_input "$name" "$application" > "$WORK_DIR/output/$application/$relative"
        [[ -s $WORK_DIR/output/$application/$relative ]] || die 'Web API returned empty output.'
        validate_sealed "$WORK_DIR/output/$application/$relative" "$name"
      done
    done
    [[ $dry != --dry-run ]] || continue
    # Finish this repository before processing the next application.
    local -a repo_paths=()
    for staged in "${paths[@]}"; do
      [[ $staged == "$application/"* ]] || continue
      relative=${staged#*/}
      check_output "$relative"
      mkdir -p -- "$CHECKOUT/$(dirname -- "$relative")"
      cp -- "$WORK_DIR/output/$staged" "$CHECKOUT/$relative"
      repo_paths+=("$relative")
    done
    if [[ ${#repo_paths[@]} == 0 ]]; then printf 'No output: %s (all entries skipped).\n' "$application"; continue; fi
    git --literal-pathspecs -C "$CHECKOUT" add -- "${repo_paths[@]}"
    if git -C "$CHECKOUT" diff --cached --quiet; then printf 'No changes: %s\n' "$application"; continue; fi
    KEEP_CLONES=true
    base_branch=$branch
    if [[ $CREATE_PR == true && $PUSH == true ]]; then
      [[ -n ${BITBUCKET_TOKEN:-} && ! $BITBUCKET_TOKEN =~ [[:cntrl:]] ]] || die 'Set BITBUCKET_TOKEN locally to create PRs.'
      branch=$pr_branch
      git -C "$CHECKOUT" checkout -b "$branch"
    fi
    git -C "$CHECKOUT" commit -m "${COMMIT_MESSAGE:-Update sealed secrets}"
    if [[ $PUSH == true ]]; then
      git -C "$CHECKOUT" -c push.followTags=false push origin "HEAD:refs/heads/$branch" \
        || die "Push failed for $application. Its local commit is retained; earlier repositories may already be pushed."
      if [[ $CREATE_PR == true ]]; then create_pr "$application" "$base_branch" "$branch"; fi
      KEEP_CLONES=false
    fi
  done
  if [[ $PUSH == true ]]; then KEEP_CLONES=false; fi
}
# One optional config argument; create and replace follow the same path.
if (( $# > 2 )) || [[ -n ${2:-} && $2 != --dry-run ]]; then
  printf 'Usage: bash reseal-secret.sh [config.conf] [--dry-run]\n' >&2; exit 1
fi
main "${1:-reseal-config.conf}" "${2:-}"
