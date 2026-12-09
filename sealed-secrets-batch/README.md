# Sealed Secrets batch

One Bash script to create or replace Bitnami Sealed Secrets (OTA cluster-wide, PRD strict) and push a review branch in each application repository, one app at a time. Use the PR link printed by your Git server after the push. The script does not generate an additional URL. The default config creates Harbor robot pull secrets. Secret layouts are ordinary `.template` text files.

`ENVIRONMENTS` defines the clusters: in `copy` mode OTA is the source and PRD is the destination; in `override` mode both receive generated files. If you have an older config, rename `TARGETS` to `ENVIRONMENTS`.

## Quick start

Requires Bash 3.2+, `oc`, `curl` (7.55+), Git and standard shell utilities. No local `kubeseal` is needed. Use Terminal on macOS or Git Bash on Windows. Each target must already have Bitnami Sealed Secrets and Bakito Sealed Secrets Web (API checked against v3.3.2), with a route accepting its OpenShift bearer token.

1. Make sure Git can authenticate to your repositories using SSH or your HTTPS credential helper, and that your Git author name/email are configured.
2. Copy `reseal-config.conf` to `local.conf`. Set `APPLICATIONS` to `app-name|git-url` entries (optionally append `|branch`), then set `HARBOR_REGISTRY`, a private `HARBOR_TEST_IMAGE`, and the cluster URLs/namespaces/output paths in `ENVIRONMENTS`. Relative paths are resolved from the config's directory.
3. Set `HARBOR_USERNAME` in your config for Harbor overrides, then run the script. Only Harbor override entries prompt for a missing token/password (hidden input). Other secrets and copy mode do not prompt for Harbor credentials. Your existing Git authentication is enough; no Bitbucket API token is needed. It runs `oc login --web` for OTA and PRD, using the cluster URLs in the config:

```bash
bash reseal-secret.sh local.conf --dry-run
bash reseal-secret.sh local.conf
```

The dry run lists destinations without logging in, cloning repositories, or reading/sealing secrets. A normal run completes one application at a time: clone, generate and check that app's files, commit on a new branch with a six-character random suffix (for example `feature/sealed-secret-a1b2c3`), push, and show the Git server output before starting the next app. Use its `remote:` PR link; no second link is generated. Open the link using your existing company browser login, check the source/destination branches, and submit the PR yourself. After each review-branch push, the script pauses: press Enter to continue after reviewing/creating the PR, or type `q` to stop. Closing stdin also stops the run, including in noninteractive shells. Set `PAUSE_AFTER_PR=false` for an unattended batch. The script does not create, merge or check the status of PRs. A later error stops the run, but earlier pushed branches and links remain usable.

Git URLs are cloned automatically into temporary directories. The optional third `APPLICATIONS` field is the PR destination branch; otherwise the remote default branch is used. Checkout and cleanup locations are printed. Successful pushes clean up their temporary clones at the end; `PUSH=false` keeps local commits without pushing or printing PR links. Commit or push failures retain the checkout for recovery. Secret/auth temporary files are always cleaned up separately.

`CREATE_PR=true` keeps changes on a review branch instead of pushing directly to the destination branch. The script does not call the Bitbucket API or derive a web URL from the Git hostname. `BITBUCKET_URL`, `BITBUCKET_TOKEN` and `BITBUCKET_CA_FILE` are unused and can be removed from older configs. For direct-to-branch pushes, explicitly set `CREATE_PR=false`. If the server does not print a PR link, open the repository in your browser and select the pushed `feature/sealed-secret-...` branch.

Nothing is applied to the cluster. Your usual deployment process applies the generated files. Replacement is complete at the generated manifest level; reconciliation of an existing live Secret follows your controller/GitOps configuration.

HTTPS and SSH Git URLs are supported. Keep tokens out of URLs; use your normal Git authentication. A branch specified after the URL must already exist and must be a branch, not a tag. Do not list the same repository under different URL spellings.

Existing local paths still work (`app-name|../checkout`), using the checkout's current branch. Local checkouts must be clean; when pushing, the branch must exist on origin and have no unpushed commits.

## Finding oc

The script prints `Using oc: /absolute/path/to/oc` and uses that exact executable for every call. It looks for `oc`, then `oc.exe`, on Bash's PATH. If necessary, set its location in the config:

```bash
OC_BIN='/c/Tools/OpenShift/oc.exe' # Windows Git Bash example
# OC_BIN='/opt/homebrew/bin/oc'  # macOS example
```

Use your actual executable path. Quote paths containing spaces. Relative paths are resolved from the config directory. Shell aliases are not used; point to the executable itself.

## OTA and PRD from the same value

