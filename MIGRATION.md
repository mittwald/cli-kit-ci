# Migration: GitHub as the source, GitLab as a pull mirror

cli-kit-ci moves from a GitLab project to the public repository
`github.com/mittwald/cli-kit-ci`. The GitLab project stays where it is and
becomes a pull mirror, so existing component includes keep working. The
organization's defaults (APT repository, Homebrew tap), which the 1.x
components had in their inputs, move into CI/CD variables.

This document uses placeholders instead of internal values:

| Placeholder | Meaning |
|---|---|
| `<gitlab>` | the GitLab instance that hosts cli-kit-ci today |
| `<project>` | the path of the cli-kit-ci project on it (`<group>/cli-kit-ci`) |
| `<group>` | the group that holds `<project>` and its consumers |
| `<apt-project>` | the GitLab project that publishes the APT repository |
| `<last-1.x>` | the newest 1.x tag of `<project>` |

Roles: **maintainer** (of cli-kit-ci), **GitLab owner** (of `<group>`, or an
instance administrator), **GitHub owner** (of the `mittwald` organization),
**APT maintainer** (of `<apt-project>`), **consumers** (maintainers of the
projects that use cli-kit-ci).

## 1. Inventory (maintainer)

1. List the consumers: projects whose `.gitlab-ci.yml` includes
   `<project>/` (advanced search for `cli-kit-ci/go-` across the instance),
   with the version each one pins (`@1`, `@1.x.y`, `@~latest`, a SHA) and
   the group each one lives in.
2. Check that no group or project defines a variable named `CLI_KIT_*`
   (Settings → CI/CD → Variables on each group, or the API
   `GET /groups/:id/variables`). A variable named like a job variable of the
   components (`CLI_KIT_APT_REPO_URL`, ...) would override the inputs; that
   is why the new defaults are called `CLI_KIT_DEFAULT_*`.
3. Write down the 1.x defaults that become variables:

   ```bash
   git show <last-1.x>:templates/go-release.yml     | grep -A1 -E '^    (homebrew-tap|apt-repo-(url|key|name)):'
   git show <last-1.x>:templates/go-release-apt.yml | grep -A1 -E '^    apt-repo-project:'
   ```

## 2. Variables on GitLab (GitLab owner)

Before any consumer uses a 2.x version, create these CI/CD variables with the
values from step 1.3: type *Variable*, **not protected**, **not masked**,
*Expand variable reference* off.

| Variable | Value |
|---|---|
| `CLI_KIT_DEFAULT_APT_REPO_URL` | 1.x `apt-repo-url` |
| `CLI_KIT_DEFAULT_APT_REPO_KEY` | 1.x `apt-repo-key` (one line of base64) |
| `CLI_KIT_DEFAULT_APT_REPO_NAME` | 1.x `apt-repo-name` |
| `CLI_KIT_DEFAULT_APT_REPO_PROJECT` | 1.x `apt-repo-project` |
| `CLI_KIT_DEFAULT_HOMEBREW_TAP` | 1.x `homebrew-tap` |

Where: on `<group>`, if all consumers from step 1.1 live in it or its
subgroups; otherwise on the instance (Admin → Settings → CI/CD → Variables),
or on each consumer group. A consumer outside these gets no APT repository
and no tap by default, and `homebrew: true` fails with "homebrew needs
homebrew-tap".

`HOMEBREW_TAP_TOKEN` and `DOWNLOADER_TOKEN` stay as they are.

Check: run a pipeline in any project of the group with a job
`script: [echo "$CLI_KIT_DEFAULT_APT_REPO_NAME"]`; it prints the name.

## 3. Review and test on GitLab (maintainer)

1. Open a merge request of this branch in `<project>`. Its pipeline runs the
   self-test (`.gitlab-ci.yml`), which sets every APT and Homebrew input
   explicitly, so it passes with or without the variables.
