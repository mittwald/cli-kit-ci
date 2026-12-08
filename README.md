# cli-kit-ci

CI for Go command-line tools, on GitHub Actions and on GitLab CI/CD: tests,
lint, security checks, container images and GoReleaser releases with deb and
rpm packages that register an APT repository. It pairs with the library
[github.com/mittwald/cli-kit](https://github.com/mittwald/cli-kit): release
archives are named the way `cli-kit/selfupdate` expects, and version
information is stamped into `cli-kit/buildinfo`.

- **GitHub Actions**: reusable workflows in [`.github/workflows`](.github/workflows)
  (`go-verify`, `go-security`, `go-container`, `go-release`).
- **GitLab CI/CD**: components in [`templates`](templates), published to the
  CI/CD Catalog of a GitLab instance that mirrors this repository.

Both run the same scripts: the release's configuration generator, its
GoReleaser run and the container build are written once, in the GitLab
components, and copied into the workflows; [`test/github-sync.sh`](test/github-sync.sh)
fails when they differ. Inputs have the same names on both platforms.

Nothing in this repository points at a particular APT repository, Homebrew
tap or registry. Organizations set their defaults as CI/CD variables
(GitLab) or as variables and secrets (GitHub), and inputs override them; see
[Configuration through variables](#configuration-through-variables).

## GitHub Actions

### Quick start

```yaml
# .github/workflows/ci.yml
name: CI

on:
  push:
    branches: [main]
    tags: ["v*"]
  pull_request:

permissions:
  contents: read

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  verify:
    uses: mittwald/cli-kit-ci/.github/workflows/go-verify.yml@<version>
    with:
      test-packages: tmux

  security:
    uses: mittwald/cli-kit-ci/.github/workflows/go-security.yml@<version>

  release:
    needs: [verify, security]
    if: startsWith(github.ref, 'refs/tags/v')
    permissions:
      contents: write
    uses: mittwald/cli-kit-ci/.github/workflows/go-release.yml@<version>
    with:
      maintainer: Jane Doe <jane@example.com>
    # The APT variables and the trigger secrets of the repository or the
    # organization (see below).
    secrets: inherit
```

Pushing a tag like `v1.2.3` on the default branch releases it: GoReleaser
builds the binaries, archives, `checksums.txt` and deb and rpm packages, and
publishes them as a GitHub release. No `.goreleaser.yaml` is needed.

Pin `<version>` to a release of this repository (`2.0.0`) or to a commit SHA;
Dependabot (`package-ecosystem: github-actions`) keeps either up to date.

### Workflows

| Workflow | Jobs | GitLab counterpart |
|---|---|---|
| `go-verify.yml` | `go-test` (build, vet, `go test -race`), `go-mod-tidy`, `go-lint` (golangci-lint, `modernize`) | `go-verify` |
| `go-security.yml` | `govulncheck`, `gosec` | `go-security` |
| `go-container.yml` | `container-image`: the Dockerfile built in every run, pushed for version tags and the default branch | `go-container` |
| `go-release.yml` | `go-release`: GoReleaser on version tags; `go-release-apt`: notifies the APT repository of a stable release | `go-release`, `go-release-apt` |

They behave like the components described [below](#gitlab-cicd), with these
differences:

- Go comes from `actions/setup-go`: `go-version: "1.27"` is the newest 1.27
  patch release (`check-latest`). `go-toolchain` sets `GOTOOLCHAIN` for the
  release build instead.
- `test-packages` are Ubuntu packages, installed with `sudo apt-get`.
- `goprivate` sets `GOPRIVATE`; the jobs fetch private modules from
  github.com with the secret `GOPRIVATE_TOKEN`.
- `go-security` has no SAST or secret detection jobs: enable CodeQL and
  secret scanning in the repository's settings.
- `go-container` pushes to `ghcr.io/<owner>/<repository>` by default and
  needs `packages: write` on the calling job. It logs in only to push, to
  `registry` (default `ghcr.io`) with the secrets `REGISTRY_USERNAME` and
  `REGISTRY_PASSWORD`, or with the workflow's token.
- `go-release` needs `contents: write` on the calling job. Its inputs are
  go-release's, except: `before-script` is a string of shell commands, run
  in a step of its own (write to `$GITHUB_ENV` to pass variables on);
  `needs` does not exist (use `needs:` on the calling job) and
  `download-artifacts` (a pattern) downloads artifacts of earlier jobs into
  the module directory; `latest` and `apt-files` do not exist; `homebrew`
  is not supported yet and fails the release. With `dry-run: true` it builds
  a snapshot in every run and keeps the files as the workflow artifact
  `artifact-name` (default `release`).
- An empty APT input takes the variable of the same purpose
  (`CLI_KIT_DEFAULT_APT_REPO_URL`, ...); `apt-repo-url: none` turns the APT
  repository off whatever the variables say.

### Publishing deb packages to an APT repository

The packages are built and published as release assets by `go-release` on
GitHub, but the APT repository that serves them is not part of this
repository: it signs its index with its own key and lives wherever its owner
runs it. `go-release-apt` tells it about each stable release (`v1.2.3`, not
`v1.2.3-rc.1`), and the repository fetches the packages itself:

1. `go-release` publishes the GitHub release, with
   `<package>_<version>_linux_<arch>.deb` and `checksums.txt`.
2. `go-release-apt` posts the release's coordinates to the secret
   `CLI_KIT_APT_TRIGGER_URL`, in the form of GitLab's
   [pipeline trigger API](https://docs.gitlab.com/ci/triggers/), with the
   secret `CLI_KIT_APT_TRIGGER_TOKEN` as `token` and `apt-trigger-ref` (or
   the variable `CLI_KIT_APT_TRIGGER_REF`, else `main`) as `ref`, and these
   variables:

   | Variable | Value |
   |---|---|
   | `APT_SOURCE` | `github` |
   | `APT_PACKAGE` | the `name` input; empty means the repository name |
   | `APT_PROJECT_NAME` | the repository name |
   | `APT_VERSION` | the tag, `v1.2.3` |
   | `APT_GITHUB_REPOSITORY` | `<owner>/<repository>` |
   | `APT_RELEASE_URL` | `https://github.com/<owner>/<repository>/releases/download/<tag>` |
   | `APT_DEBS` | the deb files' names, separated by spaces |
   | `APT_SOURCE_PIPELINE` | the URL of the workflow run |

3. The receiver checks that `APT_GITHUB_REPOSITORY` is one it publishes,
   downloads `$APT_RELEASE_URL/checksums.txt` and the deb files, verifies
   them against the checksums and their control fields against their names,
   and adds them to the signed repository.

Without the secret `CLI_KIT_APT_TRIGGER_URL` the job does nothing. It is
allowed to fail: the release is complete either way.

Why a notification, and not one of the alternatives:

| Mechanism | For | Against |
|---|---|---|
| **Notification (implemented)**: the workflow triggers the repository's pipeline, which downloads the release assets | Packages are in the repository within minutes; GitHub holds no signing key and no write access to the repository, only a token that starts one pipeline; the receiver checks everything it publishes; the same receiver works for GitLab and GitHub releases | The receiver must be reachable from GitHub's runners; every consumer needs the two secrets (organization secrets cover all) |
| Polling: the repository lists the releases of the GitHub repositories it publishes on a schedule | No secrets on GitHub, no inbound connection | Packages arrive only on the next run; the receiver keeps state about what it has seen; GitHub API rate limits |
| Upload: the workflow adds the packages to the repository itself | No receiver | The signing key or write access to the repository lives in every consumer's CI |
| Self-hosted runner inside the network | Reaches anything | A runner to operate, and public repositories' workflows on it |

Polling remains the fallback if the receiver cannot be reachable from
GitHub: it needs no change in this repository, since the receiver's import
step is the same.

### Homebrew

Not supported on GitHub yet: `homebrew: true` fails the release, so a tap is
never left half updated. The configuration generator has the place for it
(`brews`, generated for GitLab); a GitHub tap needs a `url_template` for
GitHub release assets and a token secret for the tap repository.

## GitLab CI/CD

The components are included from the GitLab project that mirrors this
repository, `<group>/cli-kit-ci` below:

```yaml
include:
  - component: $CI_SERVER_FQDN/<group>/cli-kit-ci/go-cli@~latest
```

That is all a CLI with its main package in `./cmd/<project-name>` (or at the
module root) needs. Merge requests and branches are tested; pushing a tag
like `v1.2.3` on the default branch releases it. No `.goreleaser.yaml` is
needed: the release job generates one.

A fuller example:

```yaml
include:
  - component: $CI_SERVER_FQDN/<group>/cli-kit-ci/go-cli@2
    inputs:
      binary: swctl
      description: Control app and system software across our clusters
      maintainer: Software team <software@example.com>
      test-packages: bash zsh fish
      homebrew: true
```

Pin a major version (`@2`) to get fixes and features without breaking
changes, or an exact version (`@2.0.0`) for full control. `@~latest` always
follows the newest release.

### Components

| Component | Adds |
|---|---|
| `go-cli` | Everything below, with one set of inputs; `go-container` only with `container: true` |
| `go-pipeline` | `workflow:` rules and the `verify`, `build` and `release` stages |
| `go-verify` | `go-test`, `go-mod-tidy`, `go-lint` |
| `go-security` | `govulncheck`, `gosec`, GitLab SAST, GitLab secret detection |
| `go-container` | `container-image`: a Dockerfile built in every pipeline, pushed for version tags and the default branch |
| `go-release` | `go-release`: GoReleaser on version tags; `go-release-latest` with `latest: true`; `go-apt-files` with `apt-files: true` |
| `go-release-apt` | `go-release-apt`: triggers the APT repository's project to publish each stable release's deb packages |

Include the parts separately when a project needs its own workflow or
stages; a project's own `workflow:` and `stages:` always win over the ones
`go-pipeline` sets.

### `go-pipeline`

- Merge request pipelines while a merge request is open, branch pipelines
  otherwise, tag pipelines for releases; never two pipelines for one push.
- A new commit cancels the interruptible jobs of the older pipeline on the
  same ref (`auto-cancel`: `interruptible`, `conservative` or `none`).
- Stages `verify`, `build` (go-container's) and `release`.

### `go-verify`

- `go-test`: `go build`, `go vet`, `go test -race` (`race: false` turns the
  race detector off). `test-packages` installs Debian packages first, for
  example the shells that completion-script tests load scripts into. A
  mirror outage does not fail the tests: the install tries four times, and
  if it still fails the job exits 75 and GitLab retries it up to twice. A
  failing test is not retried.
- `go-mod-tidy`: `go mod tidy -diff` and `go mod verify`, so `go.mod` and
  `go.sum` are tidy and the downloaded modules match their checksums.
- `go-lint`: golangci-lint with the project's configuration, plus the
  `modernize` linter unless `modernize: false`.

### `go-security`

- `govulncheck`: known vulnerabilities in dependencies and the standard
  library that the code can actually reach. Fails the pipeline.
- `gosec`: the Go security linter via golangci-lint, with the project's
  exclusions and `//nolint:gosec` comments. It fails the pipeline and lists
  every finding. Test files are left out, since tests start subprocesses,
  read fixtures by name and fake insecure servers on purpose;
  `gosec-tests: true` checks them too. `gosec-allow-failure: true` reports
  without failing, for a project that has not fixed or excluded its findings
  yet; `gosec: false` skips it.
- GitLab SAST (Semgrep with GitLab's rules) and secret detection (Gitleaks),
  from GitLab's own templates, moved into the `verify` stage and enabled for
  merge request pipelines.
  `disable-sast` and `disable-secret-detection` turn them off. Their results
  appear in the merge request security widget where the license includes it,
  and as job artifacts otherwise.

### `go-container`

`container-image` builds the Dockerfile in every pipeline, so a broken image
fails the merge request, and pushes it to `image` (default
`$CI_REGISTRY_IMAGE`, logged in with the job token):

| Pipeline | Image tag | Pushed |
|---|---|---|
| version tag (`v1.2.3`, `v1.2.3-rc.1`) | `v1.2.3` | yes |
| default branch | short commit SHA | yes |
| anything else, or `dry-run: true` | short commit SHA | no |

It never pushes a moving tag such as `latest`. The build always gets the
build argument `VERSION` (the image tag; declare `ARG VERSION` to stamp it
into the binary) plus `build-args`, one `KEY=value` per line, and pulls the
base images afresh (`--pull`). `context` (default `.`) and `dockerfile`
(default `<context>/Dockerfile`) are relative to the repository root. The
image is built from the commit: the job downloads no artifacts of earlier
jobs.

The job runs the Docker CLI (`docker-version`) against the runner host's
Docker daemon, for runners that mount `/var/run/docker.sock` into every job,
where a `docker:dind` service could not start next to it. On a runner
without that socket, give the job a `docker:dind` service.

### `go-release`

Runs GoReleaser for tags like `v1.2.3` or `v1.2.3-rc.1`, after the earlier
stages passed, and only for tags on the default branch
(`require-default-branch`). It publishes the archives to the project's
Generic Package Registry and creates the GitLab release, with the changelog
grouped by Conventional Commit type.

Without a configuration of its own, the job generates one that:

- builds static binaries for Linux (amd64, arm64, armv7), macOS (arm64,
  amd64) and Windows (amd64), reproducibly (`-trimpath`, commit timestamps);
- stamps version, commit and date into `cli-kit/buildinfo` and into
  `main.version`, `main.commit` and `main.date`;
- ships bash, zsh, fish and PowerShell completions generated with
  `<binary> completion <shell>` (`completions: false` for binaries without
  cobra's completion command);
- names archives `<name>-1.2.3-linux-amd64.tar.gz` and writes `checksums.txt`,
  which `selfupdate.VersionedAssets("<name>")` downloads and verifies;
- builds deb and rpm packages with the completions installed
  (`packages: false` to skip); with an APT repository configured, the deb
  package registers it on installation (see [APT](#apt));
- with `homebrew: true`, publishes a formula to the tap `homebrew-tap`
  (default: the variable `CLI_KIT_DEFAULT_HOMEBREW_TAP`);
- starts the release notes with `# <name> <tag>`, or with `release-header`,
  which may use GoReleaser templates (`# Example CLI {{ .Tag }}`).

The configuration it used is kept as the job artifact
`dist/goreleaser.used.yaml`. To customize beyond the inputs, commit that file
as `.goreleaser.yaml` in the module: the job then uses it as it is (or set
`config` to another path).

`dry-run: true` builds the complete release as a snapshot in every pipeline
and publishes nothing; this project tests itself that way.

The job clones the repository afresh with its whole history, so GoReleaser
finds the previous tag for the changelog. It builds with the newest patch
release of `go-version` (default `1.27`), resolved on the Go module proxy when
the job runs, so a Go security fix reaches the binaries without waiting for a
new GoReleaser image, and releases use the same Go as the verify jobs.
`go-toolchain` names a toolchain instead (`go1.27.4`, or `local` for the
image's Go).

#### Files from other jobs

A release can ship files GoReleaser does not build itself, such as a cgo
build from a job with the right toolchain:

```yaml
include:
  - component: $CI_SERVER_FQDN/<group>/cli-kit-ci/go-release@2
    inputs:
      before-script:
        - tar -czf "dist-extra/mytool-${CI_COMMIT_TAG#v}-linux-amd64-webview.tar.gz" mytool README.md
      extra-files: dist-extra/*-webview.*
```

- The release waits for every job of the earlier stages and downloads their
  artifacts. `needs` names the jobs instead, as `needs` entries (`- build:cgo`
  or `- job: build:cgo` with `artifacts: true`); the release then waits for
  those jobs only, so list every job it must not overtake.
- `before-script` runs in the module directory before GoReleaser, for example
  to package what another job built.
- `extra-files` are globs, relative to the module directory and separated by
  spaces, of the files to publish with the release: the generated
  configuration attaches them to the release and lists them in
  `checksums.txt`. A module's own configuration lists them in
  `release.extra_files` and `checksum.extra_files` itself. The job refuses to
  release when a glob matches nothing, lets git ignore the files (GoReleaser
  takes untracked files for a dirty checkout), and keeps them as the
  artifacts `dist/extra-files/*`. They must not be in `dist/`, which
  GoReleaser empties.

#### Stable download links

With `latest: true`, `go-release-latest` uploads the archives, packages,
`checksums.txt` and extra files of a stable release (`v1.2.3`, not
`v1.2.3-rc.1`) once more to the Generic Package Registry, under the version
`latest` and with the version taken out of the file names, so a link like
this always serves the newest release:

```text
$CI_API_V4_URL/projects/<id>/packages/generic/<name>/latest/<name>-linux-amd64.tar.gz
```

`checksums.txt` is uploaded as it is, with the versioned names. It is a job
of its own, so a failed upload can be retried without releasing again. Only
the newest stable tag replaces the files, so retrying an older release's job
leaves them alone, and the uploads of two releases run one after the other
(`resource_group`), never interleaved. The files are taken from GoReleaser's
output directory, also when a module's own configuration sets `dist`. With
`dry-run: true` it runs in every pipeline and only lists the uploads.

#### Homebrew

The formula is pushed to `homebrew-tap` (default: the variable
`CLI_KIT_DEFAULT_HOMEBREW_TAP`) with the variable `HOMEBREW_TAP_TOKEN`, and
downloads the archives with `DOWNLOADER_TOKEN`, a deploy token with
`read_package_registry` that ends up in the formula, so everyone who can read
the tap can read it. Use a deploy token that can only read packages. Users
install with:

```bash
brew tap <tap-owner> https://<gitlab-host>/<tap-project>.git
brew install <name>
```

GoReleaser reports its `brews` section as deprecated in favor of casks. The
component keeps formulas for now: the tap serves Linux and macOS alike, and
formula binaries are not quarantined by macOS. `brews` works until GoReleaser
v3.

### `go-release-apt`

Triggers the GitLab project of the APT repository, `apt-repo-project`
(default: the variable `CLI_KIT_DEFAULT_APT_REPO_PROJECT`), after the release
of a stable tag (`v1.2.3`), with the variables `APT_PACKAGE`,
`APT_PROJECT_NAME`, `APT_VERSION`, `APT_PROJECT_ID` and
`APT_SOURCE_PIPELINE`. That project's pipeline takes the deb packages of the
version from this project's Generic Package Registry, checks them and adds
them to its signed repository. `go-cli` includes it unless
`apt-repo-project` is empty, `packages` is `false` or `dry-run` is `true`;
without the variable the job leaves itself out. Include it yourself next to
`go-release` otherwise. It is allowed to fail: the release is complete
either way, and the repository's pipeline says why.

## APT

With an APT repository configured (`apt-repo-url`, `apt-repo-key` and
`apt-repo-name`, or their variables), the deb package carries the
repository's sources, key and APT pin below `/usr/share/<name>/apt/`, and its
postinst copies them to `/etc/apt` (`sources.list.d/<apt-repo-name>.sources`,
`keyrings/<apt-repo-name>.gpg`, `preferences.d/<apt-repo-name>.pref`). The
same on both platforms:

- Every tool shares these files, so no package owns them: the sources and
  the pin are written once and then left alone (set `Enabled: no` in the
  sources to stop using the repository; removing a package keeps them).
- The keyring holds every key a package brought (each one is kept in
  `keyrings/<apt-repo-name>.d/`), so an older package installed after a key
  rotation does not take the new key back; delete a retired key's file there
  and reinstall a tool to drop it.
- The deb depends on `ca-certificates` for the HTTPS repository.
- The pin gives the repository the priority 100, below the distribution's
  500: it adds packages and updates its own, but never replaces a package of
  the distribution.
- The rpm carries none of it.

`apt-repo-name` is the Origin of the repository's `Release` file, which the
pin selects, so it has to match the repository. `apt-repo-key` is the
repository's public key as one line of base64, so it survives the inputs'
interpolation:

```bash
gpg --export <fingerprint> | base64 -w0
```

The generated configuration packages these files itself. go-release writes
them to `.cli-kit-ci/apt/` in the module directory for every configuration,
so a module's own `.goreleaser.yaml` lists them in its nfpm (the postinst
takes the package name from dpkg, so the same files serve every package):

```yaml
nfpms:
  - package_name: <package>
    # ...
    contents:
      - src: .cli-kit-ci/apt/<apt-repo-name>.gpg
        dst: /usr/share/<package>/apt/<apt-repo-name>.gpg
        packager: deb
      - src: .cli-kit-ci/apt/<apt-repo-name>.sources
        dst: /usr/share/<package>/apt/<apt-repo-name>.sources
        packager: deb
      - src: .cli-kit-ci/apt/<apt-repo-name>.pref
        dst: /usr/share/<package>/apt/<apt-repo-name>.pref
        packager: deb
    overrides:
      deb:
        dependencies:
          - ca-certificates
        scripts:
          postinstall: .cli-kit-ci/apt/postinst
```

On GitLab, a job that builds deb packages itself, e.g. with nfpm, gets the
same files from the `go-apt-files` job: set `apt-files: true`, add
`needs: [go-apt-files]` to the job, and list them the same way in its nfpm
configuration. `go-apt-files` runs in the `.pre` stage of every pipeline and
keeps `<directory>/.cli-kit-ci/apt/` as its artifacts. Add `/.cli-kit-ci/` to
`.gitignore` for local runs.

## Configuration through variables

Inputs whose useful value belongs to an organization, not to the code, take
their default from a variable. An input always wins over its variable;
without both, the feature is off.

GitLab inputs cannot read variables when the component is included, so their
default is the reference itself (`apt-repo-url: $CLI_KIT_DEFAULT_APT_REPO_URL`):
GitLab expands it in the job, and an unset variable leaves it empty. `""`
turns the feature off whatever the variable says. The variables are named
`CLI_KIT_DEFAULT_*` because the jobs pass their inputs on as job variables
named `CLI_KIT_*`, and a project or group variable of the same name would
override any input.

GitHub workflows read their caller's variables: an empty input takes
`vars.<name>`, and `none` turns the APT repository off.

| Variable | Kind | Platform | Input it is the default of | Value |
|---|---|---|---|---|
| `CLI_KIT_DEFAULT_APT_REPO_URL` | variable | both | `apt-repo-url` | `https://` URL of the APT repository |
| `CLI_KIT_DEFAULT_APT_REPO_KEY` | variable | both | `apt-repo-key` | its signing key, `gpg --export <fingerprint> \| base64 -w0` |
| `CLI_KIT_DEFAULT_APT_REPO_NAME` | variable | both | `apt-repo-name` | the Origin of its Release, e.g. `example-tools` |
| `CLI_KIT_DEFAULT_APT_REPO_PROJECT` | variable | GitLab | `apt-repo-project` | path of the GitLab project that publishes the repository |
| `CLI_KIT_DEFAULT_HOMEBREW_TAP` | variable | GitLab | `homebrew-tap` | path of the GitLab project that holds the tap |
| `HOMEBREW_TAP_TOKEN` | masked variable | GitLab | (homebrew) | token with write access to the tap |
| `DOWNLOADER_TOKEN` | masked variable | GitLab | (homebrew) | deploy token with `read_package_registry` |
| `CLI_KIT_APT_TRIGGER_URL` | secret | GitHub | (go-release-apt) | where go-release-apt posts a stable release |
| `CLI_KIT_APT_TRIGGER_TOKEN` | secret | GitHub | (go-release-apt) | the token it sends |
| `CLI_KIT_APT_TRIGGER_REF` | variable | GitHub | `apt-trigger-ref` | ref of the triggered pipeline; default `main` |
| `GOPRIVATE_TOKEN` | secret | GitHub | (goprivate) | token that reads private modules on github.com |

None of the `CLI_KIT_DEFAULT_*` values is secret: they end up in every
package. Do not mask or protect them, so that branch and merge request
pipelines build the same packages as tag pipelines.

## Internal configuration (GitLab mirror)

The organization that runs the GitLab mirror of this repository keeps its
defaults out of the code. Set these once; projects then get the
organization's APT repository and Homebrew tap without any input, as with
the components' 1.x versions, whose defaults these replace.

On GitLab, as CI/CD variables of type *Variable*, not protected, not masked,
with *Expand variable reference* off, on the group that holds the consuming
projects (or on the instance, so that projects in other groups get them too;
a project-level variable overrides either):

| Variable | Set to |
|---|---|
| `CLI_KIT_DEFAULT_APT_REPO_URL` | the 1.x default of `apt-repo-url` |
| `CLI_KIT_DEFAULT_APT_REPO_KEY` | the 1.x default of `apt-repo-key` |
| `CLI_KIT_DEFAULT_APT_REPO_NAME` | the 1.x default of `apt-repo-name` |
| `CLI_KIT_DEFAULT_APT_REPO_PROJECT` | the 1.x default of `apt-repo-project` |
| `CLI_KIT_DEFAULT_HOMEBREW_TAP` | the 1.x default of `homebrew-tap` |
| `HOMEBREW_TAP_TOKEN`, `DOWNLOADER_TOKEN` | unchanged: masked and protected, where they are today |

On GitHub, on the organization (or, for repositories of a user, on each
repository), for the repositories that publish to the same APT repository:

| Name | Kind | Set to |
|---|---|---|
| `CLI_KIT_DEFAULT_APT_REPO_URL` | variable | as on GitLab |
| `CLI_KIT_DEFAULT_APT_REPO_KEY` | variable | as on GitLab |
| `CLI_KIT_DEFAULT_APT_REPO_NAME` | variable | as on GitLab |
| `CLI_KIT_APT_TRIGGER_URL` | secret | `https://<gitlab-host>/api/v4/projects/<id of the APT repository project>/trigger/pipeline` |
| `CLI_KIT_APT_TRIGGER_TOKEN` | secret | a pipeline trigger token of the APT repository project |
| `CLI_KIT_APT_TRIGGER_REF` | variable | the APT repository project's default branch, if it is not `main` |

Callers pass the secrets with `secrets: inherit`. A repository that is
public must not write these values into its workflow instead: they would be
as public as the repository.

The APT repository project has to accept `APT_SOURCE=github` (see
[Publishing deb packages](#publishing-deb-packages-to-an-apt-repository)),
with its own list of the GitHub repositories it publishes.
[MIGRATION.md](MIGRATION.md) has the steps.

## Inputs

The Go components share `directory` (the Go module, relative to the
repository root; default `.`) and `goprivate` (a `GOPRIVATE` pattern; on
GitLab the jobs then authenticate with `CI_JOB_TOKEN`, so add the project to
each private dependency's job token allowlist). Every GitLab component but
`go-pipeline` and `go-cli` takes `stage`; `go-release-apt` also takes `name`,
which has to be `go-release`'s.

| Input | Default | Component | Purpose |
|---|---|---|---|
| `go-version` | `1.27` | verify, security, release | `golang` image tag, and the Go the release builds with; the newest 1.27 patch unless pinned |
| `golangci-lint-version` | `v2.15.0` | verify, security | golangci-lint version |
| `modernize` | `true` | verify | Enable the modernize linter |
| `golangci-lint-args` | `""` | verify | Extra `golangci-lint run` arguments |
| `race` | `true` | verify | Race detector in tests |
| `test-packages` | `""` | verify | Debian (Ubuntu on GitHub) packages for the tests |
| `govulncheck-version` | `v1.9.0` | security | govulncheck version |
| `gosec` | `true` | security | Run gosec |
| `gosec-allow-failure` | `false` | security | gosec reports without failing |
| `gosec-tests` | `false` | security | gosec checks test files too |
| `disable-sast` | `false` | security (GitLab) | Skip GitLab SAST |
| `disable-secret-detection` | `false` | security (GitLab) | Skip secret detection |
| `goreleaser-version` | `v2.20.0` | release | GoReleaser version |
| `config` | `""` | release | GoReleaser configuration to use as it is |
| `name` | project name | release | Archive, package and formula name |
| `binary` | `name` | release | Binary name |
| `main` | `./cmd/<binary>`, the only `./cmd/*`, or `.` | release | Main package |
| `description` | project description | release | Package and formula description |
| `maintainer` | `<namespace> <noreply@host>` | release | deb/rpm maintainer, formula commit author |
| `completions` | `true` | release | Ship shell completions |
| `packages` | `true` | release | Build deb and rpm packages |
| `homebrew` | `false` | release (GitLab) | Publish a Homebrew formula |
| `homebrew-tap` | `$CLI_KIT_DEFAULT_HOMEBREW_TAP` | release (GitLab) | Tap project |
| `apt-repo-url` | `$CLI_KIT_DEFAULT_APT_REPO_URL` | release | APT repository the deb package registers; `""` (GitLab) or `none` registers none |
| `apt-repo-key` | `$CLI_KIT_DEFAULT_APT_REPO_KEY` | release | Its signing key, base64 of the binary key |
| `apt-repo-name` | `$CLI_KIT_DEFAULT_APT_REPO_NAME` | release | Its file names in `/etc/apt` and Release Origin |
| `apt-files` | `false` | release (GitLab) | Add `go-apt-files`, the APT files for jobs that build packages themselves |
| `apt-repo-project` | `$CLI_KIT_DEFAULT_APT_REPO_PROJECT` | release-apt (GitLab) | APT repository project the release triggers |
| `apt-trigger-ref` | `$CLI_KIT_APT_TRIGGER_REF`, else `main` | release (GitHub) | Ref of the pipeline go-release-apt triggers |
| `dry-run` | `false` | release, container | Snapshot or image in every pipeline, publish nothing |
| `require-default-branch` | `true` | release | Only release tags on the default branch |
| `go-toolchain` | `""` (newest patch of `go-version`) | release | `GOTOOLCHAIN` for the release build; overrides `go-version` |
| `needs` | `[]` (earlier stages) | release (GitLab) | Jobs the release waits for |
| `download-artifacts` | `""` | release (GitHub) | Workflow artifacts to download into the module directory |
| `before-script` | `[]` (GitHub: `""`) | release | Commands run before GoReleaser |
| `extra-files` | `""` | release | Globs of more files to publish |
| `latest` | `false` | release (GitLab) | Upload stable releases under `latest` too |
| `release-header` | `""` (`# <name> <tag>`) | release | Markdown above the release notes' changelog |
| `artifact-name` | `release` | release (GitHub) | Workflow artifact with the release files |
| `context` | `.` | container | Build context |
| `dockerfile` | `<context>/Dockerfile` | container | Dockerfile |
| `image` | `$CI_REGISTRY_IMAGE` (GitHub: `ghcr.io/<owner>/<repository>`) | container | Image repository, without a tag |
| `registry` | `ghcr.io` | container (GitHub) | Registry the job logs in to for pushing |
| `build-args` | `""` | container | Build arguments besides `VERSION`, one per line |
| `docker-version` | `27.5.1` | container (GitLab) | `docker` image tag of the CLI |
| `auto-cancel` | `interruptible` | pipeline (GitLab) | What a new commit cancels |

`go-cli` passes its inputs on to the parts; it accepts all of the above
except the golangci-lint, govulncheck, GoReleaser and Docker versions,
`race`, `config`, `gosec`, the SAST switches, `require-default-branch`,
`go-toolchain`, the container's `context`, `dockerfile`, `image` and
`build-args`, and `auto-cancel`. It names `needs` and `before-script`
`release-needs` and `release-before-script`, and adds `container` (default
`false`), which includes `go-container` for `<directory>/Dockerfile`. Include
the parts directly to set the others. GitHub has no `go-cli`: call the
workflows from one workflow of your own, as in the [quick start](#quick-start).

## Recommended project settings

- Protect the `v*` tags (GitLab: Settings → Repository → Protected tags;
  GitHub: a tag ruleset), so only maintainers can release.
- Require the pipeline or the checks to pass before merging.

## Development

This repository is developed on GitHub; the GitLab project is a pull mirror
of it and publishes each version to its CI/CD Catalog.

Both CI configurations run every component or workflow on
[`test/example`](test/example), a small cobra CLI built on cli-kit, with the
release as a snapshot and the image built but not pushed, then install the
example's deb package on Debian ([`test/apt-package.sh`](test/apt-package.sh)).

- [`test/release-script.sh`](test/release-script.sh) runs the release job's
  script on variants of the example (main package at the root, a module's
  own configuration, no main package, extra files, unset defaults, the
  GitHub flavor) and as a real release with publishing skipped, then the
  latest job's script against a stand-in curl; run it locally with
  `goreleaser`, `go`, `jq` and PyYAML installed.
- [`test/container-script.sh`](test/container-script.sh) runs the container
  job's script in sh and bash against a stand-in docker.
- [`test/github-sync.sh`](test/github-sync.sh) checks that the workflows run
  the components' scripts; after changing a script in `templates/`, run
  `test/github-sync.sh --write` to copy it into the workflows.

Pushing a tag like `2.1.0` (no `v`) publishes that version: the GitLab
mirror's pipeline releases it to the CI/CD Catalog, and GitHub callers can
pin it. Breaking input changes need a major version.