```bash
# OTA: environment | cluster API URL | filename
# PRD: environment | cluster API URL | namespace | filename
ENVIRONMENTS=(
  'ota|https://api.ota.example.com:6443|secrets/{secret}_ota.yaml'
  'prd|https://api.prd.example.com:6443|my-team-prd|secrets/{secret}_prd.yaml'
)
```

With the bundled Harbor entry and its optional filename pattern, this creates:

| File | Secret name | Manifest namespace | Scope / cluster |
| --- | --- | --- | --- |
| `secrets/Sealer-secret-harbor-pull_ota.yaml` | `app-one-harbor-pull` | Omitted | Cluster-wide / OTA |
| `secrets/Sealer-secret-harbor-pull_prd.yaml` | `app-one-harbor-pull` | `my-team-prd` | Strict (name + namespace) / PRD |

Both files contain the same supplied key/value, encrypted separately using each cluster's controller. Before encryption, the script sets cluster-wide scope for `ota` and strict scope for `prd` (and other destinations). Strict scope has neither wide-scope annotation and binds the ciphertext to both `metadata.name` and `metadata.namespace`. Existing files must be resealed to change scope; removing an annotation from already encrypted output is not enough. Both files go into one commit per app repository. If either target cannot seal or fails validation, that app is not committed or pushed. Branches already pushed for earlier apps remain available for review. Configure deployments to select only the file for their environment.

The script calls `oc login --web` once per configured environment and captures the resulting context internally. Complete the SSO login in your browser when prompted; credentials are not stored in this config. Each seal/validation uses the captured context, so logging in to PRD does not redirect OTA output to PRD. No OTA/PRD context exports are needed. After each login, the script runs `oc project` for a configured namespace and captures the resulting context. If the namespace contains `{application}`, it selects the expanded project when processing each app instead. A failed project switch stops the run. Dry runs do not switch projects. When the OTA namespace is omitted or empty (`ota|https://api.ota.example.com:6443||secrets/{secret}_ota.yaml`), the generated YAML omits both `metadata.namespace` and `spec.template.metadata.namespace`. The current OTA project is used internally for sealing/validation and for locating source Secrets in copy mode; it is not written to the output. OTA encryption remains cluster-wide. Select the deployment namespace through your overlay or `oc -n NAMESPACE apply -f FILE`. You can optionally specify an OTA metadata namespace explicitly, such as `ota|https://api.ota.example.com:6443|ota|secrets/{secret}_ota.yaml`.

To process just one environment, keep only its entry in `ENVIRONMENTS`. For the earlier current-project workflow, set `ENVIRONMENTS=()`, `OUTPUT_PATH='overlays/{namespace}/secrets/{secret}.yaml'`, and `SEALED_SECRETS_WEB_URL` to that cluster's web GUI URL, then use `oc login --web` and `oc project` before running.

## Two modes

For Harbor, the default entry is:

```bash
SECRETS=(
  'override|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH'
)
```

The script builds `HARBOR_AUTH` from your robot name and token using the external auth template. Change `override` to `copy` to copy a source pull Secret instead. The Harbor key stays `.dockerconfigjson`; `KEY_NAME` applies only to generic key/value secrets and can stay commented out when you only use Harbor.

For an optional generic Secret, use:

```bash
APPLICATIONS=(
  'app-one|ssh://git@bitbucket.company.nl:7999/TEAM/app-one.git'
  'app-two|https://github.com/your-team/app-two.git|main'
)
KEY_NAME='database-password'
SECRETS=(
  "override|{application}-secret|templates/sealed-secret.template|${KEY_NAME}=SECRET_VALUE"
)
```

- `override`: use supplied values only to create or replace the complete generated Secret.
- `copy`: read the live Secret from the configured OTA namespace and reseal it for PRD/other environments. OTA is the source only. A missing Secret prints a skip message and continues with the next entry/app. Existing output files are left untouched. If every entry is skipped, no commit, branch or PR link is created. Permission, connection, missing-key and validation errors still stop the run.

Each application gets every listed Secret. Add more entries to `SECRETS` for more secret types. The generic `sealed-secret.template` uses `{{SECRET_KEY}}` for the configured key name and `{{SECRET_VALUE_BASE64}}` for its value. In `copy` mode the configured key is also the key read from the source Secret. Values are base64 encoded safely, rather than interpolated as YAML strings. For multiple keys, use a custom text template with those keys and value placeholders, and space-separated mappings such as `username=USERNAME token=TOKEN` (filling `{{USERNAME_BASE64}}` and `{{TOKEN_BASE64}}`).

The optional fifth `SECRETS` field controls the output filename independently of the Secret name:

