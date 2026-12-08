#!/usr/bin/env bash
# Checks that the GitHub Actions workflows run the GitLab components' scripts
# as they are: the release's APT files, configuration and GoReleaser run, and
# the container build. The components are the source; --write copies their
# scripts into the workflows.
#
# Needs python3 with PyYAML.
#
#   test/github-sync.sh [--write]
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 - "$repo" "$@" <<'EOF'
import difflib, re, sys, yaml

repo = sys.argv[1]
write = sys.argv[2:] == ["--write"]
if sys.argv[2:] and not write:
    sys.exit("usage: test/github-sync.sh [--write]")

def job(template, name):
    return list(yaml.safe_load_all(open(f"{repo}/templates/{template}")))[1][name]

release = job("go-release.yml", "go-release")
container = job("go-container.yml", "container-image")
# (workflow, step id): the script it runs. go-release's scripts (the first
# one is go-apt-files's, a YAML alias) run in one shell on GitLab, each using
# what the ones before set and export, so they run as one step.
want = {
    ("go-release.yml", "release"): "".join(release["script"]),
    ("go-container.yml", "build"): container["script"][0],
}

def step(workflow, step_id):
    for job in yaml.safe_load(open(f"{repo}/.github/workflows/{workflow}"))["jobs"].values():
        for s in job.get("steps", []):
            if s.get("id") == step_id:
                return s
    sys.exit(f"{workflow}: no step with id {step_id}")

def replace(workflow, step_id, script):
    """Replaces the run block of the step in the file, keeping the rest."""
    path = f"{repo}/.github/workflows/{workflow}"
    lines = open(path).read().split("\n")
    start = next(i for i, l in enumerate(lines) if l.strip() == f"id: {step_id}")
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = " " * (len(lines[run]) - len(lines[run].lstrip()) + 2)
    end = run + 1
    while end < len(lines) and (lines[end].startswith(indent) or lines[end].strip() == ""):
        end += 1
    # Blank lines at the end belong to what follows.
    while lines[end - 1].strip() == "":
        end -= 1
    body = [indent + l if l else "" for l in script.rstrip("\n").split("\n")]
    lines[run + 1:end] = body
    open(path, "w").write("\n".join(lines))

failed = False
for (workflow, step_id), script in want.items():
    if "${{" in script:
        sys.exit(f"the script of {workflow} {step_id} contains ${{{{, which GitHub Actions would evaluate")
    have = step(workflow, step_id).get("run", "")
    if have == script:
        continue
    if write:
        replace(workflow, step_id, script)
        if step(workflow, step_id).get("run") != script:
            sys.exit(f"{workflow} {step_id}: writing the script did not reproduce it")
        print(f"wrote {workflow} {step_id}")
        continue
    failed = True
    print(f"FAIL {workflow} step {step_id} differs from the component's script:")
    sys.stdout.writelines(difflib.unified_diff(
        script.splitlines(True), have.splitlines(True), "component", workflow))
if failed:
    print("Run test/github-sync.sh --write to copy the components' scripts.")
    sys.exit(1)
print("ok   github-sync")
EOF
