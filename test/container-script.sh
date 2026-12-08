#!/usr/bin/env bash
# Runs the container-image job's script the way GitLab Runner runs it
# (errexit, and pipefail where the shell has it), in sh and in bash, against
# a stand-in docker that records its calls instead of building anything.
#
# Needs bash and python3 with PyYAML.
#
#   test/container-script.sh [case...]
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The job's script, as one shell script.
python3 - "$repo/templates/go-container.yml" >"$work/job.sh" <<'EOF'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
job = docs[1]["container-image"]
print("set -e")
print("if (set -o pipefail) 2>/dev/null; then set -o pipefail; fi")
for step in job.get("before_script", []) + job["script"]:
    print(step)
EOF
if grep -q '\$\[\[' "$work/job.sh"; then
  echo "the job script uses inputs directly; pass them as variables" >&2
  exit 1
fi

# docker records each call as one line, its arguments separated by "|".
mkdir -p "$work/bin"
cat >"$work/bin/docker" <<EOF
#!/bin/sh
log="$work/docker.log"
line=""
for arg in "\$@"; do line="\$line|\$arg"; done
echo "\${line#|}" >>"\$log"
if [ "\$1" = version ] && [ -n "\${NO_DAEMON:-}" ]; then
  echo "Cannot connect to the Docker daemon" >&2
  exit 1
fi
if [ "\$1" = login ]; then
  cat >/dev/null
fi
EOF
chmod +x "$work/bin/docker"

# run runs the job with the given variables on top of defaults, in the
# shell given as SHELL_UNDER_TEST.
run() {
  rm -f "$work/docker.log"
  env -i PATH="$work/bin:$PATH" HOME="$HOME" \
    CI_REGISTRY=registry.example.com CI_REGISTRY_USER=gitlab-ci-token CI_REGISTRY_PASSWORD=secret \
    CLI_KIT_CONTEXT=. CLI_KIT_DOCKERFILE="" CLI_KIT_IMAGE=registry.example.com/group/fixture \
    CLI_KIT_BUILD_ARGS="" CLI_KIT_DRY_RUN=false CLI_KIT_IMAGE_TAG=0123abcd CLI_KIT_PUSH=false \
    "$@" "$SHELL_UNDER_TEST" "$work/job.sh"
}

calls() {
  cat "$work/docker.log"
}

expect_calls() {
  local want
  want="$(printf '%s\n' "$@")"
  if [ "$(calls)" != "$want" ]; then
    printf 'docker calls:\n%s\nwanted:\n%s\n' "$(calls)" "$want" >&2
    return 1
  fi
}

# A version tag: the tag is the image tag and the VERSION build argument,
# and the image is pushed. Build arguments are one per line; blank lines and
# surrounding blanks are dropped.
case_tag() {
  run CLI_KIT_IMAGE_TAG=v1.2.3 CLI_KIT_PUSH=true CLI_KIT_BUILD_ARGS="$(printf 'A=1\n\n  B=two words  \n')"
  expect_calls \
    "version" \
    "login|--username|gitlab-ci-token|--password-stdin|registry.example.com" \
    "build|--pull|--file|./Dockerfile|--tag|registry.example.com/group/fixture:v1.2.3|--build-arg|VERSION=v1.2.3|--build-arg|A=1|--build-arg|B=two words|." \
    "push|registry.example.com/group/fixture:v1.2.3"
}

# Anything not pushed is still built, under the short SHA.
case_build_only() {
  local out
  out="$(run)"
  expect_calls \
    "version" \
    "login|--username|gitlab-ci-token|--password-stdin|registry.example.com" \
    "build|--pull|--file|./Dockerfile|--tag|registry.example.com/group/fixture:0123abcd|--build-arg|VERSION=0123abcd|."
  grep -q 'Built registry.example.com/group/fixture:0123abcd without pushing it.' <<<"$out"
}

# Another context and Dockerfile; no registry, so no login.
case_paths() {
  run CI_REGISTRY="" CLI_KIT_CONTEXT=sub CLI_KIT_DOCKERFILE=build/Containerfile CLI_KIT_PUSH=true
  expect_calls \
    "version" \
    "build|--pull|--file|build/Containerfile|--tag|registry.example.com/group/fixture:0123abcd|--build-arg|VERSION=0123abcd|sub" \
    "push|registry.example.com/group/fixture:0123abcd"
}

# Without a daemon or an image name: a clear error, nothing built.
case_errors() {
  local out
  if out="$(run NO_DAEMON=1 2>&1)"; then
    echo "a job without a Docker daemon succeeded" >&2
    return 1
  fi
  grep -q 'no Docker daemon' <<<"$out"
  if out="$(run CLI_KIT_IMAGE="" 2>&1)"; then
    echo "a job without an image name succeeded" >&2
    return 1
  fi
  grep -q 'no image name' <<<"$out"
  if [ -e "$work/docker.log" ]; then
    echo "docker was called without an image name" >&2
    return 1
  fi
}

shells=(sh bash)
cases=("$@")
if [ ${#cases[@]} -eq 0 ]; then
  cases=(tag build_only paths errors)
fi
failed=0
for SHELL_UNDER_TEST in "${shells[@]}"; do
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
      echo "ok   $name ($SHELL_UNDER_TEST)"
    else
      echo "FAIL $name ($SHELL_UNDER_TEST)"
      tail -n 40 "$log" | sed 's/^/     /'
      failed=1
    fi
  done
done
exit "$failed"
