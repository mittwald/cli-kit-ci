#!/usr/bin/env bash
# Runs the go-release job's script against small modules the way GitLab
# Runner runs it (errexit and pipefail), with a real tag but nothing
# published: a goreleaser wrapper adds --skip=publish,announce. Then runs the
# go-release-latest job's script on the result, with a curl that records the
# uploads.
#
# Needs bash, git, go, goreleaser, jq and python3 with PyYAML.
#
#   test/release-script.sh [case...]
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The jobs' scripts, each as one shell script: go-release's before_script
# and script, with the before-script input replaced by TEST_BEFORE_SCRIPT,
# and go-release-latest's script (its before_script only installs curl and
# jq).
python3 - "$repo/templates/go-release.yml" "$work" <<'EOF'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
header = "set -e\nif (set -o pipefail) 2>/dev/null; then set -o pipefail; fi\n"
job = docs[1]["go-release"]
with open(sys.argv[2] + "/job.sh", "w") as out:
    out.write(header)
    for step in job["before_script"] + job["script"]:
        if step == "$[[ inputs.before-script ]]":
            step = 'if [ -n "${TEST_BEFORE_SCRIPT:-}" ]; then eval "$TEST_BEFORE_SCRIPT"; fi'
        out.write(step + "\n")
with open(sys.argv[2] + "/apt-files.sh", "w") as out:
    out.write(header)
    for step in docs[1]["go-apt-files"]["script"]:
        out.write(step + "\n")
with open(sys.argv[2] + "/latest.sh", "w") as out:
    out.write(header)
    for step in docs[1]["go-release-latest"]["script"]:
        out.write(step + "\n")
EOF
if grep -q '\$\[\[' "$work/job.sh" "$work/latest.sh" "$work/apt-files.sh"; then
  echo "the job scripts use inputs directly; pass them as variables" >&2
  exit 1
fi

real="$(command -v goreleaser)"
mkdir -p "$work/bin"
cat >"$work/bin/goreleaser" <<EOF
#!/bin/sh
if [ "\$1" = release ]; then
  shift
  # The release environment, for cases that check what the job exported.
  env | grep -E '^(CLI_KIT_|GOTOOLCHAIN=)' >"$work/\$(basename "\$PWD").env" || true
  exec "$real" release --skip=publish,announce "\$@"
fi
exec "$real" "\$@"
EOF
chmod +x "$work/bin/goreleaser"

# curl records each call as one line, its arguments separated by "|".
cat >"$work/bin/curl" <<EOF
#!/bin/sh
line=""
for arg in "\$@"; do line="\$line|\$arg"; done
echo "\${line#|}" >>"$work/curl.log"
EOF
chmod +x "$work/bin/curl"

# fixture copies the example into a fresh repository with a version tag. It
# keeps no .gitignore, so files the release writes into the checkout show up
# as untracked, as they do in a project that ignores nothing.
fixture() {
  local dir="$work/$1"
  mkdir -p "$dir"
  cp -R "$repo/test/example/." "$dir/"
  rm -f "$dir/.gitignore"
  rm -rf "$dir/dist" "$dir/completions"
}

commit() {
  local dir="$1"
  git -C "$dir" init -q -b main
  git -C "$dir" -c user.name=test -c user.email=test@example.com add -A
  git -C "$dir" -c user.name=test -c user.email=test@example.com commit -q -m "feat: first"
  git -C "$dir" tag v1.0.0
  # GoReleaser reads the project from the remote URL; fetches go to a local
  # bare copy instead.
  git clone -q --bare "$dir" "$dir.git"
  git -C "$dir" remote add origin https://gitlab.example.com/group/fixture.git
  git -C "$dir" config url."$dir.git".insteadOf https://gitlab.example.com/group/fixture.git
}

