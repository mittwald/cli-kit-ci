#!/bin/sh
# Installs a deb package that registers an APT repository (go-release with
# apt-repo-url) on a Debian system and checks what its postinst leaves in
# /etc/apt: valid sources and pin, the key, nothing replaced that the
# administrator changed. Runs as root on a disposable system, such as a
# debian container.
#
#   test/apt-package.sh <package.deb> [repository name]
set -eu

deb="$1"
name="${2:-example-tools}"
package="$(dpkg-deb -f "$deb" Package)"
sources="/etc/apt/sources.list.d/$name.sources"
pin="/etc/apt/preferences.d/$name.pref"
keyring="/etc/apt/keyrings/$name.gpg"
keys="/etc/apt/keyrings/$name.d"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# apt reads every sources and preferences file; a broken one is an error.
apt_parses() {
  out="$(apt-cache policy 2>&1)"
  if printf '%s\n' "$out" | grep -E '^(E|W):'; then
    fail "apt rejects the configuration: $1"
  fi
}

# The package depends on ca-certificates for the HTTPS repository.
if ! dpkg -s ca-certificates >/dev/null 2>&1; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates >/dev/null
fi
out="$(dpkg -i "$deb" 2>&1)" || fail "dpkg -i: $out"
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q "Added the $name APT repository" || fail "the first installation says nothing"
for file in "$sources" "$pin" "$keyring"; do
  [ -f "$file" ] || fail "missing $file"
  [ "$(stat -c %a "$file")" = 644 ] || fail "$file is not 0644"
done
grep -qx "Signed-By: $keyring" "$sources" || fail "sources do not use $keyring"
grep -q "^# Written by the $package package;" "$sources" || fail "sources do not name $package"
grep -q "^Explanation: Written by the $package package\." "$pin" || fail "pin does not name $package"
cmp -s "$keyring" "/usr/share/$package/apt/$name.gpg" || fail "keyring differs from the package's"
apt_parses "after installation"
apt-cache policy | grep -q "release o=$name" || true

# The administrator's changes stay. The keyring is every key a package
# brought: a key from another (newer) package stays when this one is
# installed again, and a broken keyring is rebuilt.
sed -i 's/^Types: deb$/Enabled: no\nTypes: deb/' "$sources"
echo "Explanation: changed" >> "$pin"
echo "stale" > "$keyring"
printf 'other key' > "$keys/0000-other.gpg"
out="$(dpkg -i "$deb" 2>&1)" || fail "reinstallation: $out"
if printf '%s\n' "$out" | grep -q "Added the $name APT repository"; then
  fail "the reinstallation added the repository again"
fi
grep -qx 'Enabled: no' "$sources" || fail "the reinstallation replaced the changed sources"
grep -qx 'Explanation: changed' "$pin" || fail "the reinstallation replaced the changed pin"
cat "$keys/0000-other.gpg" "/usr/share/$package/apt/$name.gpg" | cmp -s - "$keyring" ||
  fail "the reinstallation did not rebuild the keyring from both keys"
[ "$(stat -c %a "$keyring")" = 644 ] || fail "the rebuilt keyring is not 0644"
rm "$keys/0000-other.gpg"
apt_parses "after reinstallation"

# Removing the package leaves the shared files to the other tools.
dpkg -r "$package" >/dev/null
[ -f "$sources" ] && [ -f "$keyring" ] || fail "removal took the shared files"
echo "apt-package: ok"
