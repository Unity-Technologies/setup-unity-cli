# Setup Unity CLI

Installs the [Unity CLI](https://docs.unity.com/en-us/unity-cli) (`unity`) on a GitHub Actions runner and
adds it to `PATH`.

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: Unity-Technologies/setup-unity-cli@v1
  - run: unity --version
```

## Inputs

| Input | Default | Description |
|---|---|---|
| `version` | `latest` | `latest`, or an exact version such as `1.0.1`. Pin a version for reproducible builds. |
| `channel` | `stable` | Release channel when `version` is `latest`: `stable` or `beta`. |
| `cache` | `true` | Cache the downloaded binary between workflow runs. |
| `non-interactive` | `true` | Sets `UNITY_NON_INTERACTIVE=1` for later steps, so no command waits on a prompt. |
| `license-server` | | Floating license server URL. When set, the Editor leases a floating seat from it when it starts. See [Licensing](#licensing). |

## Outputs

| Output | Description |
|---|---|
| `version` | The installed Unity CLI version. |
| `path` | Full path to the installed `unity` binary. |
| `cache-hit` | `true` when the binary came from the cache. `false` when a preinstalled CLI was reused. |

## Supported runners

GitHub-hosted and self-hosted runners on Linux, macOS and Windows, x64 and ARM64. Linux needs glibc 2.31 or
newer (Ubuntu 20.04, Debian 11 and later); Alpine and other musl images are not supported. The runner needs
`bash` and `curl`; Windows runners use the Git Bash that ships with them.

## Containers

The `unity/editor-base` Docker image ships the Unity CLI at `/usr/local/bin/unity`. When a job runs in
that container and that binary's SHA-256 matches the release manifest for the version the action
resolves, the action reuses it. It downloads nothing, skips the cache and leaves `PATH` alone. The `path`
output points at that binary. A preinstalled binary is never run before its checksum matches.

Pin `version` to the image's CLI version, which is in the image label `com.unity.cli.version`. With a
different version, `latest` when the image is behind, or any binary whose checksum does not match, the
action installs the requested one and puts it ahead of the preinstalled one on `PATH`.

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    container: unity/editor-base:<tag>
    steps:
      - uses: Unity-Technologies/setup-unity-cli@v1
        with:
          version: 1.1.0 # the image's com.unity.cli.version
```

## Building and testing a Unity project

Sign-in uses a Unity Cloud service account read from the environment, so credentials never appear on a
command line. Pass them only to the steps that need them, never to this action.

```yaml
jobs:
  build:
    runs-on: [self-hosted, linux] # a runner that can reach your license server
    env:
      UNITY_FORMAT: github # failures show up as annotations
    steps:
      - uses: actions/checkout@v4
      - uses: Unity-Technologies/setup-unity-cli@v1
        with:
          version: 1.2.0
          license-server: ${{ vars.UNITY_LICENSE_SERVER }}

      - name: Install the Unity Editor
        env:
          UNITY_SERVICE_ACCOUNT_ID: ${{ secrets.UNITY_SERVICE_ACCOUNT_ID }}
          UNITY_SERVICE_ACCOUNT_SECRET: ${{ secrets.UNITY_SERVICE_ACCOUNT_SECRET }}
        run: unity install 6000.0.32f1 --yes --accept-eula

      - name: Test
        env:
          UNITY_SERVICE_ACCOUNT_ID: ${{ secrets.UNITY_SERVICE_ACCOUNT_ID }}
          UNITY_SERVICE_ACCOUNT_SECRET: ${{ secrets.UNITY_SERVICE_ACCOUNT_SECRET }}
        run: unity test --report-format junit --output test-results.xml

      - name: Build
        env:
          UNITY_SERVICE_ACCOUNT_ID: ${{ secrets.UNITY_SERVICE_ACCOUNT_ID }}
          UNITY_SERVICE_ACCOUNT_SECRET: ${{ secrets.UNITY_SERVICE_ACCOUNT_SECRET }}
        run: unity build --target StandaloneLinux64 --output build/
```

`unity ci init` generates a complete workflow for your project, including Library caching, the Editor's Linux
runtime libraries and test sharding.

## Licensing

The Editor needs a license to build and test. Service-account sign-in covers Unity services only.

### Floating licenses (recommended)

With a [Unity Licensing Server](https://docs.unity.com/en-us/licensing-server), set `license-server` and the
Editor leases a floating seat each time it starts. The action runs `unity license server set`, which:

- needs Unity CLI 1.2.0 or newer;
- checks that the server answers as healthy before it saves it, so the runner must reach the server;
- writes the machine-wide license settings, so it runs through `sudo` on Linux and macOS. GitHub-hosted runners
  allow that. A self-hosted runner needs to run as root, or passwordless `sudo` that may keep environment
  variables: `NOPASSWD: ALL`, or a rule with the `SETENV` tag. Under `sudo` the health check takes its proxy
  and CA from the job's environment variables only, never from a proxy saved in the runner user's CLI
  settings, so a runner behind a proxy sets `HTTPS_PROXY` (or `UNITY_PROXY`) for this step.

The server URL is not a secret, but a repository variable keeps it out of the workflow file.

#### Servers that require client authentication

`license-server` still works when the server requires client authentication, because the health check
needs no credentials. The Editor's Licensing Client sends the credential when it leases a seat, so pass it
from a secret to the steps that start the Editor, never to this action:

```yaml
      - name: Build
        env:
          UNITY_LICENSING_SERVER_API_KEY: ${{ secrets.UNITY_LICENSING_SERVER_API_KEY }}
        run: unity build --target StandaloneLinux64 --output build/
```

Use `UNITY_LICENSING_SERVER_TOKEN` instead for a bearer token. Each also has a `_FILE` form that names a
file holding the value, which wins when both are set. If a key and a token are both present, the server
uses the key.

### Serial keys

If you have a serial key and no floating license server, activate it after the Editor is installed and return
it when the job ends, so the activation does not count against your limit:

```yaml
      - name: Activate the Unity license
        env:
          UNITY_LICENSE_SERIAL: ${{ secrets.UNITY_LICENSE_SERIAL }}
        run: unity license activate

      # ... test and build ...

      - name: Return the Unity license
        if: always()
        env:
          UNITY_SERVICE_ACCOUNT_ID: ${{ secrets.UNITY_SERVICE_ACCOUNT_ID }}
          UNITY_SERVICE_ACCOUNT_SECRET: ${{ secrets.UNITY_SERVICE_ACCOUNT_SECRET }}
        run: unity license return --yes
```

## Security

- The binary is checked against the SHA-256 in the release manifest before it is installed, and again when
  it is restored from the cache. The manifest comes from the same CDN as the binary, so the check proves
  the download is intact, not who published it. Every request is HTTPS only, redirects included.
- Inputs are validated against allowlists and passed to the script through environment variables.
- The action takes no secrets. `license-server` must be a plain `http` or `https` URL.
- Pin the action to a full commit SHA if your policy requires it.

## License

[Unity Companion License](LICENSE.md). Contributions: see [CONTRIBUTING.md](CONTRIBUTING.md).