# release runs the job in dir with the given variables on top of defaults.
release() {
  local dir="$1"
  shift
  (
    cd "$dir"
    env -i PATH="$work/bin:$PATH" HOME="$HOME" \
      GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOTOOLCHAIN=local \
      GOFLAGS="${GOFLAGS:-}" GOPROXY="$(go env GOPROXY)" \
      CI_PROJECT_NAME=fixture CI_PROJECT_DESCRIPTION="A fixture" CI_PROJECT_NAMESPACE=group \
      CI_PROJECT_ID=1 CI_PROJECT_URL=https://gitlab.example.com/group/fixture \
      CI_SERVER_HOST=gitlab.example.com CI_SERVER_URL=https://gitlab.example.com \
      CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_DEFAULT_BRANCH=main \
      CI_COMMIT_TAG=v1.0.0 CI_COMMIT_SHA="$(git rev-parse HEAD)" CI_JOB_TOKEN=dummy GITLAB_TOKEN=dummy \
      GOPRIVATE="" GONOSUMDB="" CLI_KIT_DIR=. CLI_KIT_CONFIG="" CLI_KIT_NAME=fixture CLI_KIT_BINARY="" \
      CLI_KIT_MAIN="" CLI_KIT_DESCRIPTION="" CLI_KIT_MAINTAINER="" CLI_KIT_COMPLETIONS=true \
      CLI_KIT_PACKAGES=true CLI_KIT_HOMEBREW=false CLI_KIT_HOMEBREW_TAP=group/homebrew-tap \
      CLI_KIT_APT_REPO_URL="" CLI_KIT_APT_REPO_KEY="" CLI_KIT_APT_REPO_NAME=example-tools \
      CLI_KIT_DRY_RUN=false CLI_KIT_REQUIRE_DEFAULT_BRANCH=true CLI_KIT_GO_VERSION=1.27 \
      CLI_KIT_GO_TOOLCHAIN=local \
      CLI_KIT_EXTRA_FILES="" CLI_KIT_RELEASE_HEADER="" \
      "$@" "${JOB_SHELL:-bash}" "$work/job.sh"
  )
}

# latest runs go-release-latest in dir, after release.
latest() {
  local dir="$1"
  shift
  (
    cd "$dir"
    env -i PATH="$work/bin:$PATH" HOME="$HOME" \
      CI_API_V4_URL=https://gitlab.example.com/api/v4 CI_PROJECT_ID=1 CI_JOB_TOKEN=dummy \
      CI_COMMIT_TAG=v1.0.0 CLI_KIT_DIR=. CLI_KIT_DRY_RUN=false CLI_KIT_LATEST=true \
      "$@" "${JOB_SHELL:-bash}" "$work/latest.sh"
  )
}

expect() {
  local file
  for file in "$@"; do
    if [ ! -e "$file" ]; then
      echo "missing $file" >&2
      return 1
    fi
  done
}

# The main package in ./cmd/<binary>, with completions and Homebrew. The
# completion hooks write into the checkout, which must not stop the release.
case_cmd() {
  local dir="$work/cmd"
  fixture cmd
  mv "$dir/cmd/example" "$dir/cmd/fixture"
  commit "$dir"
  release "$dir" CLI_KIT_HOMEBREW=true HOMEBREW_TAP_TOKEN=dummy DOWNLOADER_TOKEN=dummy
  expect "$dir/dist/fixture-1.0.0-linux-amd64.tar.gz" "$dir/dist/checksums.txt" \
    "$dir/dist/goreleaser.used.yaml" "$dir/dist/homebrew/fixture.rb"
  grep -q 'main: ./cmd/fixture' "$dir/dist/goreleaser.used.yaml"
  grep -qx "    # {{ .ProjectName }} {{ .Tag }}" "$dir/dist/goreleaser.used.yaml"
  # The default maintainer authors the formula commits.
  grep -q 'CLI_KIT_COMMIT_AUTHOR_NAME' "$dir/dist/goreleaser.used.yaml"
  grep -qx 'CLI_KIT_COMMIT_AUTHOR_NAME=group' "$work/cmd.env"
  grep -qx 'CLI_KIT_COMMIT_AUTHOR_EMAIL=noreply@gitlab.example.com' "$work/cmd.env"
}

# A custom release header: GoReleaser templates work, lines stay in the
# header, and a line that looks like configuration adds none.
case_header() {
  local dir="$work/header"
  fixture header
  commit "$dir"
  JOB_SHELL=sh release "$dir" CLI_KIT_RELEASE_HEADER=$'# Fixture CLI {{ .Tag }}\n\nrelease:\n  draft: true'
  python3 - "$dir/dist/goreleaser.used.yaml" <<'PY'
import sys, yaml
release = yaml.safe_load(open(sys.argv[1]))["release"]
want = "# Fixture CLI {{ .Tag }}\n\nrelease:\n  draft: true\n"
assert release == {"header": want}, release
PY
}

# Homebrew needs a maintainer in the "Name <email>" form for the commit author.
case_bad_maintainer() {
  local dir="$work/badmaint"
  fixture badmaint
  commit "$dir"
  local out
  if out="$(release "$dir" CLI_KIT_HOMEBREW=true CLI_KIT_MAINTAINER=nobody \
    HOMEBREW_TAP_TOKEN=dummy DOWNLOADER_TOKEN=dummy 2>&1)"; then
    echo "release with an invalid maintainer succeeded" >&2
    return 1
  fi
  if ! grep -q "invalid maintainer: 'nobody'" <<<"$out"; then
    printf 'unexpected failure:\n%s\n' "$out" >&2
    return 1
  fi
}

