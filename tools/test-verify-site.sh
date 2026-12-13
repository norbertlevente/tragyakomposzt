#!/usr/bin/env bash
# Offline test for verify-site.sh. It replaces dig and curl with stubs, so it
# needs no network. Run: tools/test-verify-site.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/verify-site-test.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Stub dig. The scenario (env SCENARIO) decides the answers:
#   before     - parent still delegates to the old provider; new zone is ready
#   tunnel     - new zone gives a raw tunnel CNAME / private address
#   after      - delegation moved, everything public; both zones have the same
#                MX and SPF, and no _dmarc name (NXDOMAIN on both sides)
#   mailloss   - like "after", but the new zone lacks the MX
#   oldtimeout - the old nameserver does not reply at all
#   oldrefused - the old nameserver answers REFUSED
#   oldlame    - the old nameserver answers NOERROR without the aa flag
#   oldflaky   - the old nameserver serves the SOA but the MX query times out
#   newflaky   - the new nameserver's TXT query answers SERVFAIL
#   truncated  - like "after", but curl ends a 200 transfer with exit 18
# It honours +short, +comments, +answer, +authority, +nottlid and +nocl like
# real dig, and exits 9 with "no servers could be reached" on a timeout.
cat > "$work/dig" <<'STUB'
#!/usr/bin/env bash
type="" name="" server="" short=0 comments=0 answer=1 authority=0 ttl=1 cls=1
for a in "$@"; do
  case "$a" in
    +short) short=1 ;;
    +noall) comments=0 answer=0 authority=0 ;;
    +comments) comments=1 ;;
    +answer) answer=1 ;;
    +authority) authority=1 ;;
    +nottlid) ttl=0 ;;
    +nocl) cls=0 ;;
    +*) ;;
    @*) server="${a#@}" ;;
    A|AAAA|NS|SOA|MX|TXT|CNAME) type="$a" ;;
    *) name="${a%.}" ;;
  esac
done
status=NOERROR aa=1 reply=1 rrs="" auth=""
rr() { rrs="$rrs$name.|$type|$1
"; }
new=0; case "$server" in *.ns.new.test) new=1 ;; esac
old=0; case "$server" in ns1.old.test) old=1 ;; esac
moved=1; case "$SCENARIO" in before|tunnel) moved=0 ;; esac
haveold=0; case "$SCENARIO" in after|mailloss|newflaky|truncated) haveold=1 ;; esac

if [ $old = 1 ]; then
  case "$SCENARIO" in
    oldtimeout) reply=0 ;;
    oldrefused) status=REFUSED aa=0 ;;
    oldlame) aa=0 ;;
    oldflaky) [ "$type" = MX ] && reply=0 ;;
  esac
fi
if [ $new = 1 ] && [ "$SCENARIO" = newflaky ] && [ "$type" = TXT ]; then status=SERVFAIL aa=0; fi

if [ $reply = 1 ] && [ "$status" = NOERROR ] && [ $aa = 1 ]; then
  case "$type $name" in
    "NS test") aa=0; rr "a.nic.test." ;;
    "NS example.test")
      if [ "$server" = a.nic.test ]; then
        aa=0
        if [ $moved = 1 ]; then o1=x.ns.new.test. o2=y.ns.new.test.; else o1=ns1.old.test. o2=ns2.old.test.; fi
        auth="example.test.|NS|$o1
