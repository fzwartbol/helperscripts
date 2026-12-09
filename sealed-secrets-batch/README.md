# Sealed Secrets batch

Bash script for Bitnami Sealed Secrets: generate YAML, commit and push one application repository at a time. Nothing is applied to the cluster.

## Requirements

- macOS Terminal or Windows Git Bash; Bash 3.2+, `oc`, Git, `curl` 7.55+, `base64`.
- Git authentication and author name/email configured.
- Bitnami Sealed Secrets + Bakito Sealed Secrets Web, accepting OpenShift bearer tokens. No local `kubeseal` required.

## Run

```bash
cp reseal-config.conf local.conf
# Edit local.conf: repositories, clusters, namespaces and Harbor settings.
bash reseal-secret.sh local.conf --dry-run
bash reseal-secret.sh local.conf
```

Paths are relative to the config directory. Use separate `*.local.conf` files for separate batches. Configs are sourced as Bash; keep credentials out of Git.

The script runs `oc login --web`, selects configured projects, seals and validates each app, then pushes a review branch. Open the Git server's PR link. Enter continues; `q` stops. PR creation and merging are manual.

## Configuration

| Array | Entry format |
| --- | --- |
| `APPLICATIONS` | `app\|git-url\|optional-base-branch` |
| `ENVIRONMENTS` | `ota/prd\|https://api.cluster:6443\|namespace\|output.yaml` |
| `SECRETS` | `copy/override\|metadata-name\|file.template\|key=VARIABLE\|optional-filename.yaml` |

- **override:** complete Secret from supplied values; generates every environment.
- **copy:** reads the live OTA Secret and reseals for PRD. Missing source Secrets are skipped; other failures stop the batch.
- **OTA:** cluster-wide. Empty/omitted namespace is omitted from output; the current project is used internally and for copy lookups.
- **PRD:** strict, bound to name and namespace. Multiple PRD entries may share a Secret name across different namespaces.

One repository per application. Omit the base branch to use the remote default. Plain text templates use `{{SECRET_NAME}}`, `{{NAMESPACE}}`, `{{SECRET_KEY}}` and `{{VARIABLE_BASE64}}`; see `templates/`.

## Filenames

`SECRETS`' optional filename replaces the environment basename, preserving its directory. Without it, the full environment output path is used.

In that filename, `{target}` is the environment basename without the extension and leading `{secret}_` or `{secret}-`:

| Environment output | Secret filename | Result |
| --- | --- | --- |
| `secrets/{secret}_prd.yaml` | `secret-x-{target}.yaml` | `secrets/secret-x-prd.yaml` |
| `secrets/{secret}-test-sim_prd.yaml` | `secret-x-{target}.yaml` | `secrets/secret-x-test-sim_prd.yaml` |

`-_{target}` also joins with a single `-`. Elsewhere, `{target}` means `ota`/`prd`. Names and paths also support `{application}`, `{namespace}` and `{secret}`. Filename changes do not delete old files.

## Git options

```bash
BRANCH_NAME='feature/sealed-secret-{id}' # {id}: six random hex characters per run
COMMIT_MESSAGE='Update sealed secrets'
CREATE_PR=true
PUSH=true
PAUSE_AFTER_PR=true
```

These are the defaults. An exact `BRANCH_NAME`, such as `feature/SEC-123`, is also supported. Use a fresh name per run; remote branches are never force-pushed. The same branch name is used across application repositories.

`PUSH=false` retains local commits. `CREATE_PR=false` pushes directly to the base branch. Failed commits/pushes retain checkouts for recovery; earlier successful pushes remain.

## Harbor and connection options

Set `HARBOR_REGISTRY`, `HARBOR_TEST_IMAGE` (private image) and `HARBOR_USERNAME` in the config. Harbor overrides prompt once for the robot token; `HARBOR_TOKEN` in private config/environment skips the prompt. Copy mode reuses existing credentials.

`oc image info` verifies authenticated manifest access, not a Pod pull. Optional settings: `OC_BIN`, `HARBOR_CA_FILE`, `HARBOR_PLATFORM`, `OTA_WEB_URL`, `PRD_WEB_URL`, `WEB_CA_FILE` (examples in the config).

The web URL defaults to `https://sealedsecrets.apps.<cluster>`. Plaintext is sent over HTTPS to `/api/kubeseal`; output is checked through `/api/validate`. The specific external-`certURL` HTTP 409 continues with a warning that controller decryption was not verified. Other validation failures stop publication.

## Tests

```bash
bash tests/run-tests.sh
```

Offline tests use mock `oc`/`curl` and real temporary Git repositories. Live cluster integration and native macOS/Windows execution are not covered.