# The main package at the module root, without a cmd directory.
case_root() {
  local dir="$work/root"
  fixture root
  mv "$dir/cmd/example/"*.go "$dir/"
  rm -r "$dir/cmd"
  commit "$dir"
  release "$dir" CLI_KIT_COMPLETIONS=false CLI_KIT_PACKAGES=false
  expect "$dir/dist/fixture-1.0.0-linux-amd64.tar.gz" "$dir/dist/goreleaser.used.yaml"
  grep -q 'main: \.$' "$dir/dist/goreleaser.used.yaml"
}

# A module's own configuration is used as it is: no changelog, another
# output directory, and no generated configuration copied anywhere.
case_custom() {
  local dir="$work/custom"
  fixture custom
  cat >"$dir/.goreleaser.yaml" <<'EOF'
version: 2
project_name: fixture
dist: out
builds:
  - main: ./cmd/example
    binary: fixture
    env:
      - CGO_ENABLED=0
    targets:
      - linux_amd64_v1
changelog:
  disable: true
gitlab_urls:
  api: https://gitlab.example.com/api/v4/
  download: https://gitlab.example.com
EOF
  commit "$dir"
  release "$dir"
  expect "$dir/out/fixture_1.0.0_checksums.txt" "$dir/out/fixture_1.0.0_linux_amd64.tar.gz"
  # The artifacts and latest take the release files from dist/; the
  # generated configuration is not among them.
  expect "$dir/dist/fixture_1.0.0_checksums.txt" "$dir/dist/fixture_1.0.0_linux_amd64.tar.gz" "$dir/dist/metadata.json"
  if [ -e "$dir/dist/goreleaser.used.yaml" ]; then
    echo "a module's own configuration got goreleaser.used.yaml written" >&2
    return 1
  fi
  rm -f "$work/curl.log"
  latest "$dir"
  local url=https://gitlab.example.com/api/v4/projects/1/packages/generic/fixture/latest
  grep -q "|--upload-file|fixture_1.0.0_linux_amd64.tar.gz|$url/fixture_linux_amd64.tar.gz\$" "$work/curl.log"
  grep -q "|--upload-file|fixture_1.0.0_checksums.txt|$url/fixture_checksums.txt\$" "$work/curl.log"
}

# A dry run builds a snapshot in any pipeline, without a tag, and latest
# only lists what it would upload, the snapshot version taken out too.
case_dry_run() {
  local dir="$work/dry"
  fixture dry
  commit "$dir"
  mkdir -p "$dir/dist-extra"
  echo "from another job" >"$dir/dist-extra/extra.txt"
  release "$dir" CLI_KIT_DRY_RUN=true CI_COMMIT_TAG="" CLI_KIT_COMPLETIONS=false CLI_KIT_PACKAGES=false \
    CLI_KIT_EXTRA_FILES=dist-extra/extra.txt
  expect "$dir/dist/goreleaser.used.yaml" "$dir/dist/checksums.txt" "$dir/dist/extra-files/extra.txt"
  local out url=https://gitlab.example.com/api/v4/projects/1/packages/generic/fixture/latest
  rm -f "$work/curl.log"
  out="$(latest "$dir" CLI_KIT_DRY_RUN=true CI_COMMIT_TAG="")"
  printf '%s\n' "$out"
  if [ -e "$work/curl.log" ]; then
    echo "a dry run uploaded something" >&2
    return 1
  fi
  grep -q "^Dry run: would upload fixture-.*-linux-amd64.tar.gz to $url/fixture-linux-amd64.tar.gz\$" <<<"$out"
  grep -q "^Dry run: would upload extra-files/extra.txt to $url/extra.txt\$" <<<"$out"
}

