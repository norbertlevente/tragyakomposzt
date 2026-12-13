#!/usr/bin/env bash
# Offline test for verify-site.sh. It replaces dig and curl with stubs, so it
# needs no network. Run: tools/test-verify-site.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/verify-site-test.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Stub dig. The scenario (env SCENARIO) decides the answers:
#   before   - parent still delegates to the old provider; new zone is ready
#   tunnel   - new zone gives a raw tunnel CNAME / private address
#   after    - delegation moved, everything resolves to public addresses
#   mailloss - like "after", but the old zone has an MX the new zone lacks
cat > "$work/dig" <<'STUB'
#!/usr/bin/env bash
type="" name="" server=""
for a in "$@"; do
  case "$a" in
    +*) ;;
    @*) server="${a#@}" ;;
    A|AAAA|NS|SOA|MX|TXT|CNAME) type="$a" ;;
    *) name="$a" ;;
  esac
done
short=0; case " $* " in *" +short "*) short=1 ;; esac
case "$type $name $server" in
  "NS test. "*) echo "a.nic.test." ;;
  "NS example.test a.nic.test")
    if [ "$SCENARIO" = before ] || [ "$SCENARIO" = tunnel ]; then o1=ns1.old.test. o2=ns2.old.test.; else o1=x.ns.new.test. o2=y.ns.new.test.; fi
    printf 'example.test.\t3600\tIN\tNS\t%s\nexample.test.\t3600\tIN\tNS\t%s\n' "$o1" "$o2" ;;
  "SOA example.test "*.ns.new.test)
    echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
    echo ';; flags: qr aa; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 1' ;;
  "NS example.test "*.ns.new.test) printf 'x.ns.new.test.\ny.ns.new.test.\n' ;;
  "A example.test "*.ns.new.test|"A www.example.test "*.ns.new.test)
    if [ "$SCENARIO" = tunnel ]; then echo "abc.cfargotunnel.com."; else echo "203.0.113.10"; fi ;;
  "AAAA example.test "*.ns.new.test)
    if [ "$SCENARIO" = tunnel ]; then echo "fd10:aec2:5dae::"; else echo "2001:db8::10"; fi ;;
  "AAAA www.example.test "*.ns.new.test)
    if [ "$SCENARIO" = tunnel ]; then echo "abc.cfargotunnel.com."; else echo "2001:db8::10"; fi ;;
  "A example.test 1.1.1.1"|"A www.example.test 1.1.1.1")
    if [ "$SCENARIO" = before ] || [ "$SCENARIO" = tunnel ]; then echo "198.51.100.7"; else echo "203.0.113.10"; fi ;;
  "MX example.test ns1.old.test") [ "$SCENARIO" = mailloss ] && echo "10 mx.mail.test." ;;
  *) : ;;
esac
exit 0
STUB

# Stub curl: 200 with a marker after the cutover, timeout before it.
cat > "$work/curl" <<'STUB'
#!/usr/bin/env bash
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; -w|--max-time|--max-redirs) shift 2 ;; https://*) url="$1"; shift ;; *) shift ;; esac
done
if [ "$SCENARIO" = after ] || [ "$SCENARIO" = mailloss ]; then
  echo "<title>Marker page</title>" > "$out"; printf '200 %s' "$url"
else
  echo "curl: (28) Connection timed out after 15000 milliseconds" >&2; printf '000 %s' "$url"
fi
STUB
chmod +x "$work/dig" "$work/curl"

run() { SCENARIO="$1" DIG="$work/dig" CURL="$work/curl" "$here/verify-site.sh" \
  --domain example.test --ns x.ns.new.test,y.ns.new.test "${@:2}"; }

failures=0
expect() { # expect NAME WANTED_EXIT GREP_PATTERN -- args...
  name="$1" want="$2" pattern="$3"; shift 4
  out=$(run "$@" 2>&1); got=$?
  if [ "$got" = "$want" ] && printf '%s\n' "$out" | grep -qE -- "$pattern"; then
    echo "ok    $name"
  else
    echo "FAILED $name (exit $got, wanted $want, pattern '$pattern')"; printf '%s\n' "$out" | sed 's/^/      /'
    failures=$((failures + 1))
  fi
}

expect "pre-cutover, zone ready"        0 'result: 0 FAIL'                       -- before --pre --old-ns ns1.old.test
expect "pre-cutover, raw tunnel answer" 0 'WARN  new zone www.example.test: answer is a raw tunnel' -- tunnel --pre
expect "post-check, raw tunnel answer"  1 'FAIL  new zone www.example.test: answer is a raw tunnel' -- tunnel
expect "post-check, private address"    1 'FAIL  new zone example.test: (unreachable private|answer is a raw tunnel)' -- tunnel --hosts example.test
expect "post-check before NS change"    1 'FAIL  delegation at a.nic.test: \[ns1' -- before
expect "post-check after NS change"     0 'PASS  https www.example.test: 200'    -- after --expect-text Marker --old-ns ns1.old.test
expect "expected text missing"          1 'expected text is missing'             -- after --expect-text Nope
expect "mail record lost"               1 'FAIL  mail MX example.test'           -- mailloss --old-ns ns1.old.test
expect "usage error"                    2 'Usage'                                -- after --ns ''

echo "== $failures failed"
[ $failures -eq 0 ]
