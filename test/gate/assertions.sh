#!/bin/sh
# Usage: assertions.sh up|sidecar-slow|sidecar-down|authed. up/sidecar-* make unauthenticated requests against the real sidecar;
# authed talks to the same gate config behind a stub that always authorises, to see what a logged-in request reaches.
BASE=http://app:8080
fail=0
status() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$@"; }
expect() { # description, expected-code-regex, actual
	if echo "$3" | grep -Eq "^($2)\$"; then echo "ok   - $1 ($3)"; else echo "FAIL - $1: got $3, wanted $2"; fail=1; fi
}

case "$1" in
authed)
	BASE=http://app_authed:8080
	for p in / /login /campaigns/1; do
		expect "authorised GET $p reaches PHP" 200 "$(status "$BASE$p")"
	done
	expect "authorised GET / body comes from the front controller" 1 "$(curl -s --max-time 15 "$BASE/" | grep -c stub-index)"
	header() { curl -s -D - -o /dev/null --max-time 15 ${3:+-H "$3"} "$BASE$1" | tr -d '\r' | grep -i "^$2:" | cut -d' ' -f2-; }
	for f in a.svg a.SVG a.png; do
		expect "upload $f is sandboxed" sandbox "$(header /storage/$f Content-Security-Policy)"
		expect "upload $f keeps nosniff" nosniff "$(header /storage/$f X-Content-Type-Options)"
		expect "upload $f keeps X-Frame-Options" SAMEORIGIN "$(header /storage/$f X-Frame-Options)"
		expect "upload $f keeps Referrer-Policy" strict-origin-when-cross-origin "$(header /storage/$f Referrer-Policy)"
	done
	expect "upload a.pdf is served" 200 "$(status "$BASE/storage/a.pdf")"
	expect "upload a.pdf is not sandboxed" '' "$(header /storage/a.pdf Content-Security-Policy)"
	since="If-Modified-Since: $(header /storage/a.pdf Last-Modified)"
	expect "a.pdf revalidation is a 304" 304 "$(status -H "$since" "$BASE/storage/a.pdf")"
	expect "a.pdf is not sandboxed on a 304" '' "$(header /storage/a.pdf Content-Security-Policy "$since")"
	since="If-Modified-Since: $(header /storage/a.svg Last-Modified)"
	expect "a.svg is still sandboxed on a 304" sandbox "$(header /storage/a.svg Content-Security-Policy "$since")"
	expect "authorised GET /storage/a.php is still never executed" 404 "$(status "$BASE/storage/a.php")"
	;;
up)
	for p in / /login /register /api/1.0/campaigns /storage/a.png /storage/a.svg /index.php /favicon.ico/x; do
		expect "GET $p is redirected to the login flow" 302 "$(status "$BASE$p")"
	done
	expect "POST /register is redirected to the login flow" 302 "$(status -X POST -d x=1 "$BASE/register")"
	expect "POST /api/1.0/campaigns is redirected to the login flow" 302 "$(status -X POST "$BASE/api/1.0/campaigns")"
	expect "redirect points at the OIDC login URL" 1 "$(curl -s -o /dev/null -D - "$BASE/" | grep -ci '^location: http://aithne.invalid/oauth2/authorize')"
	location() { curl -s -o /dev/null -D - --max-time 15 "$BASE$1" | tr -d '\r' | grep -i '^location:' | cut -d' ' -f2-; }
	after() { location "$1" | grep -o '[?&]state=[^&]*' | sed 's/.*%3A//'; } # where oauth2-proxy returns to after signing in
	expect "signing out goes to the sign-in page" /oauth2/sign_in "$(location /oauth2/sign_out)"
	expect "GET /oauth2/sign_in is the sign-in page" 200 "$(status "$BASE/oauth2/sign_in")"
	expect "GET /oauth2/start returns to the home page" %2F "$(after /oauth2/start)"
	expect "a gated page returns to itself" '%2Fcampaigns%2F1%3Fa%3Db' "$(after '/campaigns/1?a=b')"
	expect "GET /favicon.ico is served ungated" 200 "$(status "$BASE/favicon.ico")"
	expect "GET /_info is ungated" 200 "$(status "$BASE/_info")"
	info=$(curl -s --max-time 15 "$BASE/_info")
	expect "/_info is JSON with object checks and metrics" true "$(echo "$info" | jq '(.checks|type)=="object" and (.metrics|type)=="object" and .system=="lucos_campaigns"')"
	expect "/_info auth-gate check passes with the sidecar up" true "$(echo "$info" | jq '.checks["auth-gate"].ok')"
	expect "/_info reports the app as failed (no Kanka in the stub), still HTTP 200" false "$(echo "$info" | jq '.checks.app.ok')"
	expect "/_info exposes only an exception class" RuntimeException "$(echo "$info" | jq -r '.checks.app.debug')"
	expect "/_info database and search are not checked when the app fails" 2 "$(echo "$info" | jq '[.checks.database, .checks.search | select(.ok==false and .debug=="not checked: app failed to boot")] | length')"
	expect "/_info ignores a Host header" true "$(curl -s --max-time 15 -H 'Host: evil.invalid' "$BASE/_info" | jq '.checks["auth-gate"].ok')"
	for p in /_info/ /_info.php/x /_info/x; do
		expect "GET $p is gated" 302 "$(status "$BASE$p")"
	done
	expect "GET /_info.php is not served" '302|404' "$(status "$BASE/_info.php")"
	expect "GET /_info.php body is not the endpoint" 0 "$(curl -s --max-time 15 "$BASE/_info.php" | grep -c '"checks"')"
	if nc -z -w 3 app 9000; then echo "FAIL - PHP-FPM is reachable from a sibling container on :9000"; fail=1; else echo "ok   - PHP-FPM is not reachable from a sibling container on :9000"; fi
	limited=0; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [ "$(status "$BASE/_info")" = 429 ] && limited=1; done
	expect "GET /_info is rate limited under a burst" 1 "$limited"
	expect "GET /oauth2/auth is not externally reachable" 404 "$(status "$BASE/oauth2/auth")"
	expect "uploaded-style .php is never executed" 404 "$(status "$BASE/storage/a.php")"
	;;
sidecar-slow)
	sleep 4 # drain the /_info rate limiter after the burst test (2r/s, excess ~6)
	info=$(curl -s --max-time 15 "$BASE/_info")
	expect "/_info auth-gate check fails with the sidecar unresponsive" false "$(echo "$info" | jq '.checks["auth-gate"].ok')"
	expect "/_info auth-gate check reports a timeout" 'Timeout was reached' "$(echo "$info" | jq -r '.checks["auth-gate"].debug')"
	;;
sidecar-down)
	sleep 4 # drain the /_info rate limiter after the burst test (2r/s, excess ~6)
	for p in / /api/1.0/campaigns /register; do
		expect "GET $p fails closed with the sidecar down" '5[0-9][0-9]' "$(status "$BASE$p")"
	done
	expect "POST /register fails closed with the sidecar down" '5[0-9][0-9]' "$(status -X POST -d x=1 "$BASE/register")"
	expect "GET /_info still answers 200 with the sidecar down" 200 "$(status "$BASE/_info")"
	expect "/_info auth-gate check fails with the sidecar down" false "$(curl -s --max-time 15 "$BASE/_info" | jq '.checks["auth-gate"].ok')"
	;;
*)
	echo "unknown phase" >&2; exit 2 ;;
esac
exit $fail