# Extra files: one another job built, one before-script packages. Both are
# untracked in a checkout that ignores nothing, yet the release goes ahead;
# the generated configuration attaches and checksums them, dist/extra-files
# keeps them, and latest uploads them with everything else, the version taken
# out of every name. Runs in sh, with the toolchain from go-toolchain.
case_extra() {
  local dir="$work/extra"
  fixture extra
  commit "$dir"
  mkdir -p "$dir/dist-extra"
  echo "from another job" >"$dir/dist-extra/fixture-1.0.0-linux-amd64-extra.txt"
  JOB_SHELL="sh" release "$dir" GOTOOLCHAIN=auto CLI_KIT_GO_TOOLCHAIN=local CLI_KIT_EXTRA_FILES="./dist-extra/*" \
    TEST_BEFORE_SCRIPT='tar -czf dist-extra/fixture-1.0.0-linux-amd64-webview.tar.gz README.md'
  grep -qx 'GOTOOLCHAIN=local' "$work/extra.env"
  expect "$dir/dist/extra-files/fixture-1.0.0-linux-amd64-extra.txt" \
    "$dir/dist/extra-files/fixture-1.0.0-linux-amd64-webview.tar.gz"
  grep -q ' fixture-1.0.0-linux-amd64-extra.txt$' "$dir/dist/checksums.txt"
  grep -q ' fixture-1.0.0-linux-amd64-webview.tar.gz$' "$dir/dist/checksums.txt"
  python3 - "$dir/dist/goreleaser.used.yaml" <<'EOF'
import sys, yaml
config = yaml.safe_load(open(sys.argv[1]))
want = [{"glob": "./dist-extra/*"}]
assert config["checksum"]["extra_files"] == want, config["checksum"]
assert config["release"]["extra_files"] == want, config["release"]
EOF

  rm -f "$work/curl.log"
  JOB_SHELL="sh" latest "$dir"
  local url=https://gitlab.example.com/api/v4/projects/1/packages/generic/fixture/latest
  local uploads
  uploads="$(sed -n 's/.*|--upload-file|\([^|]*\)|\([^|]*\)$/\1 \2/p' "$work/curl.log")"
  printf '%s\n' "$uploads"
  for want in \
    "fixture-1.0.0-linux-amd64.tar.gz $url/fixture-linux-amd64.tar.gz" \
    "fixture-1.0.0-linux-armv7.tar.gz $url/fixture-linux-armv7.tar.gz" \
    "fixture-1.0.0-windows-amd64.zip $url/fixture-windows-amd64.zip" \
    "fixture_1.0.0_linux_amd64.deb $url/fixture_linux_amd64.deb" \
    "fixture_1.0.0_linux_amd64.rpm $url/fixture_linux_amd64.rpm" \
    "checksums.txt $url/checksums.txt" \
    "extra-files/fixture-1.0.0-linux-amd64-extra.txt $url/fixture-linux-amd64-extra.txt" \
    "extra-files/fixture-1.0.0-linux-amd64-webview.tar.gz $url/fixture-linux-amd64-webview.tar.gz"; do
    if ! grep -qxF "$want" <<<"$uploads"; then
      echo "missing upload: $want" >&2
      return 1
    fi
  done
  if grep -q '1\.0\.0' <<<"$(cut -d' ' -f2 <<<"$uploads")"; then
    echo "a latest file name still has the version" >&2
    return 1
  fi
  local files
  files="$(cd "$dir/dist" && ls -1 ./*.tar.gz ./*.zip ./*.deb ./*.rpm checksums.txt extra-files/* | wc -l)"
  if [ "$(wc -l <"$work/curl.log")" -ne "$files" ]; then
    echo "$(wc -l <"$work/curl.log") uploads for $files files" >&2
    return 1
  fi
  grep -q '^--fail-with-body|--silent|--show-error|--header|JOB-TOKEN: dummy|--upload-file|' "$work/curl.log"

  # Once a newer stable release exists, retrying this one's latest job
  # leaves the files alone.
  git -C "$dir" tag v1.1.0
  git -C "$dir" push -q origin v1.1.0
  rm -f "$work/curl.log"
  local out
  out="$(JOB_SHELL="sh" latest "$dir")"
  if [ -e "$work/curl.log" ]; then
    echo "an older release replaced latest" >&2
    return 1
  fi
  grep -qxF "1.0.0 is not the newest stable release (1.1.0); latest stays as it is." <<<"$out"
}