```bash
# mode | metadata.name | input template | key mapping | optional output filename
SECRETS=(
  'override|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH|Sealer-secret-harbor-pull_{target}.yaml'
)
```

For application `application`, this writes `Sealer-secret-harbor-pull_ota.yaml` and `Sealer-secret-harbor-pull_prd.yaml`; both contain `metadata.name: application-harbor-pull`. The input `.template` file is selected separately. The filename pattern replaces only the filename portion of the environment output path, preserving its directory. In this optional filename field, `{target}` comes from the environment output basename without its `.yaml`/`.yml` extension and leading `{secret}_` or `{secret}-`, rather than the environment label. For example, `{secret}_prd.yaml` supplies `prd` and `{secret}_namespace2_prd.yaml` supplies `namespace2_prd`. For `{secret}-test-sim_prd.yaml`, `{target}` is only `test-sim_prd`; the Secret metadata name is not included. Both `secret-x-{target}.yaml` and `secret-x-_{target}.yaml` produce `secret-x-test-sim_prd.yaml` (the mixed `-_` join immediately before `{target}` is reduced to `-`). A basename without that prefix uses its complete stem. Outside the optional filename field, `{target}` still means the environment label (`ota`, `prd`, etc.).

Two PRD namespaces can therefore use the same Secret definition, including its optional filename pattern:

```bash
ENVIRONMENTS=(
  'prd|https://api.prd.example.com:6443|namespace-one|secrets/{secret}_prd.yaml'
  'prd|https://api.prd.example.com:6443|namespace-two|secrets/{secret}_namespace2_prd.yaml'
)
```

With the Harbor definition above, this writes `secrets/Sealer-secret-harbor-pull_prd.yaml` and `secrets/Sealer-secret-harbor-pull_namespace2_prd.yaml`. Both keep the same Secret metadata name and are sealed strictly for their respective namespaces. The environment label still selects strict PRD scope and the PRD web endpoint. Duplicate filenames are rejected separately from duplicate Secret identities; identical names in different namespaces are allowed.

Omit the fifth field to use the complete `ENVIRONMENTS` output pattern as before. Or set it to `{secret}_{target}.yaml` to use the Secret name as the filename base. It supports the same placeholders as the environment path, requires `.yaml` or `.yml`, and cannot contain directories. Different secrets cannot generate the same output path in one repository. Existing configs still work. Changing a filename does not delete the previous file; remove the old file in your PR if you are renaming it.

Names and paths support `{application}`, `{namespace}`, `{secret}` and `{target}` where applicable. Templates support `{{SECRET_NAME}}`, `{{NAMESPACE}}`, `{{APPLICATION}}`, `{{SCOPE}}`, `{{SECRET_KEY}}` for a single-key template, and mapped base64 values. The config is trusted Bash code: only source configs you control.

## Copy Harbor from OTA to a new PRD namespace

Use the existing `copy` mode and environment settings:

```bash
ENVIRONMENTS=(
  'ota|https://api.ota.example.com:6443|old-ota-namespace|secrets/{secret}_ota.yaml'
  'prd|https://api.prd.example.com:6443|new-prd-namespace|secrets/{secret}_prd.yaml'
)
SECRETS=(
  'copy|{application}-harbor-pull|templates/harbor-pull-secret.template|.dockerconfigjson=HARBOR_AUTH'
)
```

Run the config normally. Both browser logins are automatic. In `copy` mode, OTA supplies the live Kubernetes Secret; its output path is unused. PRD receives a newly sealed file bound to `new-prd-namespace`, with the same Secret name and Docker credentials. No separate source setting or new robot token is needed. The copied credentials are checked against your configured private Harbor image before committing.

If the OTA namespace is omitted, its current project after login is used. Both source and destination namespaces may contain `{application}`. You need permission to read the source Secret. Copying ciphertext directly between clusters would not work, so the script reads the source values and encrypts them again. Source annotations and other metadata are not inherited.

`override` continues to generate files for every configured environment using the supplied values. A batch can include both modes: only its copy entries skip OTA output. Files already in the repository are not deleted.

For configurations without an OTA environment, advanced usage can still supply `SOURCE_CONTEXT` and optionally `SOURCE_NAMESPACE`. Do not change kubeconfig contexts while a batch runs.

## Harbor robot pull secret

The Harbor entry is enabled by default. Set the registry hostname and a private test image for each application. Configure `HARBOR_USERNAME` in your local config. Only `override` entries with `.dockerconfigjson=HARBOR_AUTH` prompt once for a missing token/password before login/rendering begins; token input is hidden. The username is never prompted. Generic secret entries do not request Harbor credentials. `copy` mode uses the source Secret and never asks for new Harbor credentials. Supplying a complete `HARBOR_AUTH` also skips the prompts. Dry runs never prompt.