2. Run `test/release-script.sh`, `test/container-script.sh` and
   `test/github-sync.sh` locally.
3. In one consumer, point the include at the merge request's commit
   (`@<sha>`) on a branch and compare with its last release:
   - `go-release` with `dry-run: true` as a project input on that branch, or
     the job artifact `dist/goreleaser.used.yaml` of a test tag: no
     difference to the same file of its last 1.x release.
   - The deb package of the dry run carries the same
     `/usr/share/<name>/apt/*` files:
     `dpkg-deb -c`, and `dpkg-deb --fsys-tarfile <deb> | tar -xO ./usr/share/<name>/apt/<name>.sources`
     shows the 1.x `URIs:`.
   - `go-release-apt` is in a tag pipeline with the `<apt-project>`
     trigger: simulate one with the CI Lint API,
     `POST /projects/:id/ci/lint` with `dry_run=true` and `ref=<a v-tag>`,
     and look for the `go-release-apt` job.

Do not merge the merge request into `<project>`; the GitHub repository is
created from it in the next step, and the mirror brings it back.

## 4. Create the GitHub repository (GitHub owner, maintainer)

The history of `<project>` contains the internal defaults, so the public
repository starts with a fresh history.

1. GitHub owner: create `mittwald/cli-kit-ci`, public, empty (no README,
   no license), default branch `main`.
2. Maintainer, in a clone of `<project>` with this branch checked out:

   ```bash
   git checkout --orphan public-main
   git commit -m "feat: cli-kit-ci for GitHub Actions and GitLab CI/CD"
   # Nothing internal in the tree:
   git grep -nE '<gitlab>|<apt-host>|<apt-project>|<the 1.x key, first 20 characters>' || echo clean
   git remote add github git@github.com:mittwald/cli-kit-ci.git
   git push github public-main:main
   ```

   Add a `LICENSE` first (cli-kit is MIT); a public repository without one
   is not usable by others.
3. GitHub owner, repository settings:
   - Actions → General: allow GitHub Actions; "Workflow permissions" read.
     Public repositories' reusable workflows can be called by any
     repository, nothing to share.
   - Rulesets: protect `main` (pull requests, the `CI` checks); protect the
     tags `*.*.*` and `v*` (only maintainers create or move them).
   - Code security: secret scanning, push protection, CodeQL default setup,
     Dependabot alerts and version updates for `github-actions`.
4. The first run of `.github/workflows/ci.yml` on `main` must pass.

## 5. Pull mirror on GitLab (GitLab owner, maintainer)

Pull mirroring needs GitLab Premium.

1. Test first, on a scratch copy: fork `<project>` to a personal namespace,
   add the pull mirror there as below, and check that
   - the 1.x tags are still there after the first update, with their
     catalog releases (GitLab may delete refs that the source does not have;
     if it does, see the note below),
   - `main` arrives and `master` is either kept or deleted as expected.
2. On `<project>`: Settings → Repository → Mirroring repositories:
   - URL `https://github.com/mittwald/cli-kit-ci.git`, direction *Pull*, no
     authentication (public);
   - *Overwrite diverged branches*: on (the fresh history diverges);
   - *Trigger pipelines for mirror updates*: on (the tag pipeline publishes
     to the CI/CD Catalog);
   - *Mirror only protected branches*: off.
3. Settings → Repository → Branch defaults: default branch `main`. Remove
   the protection of `master` and leave it (or delete it after step 7).
4. Settings → Repository → Protected tags: keep `*` (or `*.*.*`) protected,
   and allow the mirror user to create them.
5. The user who set up the mirror runs the mirrored pipelines: they need
   the Developer role or higher, so the tag pipeline can create the release.
6. Protect `main` with "Allowed to push: No one", so nobody changes the
   mirror instead of GitHub; check in the scratch copy that mirror updates
   still arrive.