example.test.|NS|$o2
"
      elif [ $new = 1 ]; then rr "x.ns.new.test."; rr "y.ns.new.test."
      elif [ $old = 1 ]; then rr "ns1.old.test."; rr "ns2.old.test."
      fi ;;
    "SOA example.test")
      if [ $new = 1 ]; then rr "x.ns.new.test. dns.new.test. 2 10000 2400 604800 1800"
      elif [ $old = 1 ]; then rr "ns1.old.test. hostmaster.old.test. 1 10800 3600 604800 3600"
      fi ;;
    "A example.test"|"A www.example.test")
      if [ $new = 1 ]; then
        if [ "$SCENARIO" = tunnel ]; then rr "abc.cfargotunnel.com."; else rr "203.0.113.10"; fi
      elif [ "$server" = 1.1.1.1 ]; then
        if [ $moved = 1 ]; then rr "203.0.113.10"; else rr "198.51.100.7"; fi
      fi ;;
    "AAAA example.test")
      if [ $new = 1 ]; then
        if [ "$SCENARIO" = tunnel ]; then rr "fd10:aec2:5dae::"; else rr "2001:db8::10"; fi
      fi ;;
    "AAAA www.example.test")
      if [ $new = 1 ]; then
        if [ "$SCENARIO" = tunnel ]; then rr "abc.cfargotunnel.com."; else rr "2001:db8::10"; fi
      fi ;;
    "MX example.test")
      if [ $haveold = 1 ] && { [ $old = 1 ] || { [ $new = 1 ] && [ "$SCENARIO" != mailloss ]; }; }; then rr "10 mx.mail.test."; fi ;;
    "TXT example.test")
      if [ $haveold = 1 ] && { [ $old = 1 ] || [ $new = 1 ]; }; then rr '"v=spf1 include:mail.test -all"'; fi ;;
    "TXT _dmarc.example.test") status=NXDOMAIN ;;
  esac
fi

if [ $reply = 0 ]; then
  echo ";; connection timed out; no servers could be reached"; exit 9
fi
fmt() { printf '%s\n' "$1" | while IFS='|' read -r o t d; do
  [ -n "$o" ] || continue
  if [ $short = 1 ]; then echo "$d"; continue; fi
  line="$o"; [ $ttl = 1 ] && line="$line	3600"; [ $cls = 1 ] && line="$line	IN"
  printf '%s\t%s\t%s\n' "$line" "$t" "$d"
done; }
if [ $short = 1 ]; then fmt "$rrs"; exit 0; fi
if [ $comments = 1 ]; then
  echo ";; Got answer:"
  echo ";; ->>HEADER<<- opcode: QUERY, status: $status, id: 1"
  if [ $aa = 1 ]; then f="qr aa"; else f="qr"; fi
  echo ";; flags: $f; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 1"
  echo
fi
[ $answer = 1 ] && fmt "$rrs"
[ $authority = 1 ] && fmt "$auth"
exit 0
STUB

# Stub curl: 200 with a marker after the cutover, timeout (exit 28) before it,
# and a 200 with a cut-off transfer (exit 18) in "truncated".
cat > "$work/curl" <<'STUB'
#!/usr/bin/env bash
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; -w|--max-time|--max-redirs) shift 2 ;; https://*) url="$1"; shift ;; *) shift ;; esac
done
case "$SCENARIO" in
  after|mailloss|oldtimeout|oldrefused|oldlame|oldflaky|newflaky)
    echo "<title>Marker page</title>" > "$out"; printf '200 %s' "$url" ;;
  truncated)
    echo "<title>Marker" > "$out"; printf '200 %s' "$url"
    echo "curl: (18) transfer closed with 1024 bytes remaining to read" >&2; exit 18 ;;
  *)
    echo "curl: (28) Connection timed out after 15000 milliseconds" >&2; printf '000 %s' "$url"; exit 28 ;;
esac
STUB
chmod +x "$work/dig" "$work/curl"

