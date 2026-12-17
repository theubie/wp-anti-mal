#!/usr/bin/env bash
# Run from a checkout. Isolate configuration, WordPress, logs and mail.
set -euo pipefail
cd "$(dirname "$0")/.."
export FIXTURE
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT
trap 'echo "Failed at line $LINENO"; cat "$FIXTURE/log" >&2' ERR
sed '\|^\[\[ -f /etc/pantimal.conf |d' wp_core_check.sh > "$FIXTURE/scan"
cp inventory.py "$FIXTURE/"
# Keep the documented invocation runnable with the built-in lock.
cron=$(grep '^\*/10 ' README.md)
[[ "$cron" != *flock* ]]
cd "$FIXTURE"
export PATH="$FIXTURE:$PATH"
cat > pantimal.conf <<'CONF'
BASE_DIR="$FIXTURE/sites"
LOCK_FILE="$FIXTURE/lock"
INVENTORY_DIR="$FIXTURE/state"
QUARANTINE_BASE="$FIXTURE/quarantine"
ALERT_EMAIL=fixture@example.invalid
CONF
cat > wp <<'WP'
#!/bin/bash
case "$*" in
    *SCHEMA_PRIVILEGES*) printf 'TRIGGER\nEVENT\n' ;;
    *verify-checksums*) echo 'Success: verified' ;;
    *"db query"*) ;;
    *) echo "$*" >> "$FIXTURE/unexpected"; exit 1 ;;
esac
WP
cat > mail <<'MAIL'
#!/bin/bash
cat >> "$FIXTURE/digest"
[[ ! -f "$FIXTURE/reject" ]]
MAIL
chmod +x wp mail
site="$FIXTURE/sites/web1/web"
plugins="$site/wp-content/plugins"
themes="$site/wp-content/themes"
mkdir -p "$plugins/sample" "$themes/original"
touch "$site/wp-config.php"
printf '<?php\n/* Plugin Name: Sample\n * Version: 1.0 */\n' > "$plugins/sample/main.php"
printf '/* Theme Name: Original\nVersion: 1.2 */\n' > "$themes/original/style.css"
scan() {
    rm -f digest
    bash ./scan --no-symlinks --log-file="$FIXTURE/log" "$@" >/dev/null
}
scan --dry-run
[[ ! -e state && ! -e digest ]]
scan
grep -q 'BASELINE 2 entries' log
[[ ! -e digest && $(stat -c %a state) == 700 ]]
snapshot=$(echo state/*.json)
[[ $(stat -c %a "$snapshot") == 600 ]]
scan
[[ ! -e digest ]]
mkdir "$themes/new"
printf 'Theme Name: New\nVersion: 3\n' > "$themes/new/style.css"
printf 'Plugin Name: Single\nVersion: 2\n' > "$plugins/single.php"
sed -i 's/1.0/1.1/' "$plugins/sample/main.php"
rm "$themes/original/style.css"
scan --dry-run
[[ ! -e digest ]]
scan
grep -Fq 'added "plugin single.php" "2"' digest
grep -Fq 'version "plugin sample/main.php" "1.0" -> "1.1"' digest
grep -Fq 'removed "theme original" "1.2"' digest
grep -Fq 'added "theme new" "3"' digest
scan
[[ ! -e digest ]]
cp "$snapshot" before
mv "$themes" "$themes.off"
scan
grep -q 'incomplete read' digest
cmp before "$snapshot"
mv "$themes.off" "$themes"
ln -s "$FIXTURE/wp" "$plugins/linked.php"
scan
grep -q 'incomplete read' digest
cmp before "$snapshot"
rm "$plugins/linked.php" "$plugins/single.php"
scan --no-mail
[[ ! -e digest ]]
touch reject
if scan; then echo "Expected mail failure"; exit 1; fi
grep -Fq 'removed "plugin single.php"' digest
rm reject
# A reversal between attempts must not erase the original change.
printf 'Plugin Name: Single\nVersion: 2\n' > "$plugins/single.php"
scan
grep -Fq 'removed "plugin single.php"' digest
grep -Fq 'added "plugin single.php"' digest
scan
[[ ! -e digest ]]
cp -r sites/web1 sites/web2
scan
[[ ! -e digest ]]
sed -i 's/Version: 3/Version: 4/' "$themes/new/style.css"
scan
grep -Fq 'web1 inventory version "theme new" "3" -> "4"' digest
[[ $(grep -c ' inventory ' digest) == 1 && ! -e unexpected ]]
# Exercise the documented arguments without touching the real log or scanner.
rm -f digest
chmod +x scan
args=${cron#*wp_core_check.sh }
args=${args%% >*}
read -r -a flags <<< "${args/\/var\/log\/wp-check.log/cron.log}"
./scan "${flags[@]}" >/dev/null
grep -q 'All done.' cron.log
[[ ! -e digest ]]
# Cron may launch a link with a local config while the helper lives in the checkout.
mkdir launch
ln -s ../scan launch/check
mv pantimal.conf launch/
sed -i 's/Version: 4/Version: 5/' "$themes/new/style.css"
./launch/check --log-file="$FIXTURE/log" >/dev/null
grep -Fq 'version "theme new" "4" -> "5"' digest
rm digest
./launch/check --log-file="$FIXTURE/log" >/dev/null
[[ ! -e digest ]]
echo 'PASS inventory scanner, digest, cron example and symlink launcher'