# Without go-toolchain the release builds with the newest patch release of
# go-version that the module proxy lists, for the runner's platform; a stand-in
# go answers the listing, with the running Go as the newest 1.27 patch, so no
# toolchain is downloaded. A version without a release stops the job.
case_toolchain() {
  local dir="$work/toolchain"
  fixture toolchain
  commit "$dir"
  local real local_version platform fake="$work/fakego"
  real="$(command -v go)"
  local_version="$(go env GOVERSION)"
  local_version="${local_version#go}"
  platform="$(go env GOHOSTOS)-$(go env GOHOSTARCH)"
  mkdir -p "$fake"
  {
    echo '#!/bin/sh'
    echo 'if [ "$*" = "list -m -versions golang.org/toolchain" ]; then'
    echo '  echo "golang.org/toolchain $FAKE_TOOLCHAINS"'
    echo '  exit 0'
    echo 'fi'
    echo "exec '$real' \"\$@\""
  } >"$fake/go"
  chmod +x "$fake/go"
  local older="v0.0.1-go1.26.9.$platform v0.0.1-go1.27.0.$platform v0.0.1-go$local_version.$platform"
  older="$older v0.0.1-go1.27.99.other-arch v0.0.1-go1.28rc1.$platform"
  # go-version as the verify jobs' golang image tag: a minor version, an exact
  # release with a variant suffix, and a tag without a version, which takes
  # the newest release.
  for version in 1.27 1.27-bookworm "$local_version-alpine3.22" latest; do
    local toolchains="$older"
    if [ "$version" = 1.27 ]; then
      toolchains="$older v0.0.1-go1.28.1.$platform" # a newer minor version is no 1.27
    fi
    rm -f "$work/toolchain.env"
    release "$dir" PATH="$fake:$work/bin:$PATH" FAKE_TOOLCHAINS="$toolchains" CLI_KIT_GO_TOOLCHAIN="" \
      CLI_KIT_GO_VERSION="$version" CLI_KIT_DRY_RUN=true CI_COMMIT_TAG="" CLI_KIT_COMPLETIONS=false CLI_KIT_PACKAGES=false
    if ! grep -qx "GOTOOLCHAIN=go$local_version" "$work/toolchain.env"; then
      echo "go-version $version did not build with go$local_version" >&2
      return 1
    fi
  done

  local out
  if out="$(release "$dir" PATH="$fake:$work/bin:$PATH" FAKE_TOOLCHAINS="$older" CLI_KIT_GO_TOOLCHAIN="" CLI_KIT_GO_VERSION=1.29 \
    CLI_KIT_DRY_RUN=true CI_COMMIT_TAG="" 2>&1)"; then
    echo "release with a Go version that has no release succeeded" >&2
    return 1
  fi
  grep -q "no Go release 1.29 found on the module proxy; set go-toolchain" <<<"$out"
}

