# Sealed Secrets batch

One Bash script to create or replace namespace-wide Bitnami Sealed Secrets and commit the batch to an existing Git checkout. Works with a GitHub or Bitbucket remote. Secret layouts are ordinary `.template` text files.

## Quick start

Requires Bash 3.2+, `oc`, `kubeseal`, Git and standard shell utilities. Use Terminal on macOS or Git Bash on Windows. The target cluster must already have Bitnami Sealed Secrets installed.

1. Clone your deployment repository and select the branch that should receive the generated files.
2. Copy `reseal-config.conf` to `local.conf`. Set `REPO` to that checkout's root, then set `APPLICATIONS`, `SECRETS` and `OUTPUT_PATH`. Relative paths are resolved from the config's directory.
3. Log in, select the namespace, and supply your values:

```bash
oc login https://api.target.example.com:6443
oc project my-namespace
read -rs -p 'API key: ' API_KEY; printf '\n'
export API_KEY
bash reseal-secret.sh local.conf --dry-run
bash reseal-secret.sh local.conf
unset API_KEY
```

The dry run lists destinations without reading or sealing secrets. A normal run renders and validates every entry before copying encrypted files into the deployment checkout, creating one commit, and pushing its current branch to `origin`. Set `PUSH=false` for a local commit only. The checkout must be clean; with pushing enabled its branch must already exist on origin and have no unpushed commits.

Nothing is applied to the cluster. Your usual deployment process applies the generated files. Replacement is complete at the generated manifest level; reconciliation of an existing live Secret follows your controller/GitOps configuration.

## Two modes

```bash
SECRETS=(
  'override|{application}-secret|templates/api-key-secret.template|api-key=API_KEY'
)
```

- `override`: use supplied values only to create or replace the complete generated Secret.
- `existing`: read the mapped keys from a live source Secret and fill the same template before sealing for the target cluster.

Each application gets every listed Secret. Add more entries to `SECRETS` for more secret types. A mapping such as `api-key=API_KEY` fills `{{API_KEY_BASE64}}` in the template. Values are base64 encoded safely, rather than interpolated as YAML strings. For multiple keys use space-separated mappings, such as `username=USERNAME token=TOKEN`.

Names and paths support `{application}`, `{namespace}` and `{secret}` where applicable. Templates support `{{SECRET_NAME}}`, `{{NAMESPACE}}`, `{{APPLICATION}}` and mapped base64 values. The config is trusted Bash code: only source configs you control.

## Copy from another cluster

Change the relevant mode to `existing`, then save the source login before switching to the destination:

```bash
oc login https://api.source.example.com:6443
oc project source-namespace
export SOURCE_CONTEXT="$(oc config current-context)"
export SOURCE_NAMESPACE="$(oc project -q)"

oc login https://api.target.example.com:6443
oc project target-namespace
bash reseal-secret.sh local.conf
```

The source Secret uses the configured name. Only mapped data keys are copied; source annotations and metadata are not inherited. Output uses `--scope=namespace-wide`, binding it to the target namespace and encryption key. Override-only batches need no source login. Do not change kubeconfig contexts while a batch runs.

## Harbor robot pull secret

Enable the Harbor entry in the config, set the registry hostname and a private test image for each application, then supply the robot account name and token:

```bash
read -r -p 'Robot account name: ' HARBOR_USERNAME
read -rs -p 'Robot token: ' HARBOR_TOKEN; printf '\n'
export HARBOR_USERNAME HARBOR_TOKEN
bash reseal-secret.sh local.conf
unset HARBOR_USERNAME HARBOR_TOKEN
```

The token acts as the robot's password in registry authentication; the robot username is still required. `harbor-auth.template` defines the Docker auth JSON, and `harbor-pull-secret.template` defines the Secret. You can instead supply a complete Docker auth JSON string in `HARBOR_AUTH`.

The script checks that the test image rejects anonymous access and accepts the actual rendered pull credentials using `oc image info`. This checks registry manifest access from your machine; it does not test downloading all layers or running a Pod on OpenShift. Configure `HARBOR_CA_FILE` for an internal CA and `HARBOR_PLATFORM` if needed. Temporary auth files are deleted on exit; use a trusted workstation and appropriate filesystem permissions.

## Controller defaults

The controller is the Bitnami component that decrypts Sealed Secrets inside the cluster. Usually no extra setup is needed in this script. If your installation uses a different controller name or namespace from kubeseal's defaults, uncomment `CONTROLLER_NAME` and `CONTROLLER_NAMESPACE` in the config.

## Tests

```bash
bash tests/run-tests.sh
```

Offline tests use mock `oc`/`kubeseal` commands and real temporary Git repositories. They cover batch commits, replacement and copy modes, namespace selection, robot authentication checks, validation failures and unsafe output paths. No real credentials are included. Live OpenShift/Harbor integration and execution on macOS/Windows have not been verified here.

Keep real secret values out of Git and do not run the script with shell tracing enabled. Encryption is randomized, so resealing unchanged values can still produce a new commit.