Set the robot username in your config (single quotes preserve `$` in robot names). You may optionally supply the token in a private config to skip its prompt:

```bash
HARBOR_USERNAME='robot$project+pull'
# HARBOR_TOKEN='your-robot-token'
```

A supplied `HARBOR_TOKEN` environment variable also skips its prompt. Do not commit real passwords/tokens. A missing username produces a config error rather than a prompt. Without interactive input, supply the token in private config/environment; otherwise the script exits with a token-specific error.

The token acts as the robot's password in registry authentication; the robot username is still required. `harbor-auth.template` defines the Docker auth JSON, and `harbor-pull-secret.template` defines the Secret. You can instead supply a complete Docker auth JSON string in `HARBOR_AUTH`.

The script checks that the test image rejects anonymous access and accepts the actual rendered pull credentials using `oc image info`. This checks registry manifest access from your machine; it does not test downloading all layers or running a Pod on OpenShift. Configure `HARBOR_CA_FILE` for an internal CA and `HARBOR_PLATFORM` if needed. Temporary auth files are deleted on exit; use a trusted workstation and appropriate filesystem permissions.

## Sealed Secrets Web API

For the usual route naming, the URL is derived automatically:

```text
https://api.<cluster>.<company>.nl:6443
    -> https://sealedsecrets.apps.<cluster>.<company>.nl
```

The script obtains the token for each captured `oc` context and uses it as a bearer token. It sends the rendered Secret over HTTPS to `POST /api/kubeseal` and checks the result with `POST /api/validate`. The web service receives the unencrypted Secret, as it does when using its GUI. Credentials go through stdin/protected temporary files rather than process arguments; temporary files are cleaned up on exit.

For a different route name or a path prefix, set optional overrides:

```bash
OTA_WEB_URL='https://sealedsecrets.apps.ota.example.com'
PRD_WEB_URL='https://sealedsecrets.apps.prd.example.com'
# WEB_CA_FILE='/path/to/company-ca.pem'
```

Use the web GUI base URL, without `/api/kubeseal`. Requests do not follow redirects, and HTML login pages are rejected. An HTTP 401/403 or redirect means the web route did not accept the cluster token; browser SSO cookies alone do not authenticate this script. TLS verification remains enabled; use `WEB_CA_FILE` if your company CA is not in curl's trust store.

Manifest identity and scope checks are always required before committing. Bakito disables `/api/validate` when configured with an external `certURL`. Only its specific HTTP 409 `validate can't be used with CertURL (...)` response continues with a warning: controller decryption has not been verified. Other validation failures still stop the batch. Harbor pull-access checks remain required for Harbor secrets. No controller name/namespace setting is needed in this script: the web service manages that connection.

Custom Secret templates need the Secret name, namespace, type and data; scope annotations are not required. The script sets/removes scope annotations locally with `oc annotate --local` before sealing. This also normalizes the old bundled templates that used `{{SCOPE}}`. Nothing is applied to a cluster by that command.

API reference: [Bakito v3.3.2](https://github.com/bakito/sealed-secrets-web/tree/v3.3.2), including its [sealing handler](https://github.com/bakito/sealed-secrets-web/blob/v3.3.2/pkg/handler/kubeseal.go) and [validation handler](https://github.com/bakito/sealed-secrets-web/blob/v3.3.2/pkg/handler/validate.go).

## Tests

```bash
bash tests/run-tests.sh
```

Offline tests use mock `oc`/`curl` commands and real temporary Git repositories. They cover bearer authentication, per-cluster web routes, rejected HTTP/SSO responses, validation and output checks, OTA cluster-wide annotations and annotation-free PRD strict sealing, optional OTA manifest namespaces, automatic environment login, one login per cluster across multiple apps, underscore output names, shared input values, per-environment namespaces and cluster selection, validation failures across environments, Git URL cloning, branch selection, retained commits on push failure, separate app repositories, configurable keys, sequential review branches, Git-provided PR links without duplicates, Enter/quit/EOF review pauses and push failure recovery, missing-secret skips, replacement and copy modes, namespace selection, robot authentication checks, Harbor-only password prompts, configured usernames, generic/copy prompt skips, config/environment inputs, validation failures and unsafe output paths. No real credentials are included. Live OpenShift/web API/Harbor/Bitbucket integration and execution on macOS/Windows have not been verified here.

Keep real secret values out of Git and do not run the script with shell tracing enabled. Encryption is randomized, so resealing unchanged values can still produce a new commit.

