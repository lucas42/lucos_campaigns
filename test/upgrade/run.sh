#!/bin/sh
# Upgrade test (#120): seed data with the latest release, then start this checkout on the same volumes.
set -u
cd "$(dirname "$0")/../.."
export PORT=8080 APP_ORIGIN=http://localhost:8080 SYSTEM=lucos_campaigns \
	APP_KEY="base64:$(head -c 32 /dev/urandom | base64)" DB_PASSWORD=test DB_ROOT_PASSWORD=test \
	MEILI_MASTER_KEY=test-master-key-0123456789 KEY_LUCOS_AITHNE=dummy \
	OAUTH2_PROXY_COOKIE_SECRET=0123456789abcdef0123456789abcdef AITHNE_ORIGIN=http://aithne.invalid

git fetch --quiet --tags origin || exit 1
tag=$(git tag -l 'v*' --sort=-v:refname | head -1)
[ -n "$tag" ] || { echo "FAIL - no release tag to upgrade from"; exit 1; }
# At the repo root, so the compose file's relative paths still resolve.
old_compose=.upgrade-old-compose.yml
trap 'rm -f "$old_compose"' EXIT
git show "$tag:docker-compose.yml" > "$old_compose" || exit 1

old() { VERSION="${tag#v}" docker compose -p campaigns-upgrade -f "$old_compose" -f test/full/docker-compose.yml "$@"; }
new() { docker compose -p campaigns-upgrade -f docker-compose.yml -f test/full/docker-compose.yml "$@"; }
fail() { echo "FAIL - $1"; "$2" logs --tail 200; new down -v --remove-orphans; exit 1; }
# Waits for every /_info check to pass.
wait_up() { new run --rm --no-deps --entrypoint sh client -c 'for i in $(seq 1 90); do curl -s --max-time 5 http://lucos_campaigns_app:8080/_info | jq -e "[.checks[].ok] | all" >/dev/null && exit 0; sleep 5; done; curl -s http://lucos_campaigns_app:8080/_info; exit 1'; }
kanka() { stack=$1; shift; "$stack" exec -T -u www-data lucos_campaigns_app php -- "$@" < test/upgrade/kanka.php; }
check_data() { # old|new
	ids=$(kanka "$1" ids) || return 1
	set -- "$1" $ids
	kanka "$1" open "$2" "$3" || return 1
	echo "ok   - the entry opens"
	# Meilisearch indexes asynchronously, so give it a while.
	for i in $(seq 1 30); do
		kanka "$1" search "$2" "$4" && { echo "ok   - search finds the entry"; return 0; }
		sleep 2
	done
	echo "FAIL - search does not find the entry"; return 1
}
add_data() {
	kanka old seed || return 1
	# The campaign is the only one in a fresh database.
	kanka old add-entry 1
}

new build || exit 1

echo "== Starting release $tag"
old pull --quiet lucos_campaigns_app lucos_campaigns_db lucos_campaigns_search lucos_campaigns_auth || fail "couldn't pull release $tag" old
old up -d --no-build lucos_campaigns_app || fail "release $tag didn't start" old
wait_up || fail "release $tag didn't become healthy" old
add_data || fail "couldn't add data to release $tag" old
check_data old || fail "release $tag can't read back its own data" old
# A long timeout, so the databases shut down cleanly; `down` without -v keeps the volumes.
old stop -t 60 && old down --remove-orphans || fail "couldn't stop release $tag" old

echo "== Starting this version on the same data"
new up -d lucos_campaigns_app || fail "this version didn't start on the data from $tag" new
wait_up || fail "this version didn't become healthy on the data from $tag" new
check_data new || fail "this version can't read the data from $tag" new
echo "== MariaDB upgrade messages"
new logs lucos_campaigns_db | grep -i upgrade || echo "(none)"

new down -v --remove-orphans
echo "ok   - data from $tag survives the upgrade"