Note: if the scratch test shows that the mirror deletes the 1.x tags,
consumers pinned to `@1`, `@1.x.y` or a 1.x SHA would break. Then do not
mirror into `<project>` until every consumer from step 1.1 pins a 2.x
version, which they can get from a merge request of this branch released as
`2.0.0` in `<project>` directly (and the same commit on GitHub).

## 6. First release (maintainer)

The defaults moved out of the inputs, which breaks consumers without the
variables: release this as `2.0.0`.

1. Tag `main` on GitHub: `git tag 2.0.0 && git push github 2.0.0`.
2. Within the mirror interval (or Settings → Repository → Mirroring →
   *Update now*), the tag arrives on GitLab, its pipeline passes and
   `catalog-release` publishes 2.0.0 to the CI/CD Catalog.
3. On GitHub, optionally create a release for the tag with the same notes.

## 7. Move the GitLab consumers (consumers)

Consumers on `@1` or `@1.x.y` keep the 1.x components, unaffected. To move:

1. Change the include to `@2` (or `@2.0.0`).
2. Remove inputs that only repeated the old defaults (optional).
3. In the merge request pipeline, `go-release` is not run; check instead on
   a branch with `dry-run: true` (go-cli input) that
   `dist/goreleaser.used.yaml` equals the last release's, as in step 3.3.
4. After the next stable tag, check that `go-release-apt` triggered
   `<apt-project>` and that `apt-get update && apt-cache policy <name>` on a
   host with the repository shows the new version.

Consumers on `@~latest` move with step 6; check one of them right after.

## 8. GitHub consumers and the APT repository (APT maintainer, consumers)

1. APT maintainer: extend the publish pipeline of `<apt-project>` for
   `APT_SOURCE=github` (see the README, "Publishing deb packages to an APT
   repository"):
   - accept only `APT_GITHUB_REPOSITORY` values from its own allowlist (a
     variable of `<apt-project>`, e.g. `APT_GITHUB_REPOSITORIES`);
   - download `$APT_RELEASE_URL/checksums.txt` and each file of `APT_DEBS`
     (names `<package>_<version>_linux_<arch>.deb` only), check them
     against the checksums, check the control fields against the names;
   - then add them like packages from GitLab.
2. APT maintainer: create a pipeline trigger token in `<apt-project>`
   (Settings → CI/CD → Pipeline trigger tokens), and make sure GitHub's
   runners can reach `https://<gitlab>/api/v4/projects/<id>/trigger/pipeline`.
   If they cannot, use polling instead (README) and skip the secrets.
3. GitHub owner (organization repositories) or each repository's owner
   (repositories of a user, such as the first consumers): set the variables
   `CLI_KIT_DEFAULT_APT_REPO_URL`, `CLI_KIT_DEFAULT_APT_REPO_KEY`,
   `CLI_KIT_DEFAULT_APT_REPO_NAME` (and `CLI_KIT_APT_TRIGGER_REF` if the
   branch is not `main`) and the secrets `CLI_KIT_APT_TRIGGER_URL`,
   `CLI_KIT_APT_TRIGGER_TOKEN`. For an organization, limit the secrets to
   the repositories that publish packages.
4. Consumers: replace the CI and release workflows with calls of the
   reusable workflows (README, quick start), with `secrets: inherit`; drop
   a `.goreleaser.yaml` that only did what the generated configuration does.
   Check:
   - on a branch, `dry-run: true` on the release job: the workflow artifact
     `release` has the deb packages, and `dpkg-deb -c` shows the APT files;
   - the first `v*` tag: a GitHub release with the packages, a green
     `go-release-apt`, and the version in the APT repository.

## Rollback

- GitLab consumers: pin back to `@<last-1.x>`.
- The mirror: disable it in Settings → Repository → Mirroring repositories;
  the project keeps everything it has mirrored.
- GitHub consumers: `go-release-apt` failing never fails a release; unset
  `CLI_KIT_APT_TRIGGER_URL` to stop it.

## After the migration

Delete this file in the first change after the migration is complete.