# Each run is killed after 10 s (SIGALRM, exit 142), so a hang fails the test
# instead of hanging it.
run() { SCENARIO="$1" DIG="$work/dig" CURL="$work/curl" \
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' 10 \
  "$here/verify-site.sh" "${@:2}"; }
# shellcheck disable=SC2054 # the comma is part of the --ns value
std=(--domain example.test --ns x.ns.new.test,y.ns.new.test)

failures=0
expect() { # expect NAME WANTED_EXIT GREP_PATTERN -- scenario args...
  name="$1" want="$2" pattern="$3"; shift 4
  out=$(run "$@" 2>&1); got=$?
  if [ "$got" = "$want" ] && printf '%s\n' "$out" | grep -qE -- "$pattern"; then
    echo "ok    $name"
  else
    echo "FAILED $name (exit $got, wanted $want, pattern '$pattern')"; printf '%s\n' "$out" | sed 's/^/      /'
    failures=$((failures + 1))
  fi
}
refute() { # refute NAME GREP_PATTERN -- scenario args...: output must not match
  name="$1" pattern="$2"; shift 3
  out=$(run "$@" 2>&1)
  if printf '%s\n' "$out" | grep -qE -- "$pattern"; then
    echo "FAILED $name (output matches '$pattern')"; printf '%s\n' "$out" | sed 's/^/      /'
    failures=$((failures + 1))
  else
    echo "ok    $name"
  fi
}

# Cutover states
expect "pre-cutover, zone ready"        0 'result: 0 FAIL'                       -- before "${std[@]}" --pre --old-ns ns1.old.test
expect "pre-cutover, mail none vs none" 0 'PASS  mail MX example.test: same in old and new zone \[none\]' -- before "${std[@]}" --pre --old-ns ns1.old.test
expect "pre-cutover, raw tunnel answer" 0 'WARN  new zone www.example.test: answer is a raw tunnel' -- tunnel "${std[@]}" --pre
expect "post-check, raw tunnel answer"  1 'FAIL  new zone www.example.test: answer is a raw tunnel' -- tunnel "${std[@]}"
expect "post-check, private address"    1 'FAIL  new zone example.test: (unreachable private|answer is a raw tunnel)' -- tunnel "${std[@]}" --hosts example.test
expect "post-check before NS change"    1 'FAIL  delegation at a.nic.test: \[ns1' -- before "${std[@]}"
expect "post-check after NS change"     0 'PASS  https www.example.test: 200'    -- after "${std[@]}" --expect-text Marker --old-ns ns1.old.test
expect "expected text missing"          1 'expected text is missing'             -- after "${std[@]}" --expect-text Nope

# Mail records
expect "mail: same MX in both zones"    0 'PASS  mail MX example.test: same in old and new zone \[mx 10 mx.mail.test\]' -- after "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: same SPF in both zones"   0 'PASS  mail TXT example.test: same .*v=spf1' -- after "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: NXDOMAIN _dmarc = absent" 0 'PASS  mail TXT _dmarc.example.test: same in old and new zone \[none\]' -- after "${std[@]}" --pre --old-ns ns1.old.test
expect "mail record lost"               1 'FAIL  mail MX example.test: old \[mx 10 mx.mail.test\] new \[none\]' -- mailloss "${std[@]}" --old-ns ns1.old.test
expect "mail: old NS times out"         1 'FAIL  mail: old nameserver ns1.old.test gives no authoritative SOA .*no reply \(dig exit 9: connection timed out' -- oldtimeout "${std[@]}" --pre --old-ns ns1.old.test
refute "mail: old NS timeout never PASS" 'PASS  mail' -- oldtimeout "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: old NS REFUSED"           1 'FAIL  mail: old nameserver .*status REFUSED' -- oldrefused "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: old NS not authoritative" 1 'FAIL  mail: old nameserver .*not authoritative' -- oldlame "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: one old lookup times out" 1 'FAIL  mail MX example.test: lookup at old ns1.old.test failed \(no reply' -- oldflaky "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: new NS SERVFAIL"          1 'FAIL  mail TXT example.test: lookup at new x.ns.new.test failed \(status SERVFAIL\)' -- newflaky "${std[@]}" --pre --old-ns ns1.old.test
expect "mail: no --old-ns, MX shown"    0 'INFO  MX in new zone: \[mx 10 mx.mail.test\]' -- after "${std[@]}" --pre

# HTTPS
expect "https: timeout shows curl error" 1 'FAIL  https example.test: curl exit 28, status 000: curl: \(28\) Connection timed out' -- before "${std[@]}"
expect "https: 200 but transfer broken" 1 'FAIL  https example.test: curl exit 18, status 200: curl: \(18\) transfer closed' -- truncated "${std[@]}"

# Arguments: a missing value must end with a usage error, never hang.
expect "usage error, empty --ns"        2 'Usage'                                -- after --domain example.test --ns ''
expect "usage error, trailing --domain" 2 'missing value for --domain'           -- after --ns x.ns.new.test --domain
expect "usage error, trailing --old-ns" 2 'missing value for --old-ns'           -- after "${std[@]}" --old-ns
expect "usage error, option as value"   2 'missing value for --domain \(got option --pre\)' -- after --domain --pre --ns x.ns.new.test
expect "usage error, unknown option"    2 'unknown option: --bogus'              -- after "${std[@]}" --bogus

echo "== $failures failed"
[ $failures -eq 0 ]