# Extra files that match nothing, or globs that are more than paths and
# wildcards, stop the release before GoReleaser runs.
case_bad_extra() {
  local dir="$work/badextra"
  fixture badextra
  commit "$dir"
  local out
  if out="$(release "$dir" CLI_KIT_EXTRA_FILES="dist-extra/*" 2>&1)"; then
    echo "release with a missing extra file succeeded" >&2
    return 1
  fi
  grep -q 'extra-files: no file matches dist-extra/\*' <<<"$out"
  if out="$(release "$dir" CLI_KIT_EXTRA_FILES='dist-extra/"x"' 2>&1)"; then
    echo "release with an invalid extra-files glob succeeded" >&2
    return 1
  fi
  grep -q "invalid extra-files glob: 'dist-extra/\"x\"'" <<<"$out"
  if [ -e "$work/badextra.env" ]; then
    echo "GoReleaser ran" >&2
    return 1
  fi
}

# Neither ./cmd nor the root holds a main package: a clear error.
case_no_main() {
  local dir="$work/nomain"
  fixture nomain
  mkdir -p "$dir/internal"
  mv "$dir/cmd/example" "$dir/internal/example"
  rm -r "$dir/cmd"
  commit "$dir"
  local out
  if out="$(release "$dir" 2>&1)"; then
    echo "release without a main package succeeded" >&2
    return 1
  fi
  if ! grep -q 'no Go files in \.: set the main input' <<<"$out"; then
    printf 'unexpected failure:\n%s\n' "$out" >&2
    return 1
  fi
}

# A throwaway key that signs nothing: base64 of a binary public key.
test_key='mDMEawBlLRYJKwYBBAHaRw8BAQdAswu0WBRi0wYNYDv1mXODe/OP+SUMng2kHvQPEd+J8bm0N2NsaS1raXQtY2kgdGVzdCBrZXkgKG5vdCBmb3IgdXNlKSA8bm9yZXBseUBleGFtcGxlLmNvbT6IkAQTFgoAOBYhBHF7tS3rX+BSCQo+rPCvxb5Xp83lBQJrAGUtAhsDBQsJCAcCBhUKCQgLAgQWAgMBAh4BAheAAAoJEPCvxb5Xp83lRDcA/1HduL5HZZ9c5ZIbyggXt0zGkwPXCpCVga5nwuTcBqbaAP4+jFAQRs7Hgt6P/UDOsd5QLZKW1j9vRsjRXjYRb5z7Bg=='

# The deb package registers the APT repository: it carries the key, the
# sources and the pin below /usr/share, and a postinst that copies them to
# /etc/apt. The rpm carries none of it.
case_apt() {
  local dir="$work/apt"
  fixture apt
  commit "$dir"
  release "$dir" CLI_KIT_APT_REPO_URL=https://apt.example.com/debian/ CLI_KIT_APT_REPO_KEY="$test_key"
  python3 - "$dir/dist/goreleaser.used.yaml" <<'PY'
import sys, yaml
nfpm = yaml.safe_load(open(sys.argv[1]))["nfpms"][0]
apt = [c for c in nfpm["contents"] if c["dst"].startswith("/usr/share/fixture/apt/")]
assert sorted(c["dst"] for c in apt) == [
    "/usr/share/fixture/apt/example-tools.gpg",
    "/usr/share/fixture/apt/example-tools.pref",
    "/usr/share/fixture/apt/example-tools.sources",
], apt
assert all(c["packager"] == "deb" for c in apt), apt
assert len(nfpm["contents"]) == 6, nfpm["contents"]  # and the three completions
assert nfpm["overrides"]["deb"]["scripts"]["postinstall"] == ".cli-kit-ci/apt/postinst", nfpm
assert nfpm["overrides"]["deb"]["dependencies"] == ["ca-certificates"], nfpm
assert "scripts" not in nfpm, nfpm
PY
  local deb="$dir/dist/fixture_1.0.0_linux_amd64.deb" files
  if command -v dpkg-deb >/dev/null; then
    files="$(dpkg-deb -c "$deb")"
    grep -q ' ./usr/share/fixture/apt/example-tools.sources$' <<<"$files"
    grep -q ' ./usr/share/fixture/apt/example-tools.gpg$' <<<"$files"
    dpkg-deb -I "$deb" postinst >"$work/postinst"
    grep -qx 'sources=/etc/apt/sources.list.d/example-tools.sources' "$work/postinst"
    grep -qx 'from="/usr/share/$package/apt"' "$work/postinst"
    sh -n "$work/postinst"
    dpkg-deb --fsys-tarfile "$deb" | tar -xO ./usr/share/fixture/apt/example-tools.sources >"$work/sources"
    grep -qx 'URIs: https://apt.example.com/debian/' "$work/sources"
    grep -qx 'Signed-By: /etc/apt/keyrings/example-tools.gpg' "$work/sources"
    # The postinst fills in the package that installs the file.
    grep -q '^# Written by the @PACKAGE@ package;' "$work/sources"
    dpkg-deb --fsys-tarfile "$deb" | tar -xO ./usr/share/fixture/apt/example-tools.pref | grep -qx 'Pin: release o=example-tools'
    dpkg-deb --fsys-tarfile "$deb" | tar -xO ./usr/share/fixture/apt/example-tools.gpg | cmp - <(base64 -d <<<"$test_key")
  else
    echo "no dpkg-deb: the package itself is not checked"
  fi

  # Without a URL nothing is registered, and the key is not needed.
  local plain="$work/aptoff"
  fixture aptoff
  commit "$plain"
  release "$plain" CLI_KIT_APT_REPO_KEY=""
  if grep -q '/apt/\|postinstall' "$plain/dist/goreleaser.used.yaml"; then
    echo "a release without apt-repo-url registers a repository" >&2
    return 1
  fi
}

# A module's own configuration packages the APT files from .cli-kit-ci/apt/.
# They are untracked in a checkout that ignores nothing, yet the release goes
# ahead.
case_custom_apt() {
  local dir="$work/customapt"
  fixture customapt
  cat >"$dir/.goreleaser.yaml" <<'EOF'
version: 2
project_name: fixture
builds:
  - main: ./cmd/example
    binary: fixture
    env:
      - CGO_ENABLED=0
    targets:
      - linux_amd64_v1
nfpms:
  - package_name: fixture-own
    file_name_template: "{{ .PackageName }}_{{ .Version }}_{{ .Os }}_{{ .Arch }}"
    formats:
      - deb
    maintainer: test <test@example.com>
    contents:
      - src: .cli-kit-ci/apt/example-tools.gpg
        dst: /usr/share/fixture-own/apt/example-tools.gpg
        packager: deb
      - src: .cli-kit-ci/apt/example-tools.sources
        dst: /usr/share/fixture-own/apt/example-tools.sources
        packager: deb
      - src: .cli-kit-ci/apt/example-tools.pref
        dst: /usr/share/fixture-own/apt/example-tools.pref
        packager: deb
    overrides:
      deb:
        dependencies:
          - ca-certificates
        scripts:
          postinstall: .cli-kit-ci/apt/postinst
changelog:
  disable: true
gitlab_urls:
  api: https://gitlab.example.com/api/v4/
  download: https://gitlab.example.com
EOF
  commit "$dir"
  release "$dir" CLI_KIT_APT_REPO_URL=https://apt.example.com/debian/ CLI_KIT_APT_REPO_KEY="$test_key"
  local deb="$dir/dist/fixture-own_1.0.0_linux_amd64.deb"
  expect "$deb" "$dir/.cli-kit-ci/apt/postinst"
  if command -v dpkg-deb >/dev/null; then
    dpkg-deb -c "$deb" | grep -q ' ./usr/share/fixture-own/apt/example-tools.sources$'
    dpkg-deb -I "$deb" postinst | grep -qx 'keyring=/etc/apt/keyrings/example-tools.gpg'
  fi
  git -C "$dir" status --porcelain --ignored | grep -q '^!! \.cli-kit-ci/$'
}

# go-apt-files writes the files go-release would, into the module directory,
# and fails when there is nothing to register.
case_apt_files() {
  local dir="$work/aptfiles"
  mkdir -p "$dir/mod"
  local vars=(CLI_KIT_DIR=mod CLI_KIT_PACKAGES=true CLI_KIT_APT_REPO_NAME=example-tools
    CLI_KIT_APT_REPO_URL=https://apt.example.com/debian/ CLI_KIT_APT_REPO_KEY="$test_key")
  (cd "$dir" && env -i PATH="$PATH" "${vars[@]}" sh "$work/apt-files.sh")
  local file
  for file in example-tools.gpg example-tools.sources example-tools.pref postinst; do
    expect "$dir/mod/.cli-kit-ci/apt/$file"
  done
  sh -n "$dir/mod/.cli-kit-ci/apt/postinst"
  grep -qx 'URIs: https://apt.example.com/debian/' "$dir/mod/.cli-kit-ci/apt/example-tools.sources"
  local out
  if out="$(cd "$dir" && env -i PATH="$PATH" "${vars[@]}" CLI_KIT_APT_REPO_URL="" sh "$work/apt-files.sh" 2>&1)"; then
    echo "go-apt-files without apt-repo-url succeeded" >&2
    return 1
  fi
  grep -q 'apt-files needs packages and apt-repo-url' <<<"$out"
  if [ -e "$dir/mod/.cli-kit-ci/apt" ]; then
    echo "go-apt-files without apt-repo-url left files" >&2
    return 1
  fi
}

# Refused before GoReleaser runs: a URL that is no https URL, a missing or
# broken key, a name that is no file name.
case_bad_apt() {
  local dir="$work/badapt"
  fixture badapt
  commit "$dir"
  local out want url key name
  while IFS=' ' read -r want url key name; do
    rm -f "$work/badapt.env"
    [ "$key" = - ] && key=""
    if out="$(release "$dir" CLI_KIT_APT_REPO_URL="$url" CLI_KIT_APT_REPO_KEY="$key" \
      CLI_KIT_APT_REPO_NAME="${name:-example-tools}" 2>&1)"; then
      echo "release with $url, $key, $name succeeded" >&2
      return 1
    fi
    if ! grep -qF "${want//_/ }" <<<"$out"; then
      printf 'expected "%s" for %s:\n%s\n' "${want//_/ }" "$url" "$out" >&2
      return 1
    fi
    if [ -e "$work/badapt.env" ]; then
      echo "GoReleaser ran for $url, $key, $name" >&2
      return 1
    fi
  done <<END
invalid_apt-repo-url http://apt.example.com/ $test_key
invalid_apt-repo-url https://apt.example.com/a|b $test_key
invalid_apt-repo-url https://apt.example.com/"x" $test_key
apt-repo-url_needs_apt-repo-key https://apt.example.com/ -
invalid_apt-repo-key https://apt.example.com/ bm8ga2V5
invalid_apt-repo-key https://apt.example.com/ @@@
invalid_apt-repo-name https://apt.example.com/ $test_key Bad|Name
END
}

# Inputs left at their defaults reach the job as references to the CI/CD
# variables CLI_KIT_DEFAULT_*. A variable that is not set leaves them empty,
# or, should a runner not expand it, as the reference itself: either way the
# feature is off, and the release goes ahead. "none" turns the APT
# repository off whatever the variables say.
case_defaults() {
  local dir="$work/defaults"
  fixture defaults
  commit "$dir"
  local refs=(CLI_KIT_APT_REPO_URL='$CLI_KIT_DEFAULT_APT_REPO_URL' CLI_KIT_APT_REPO_KEY='$CLI_KIT_DEFAULT_APT_REPO_KEY'
    CLI_KIT_APT_REPO_NAME='$CLI_KIT_DEFAULT_APT_REPO_NAME' CLI_KIT_HOMEBREW_TAP='$CLI_KIT_DEFAULT_HOMEBREW_TAP')
  release "$dir" "${refs[@]}" CLI_KIT_DRY_RUN=true CI_COMMIT_TAG=""
  if grep -q '/apt/\|postinstall\|brews:' "$dir/dist/goreleaser.used.yaml"; then
    echo "unset defaults registered a repository or a tap" >&2
    return 1
  fi
  release "$dir" CLI_KIT_APT_REPO_URL=none CLI_KIT_APT_REPO_KEY="$test_key" CLI_KIT_DRY_RUN=true CI_COMMIT_TAG=""
  if grep -q '/apt/\|postinstall' "$dir/dist/goreleaser.used.yaml"; then
    echo "apt-repo-url none registered a repository" >&2
    return 1
  fi
  local out
  if out="$(release "$dir" "${refs[@]}" CLI_KIT_HOMEBREW=true HOMEBREW_TAP_TOKEN=dummy DOWNLOADER_TOKEN=dummy 2>&1)"; then
    echo "homebrew without a tap succeeded" >&2
    return 1
  fi
  grep -q 'homebrew needs homebrew-tap, or the CI/CD variable CLI_KIT_DEFAULT_HOMEBREW_TAP' <<<"$out"
  if out="$(release "$dir" CLI_KIT_APT_REPO_URL=https://apt.example.com/ CLI_KIT_APT_REPO_KEY="$test_key" \
    CLI_KIT_APT_REPO_NAME='$CLI_KIT_DEFAULT_APT_REPO_NAME' 2>&1)"; then
    echo "apt-repo-url without apt-repo-name succeeded" >&2
    return 1
  fi
  grep -q 'apt-repo-url needs apt-repo-name' <<<"$out"
}

# The GitHub Actions workflow runs the same script with CLI_KIT_FORGE=github:
# no GitLab URLs in the configuration, the APT files as on GitLab, and no
# Homebrew yet.
case_github() {
  local dir="$work/github"
  fixture github
  commit "$dir"
  release "$dir" CLI_KIT_FORGE=github GITLAB_TOKEN="" GITHUB_TOKEN=dummy CLI_KIT_DRY_RUN=true CI_COMMIT_TAG="" \
    CLI_KIT_APT_REPO_URL=https://apt.example.com/debian/ CLI_KIT_APT_REPO_KEY="$test_key"
  python3 - "$dir/dist/goreleaser.used.yaml" <<'PY'
import sys, yaml
config = yaml.safe_load(open(sys.argv[1]))
assert "gitlab_urls" not in config, config
assert "brews" not in config, config
nfpm = config["nfpms"][0]
assert nfpm["overrides"]["deb"]["scripts"]["postinstall"] == ".cli-kit-ci/apt/postinst", nfpm
PY
  ls "$dir"/dist/fixture_*_linux_amd64.deb >/dev/null
  local out
  if out="$(release "$dir" CLI_KIT_FORGE=github GITLAB_TOKEN="" GITHUB_TOKEN=dummy CLI_KIT_HOMEBREW=true \
    CLI_KIT_HOMEBREW_TAP=group/tap HOMEBREW_TAP_TOKEN=dummy DOWNLOADER_TOKEN=dummy 2>&1)"; then
    echo "homebrew on github succeeded" >&2
    return 1
  fi
  grep -q 'homebrew is not supported on github yet' <<<"$out"
}

cases=("$@")
if [ ${#cases[@]} -eq 0 ]; then
  cases=(cmd root custom dry_run toolchain no_main bad_maintainer header extra bad_extra apt custom_apt apt_files bad_apt
    defaults github)
fi
failed=0
for name in "${cases[@]}"; do
  log="$work/$name.log"
  # Not as an if condition: that would turn errexit off inside the case.
  set +e
  (
    set -e
    "case_$name"
  ) >"$log" 2>&1
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    tail -n 40 "$log" | sed 's/^/     /'
    failed=1
  fi
done
exit "$failed"
