#!/usr/bin/env bash
# verify-site.sh: read-only checks for a nameserver cutover of a static site.
#
# It only sends DNS queries and HTTPS GET requests. It changes nothing.
#
# Usage:
#   tools/verify-site.sh --domain example.hu --ns a.ns.example,b.ns.example [options]
#
# Options:
#   --domain D        Apex domain to check (required).
#   --ns LIST         Comma-separated nameservers the domain should move to (required).
#   --old-ns HOST     A nameserver of the old provider. Mail records (MX, SPF/TXT,
#                     DMARC) of the old zone are compared with the new zone. A lookup
#                     that fails on either side is a FAIL, never "no record".
#   --pre             Before the cutover: check only the new zone at its own
#                     nameservers. Skips the delegation, public-resolver and HTTPS checks.
#   --expect-text S   Text that the HTTPS response body of every name must contain.
#   --resolver IP     Public resolver for the post-cutover checks (default 1.1.1.1).
#   --hosts LIST      Names to check (default: "<domain>,www.<domain>").
#
# Exit code: 0 = no FAIL, 1 = at least one FAIL, 2 = usage error.
# DIG and CURL can be overridden (the offline test uses stubs).

set -u

DIG="${DIG:-dig}"
CURL="${CURL:-curl}"

domain="" ns_list="" old_ns="" pre=0 expect_text="" resolver="1.1.1.1" hosts=""
fails=0 warns=0

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# need OPTION ARGS...: the option must be followed by a value. Without this
# check a trailing "--domain" makes "shift 2" fail and the loop never ends.
need() {
  if [ $# -lt 2 ]; then
    echo "missing value for $1" >&2; usage
  fi
  case "$2" in
    --*) echo "missing value for $1 (got option $2)" >&2; usage ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) need "$@"; domain="$2"; shift 2 ;;
    --ns) need "$@"; ns_list="$2"; shift 2 ;;
    --old-ns) need "$@"; old_ns="$2"; shift 2 ;;
    --pre) pre=1; shift ;;
    --expect-text) need "$@"; expect_text="$2"; shift 2 ;;
    --resolver) need "$@"; resolver="$2"; shift 2 ;;
    --hosts) need "$@"; hosts="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done
[ -n "$domain" ] && [ -n "$ns_list" ] || usage

tmp=""
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

norm() { tr '[:upper:]' '[:lower:]' | sed 's/\.$//' | grep -v '^$' | sort -u; }
domain=$(printf '%s\n' "$domain" | norm)
expected_ns=$(printf '%s\n' "$ns_list" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | norm)
[ -n "$hosts" ] || hosts="$domain,www.$domain"
first_ns=$(printf '%s\n' "$expected_ns" | head -1)

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }
warn() { echo "WARN  $*"; warns=$((warns + 1)); }
info() { echo "INFO  $*"; }
oneline() { tr '\n' ' ' | sed 's/ *$//'; }

# Before the cutover a pending Cloudflare zone can answer with the raw tunnel
# target even when the record is set to Proxied, so --pre only warns there.
# After the cutover the same answer is a failure.
unproxied() {
  if [ $pre = 1 ]; then
    warn "$* (zone may still be pending: confirm the record is Proxied in the dashboard)"
  else
    fail "$*"
  fi
}

dq() { "$DIG" +time=3 +tries=2 "$@" 2>/dev/null; }

# Addresses that a public visitor cannot reach.
is_private() {
  case "$1" in
    10.*|127.*|0.*|169.254.*|192.168.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    # ULA fc00::/7, link-local fe80::/10, unspecified, loopback.
    [Ff][CcDd]*:*|[Ff][Ee][89AaBb]*:*|::|::1) return 0 ;;
  esac
  return 1
}

# lookup TYPE NAME SERVER
# One non-recursive query. It tells a failed lookup apart from a record that
# does not exist, so "no answer" is never read as "no record". Sets:
#   lk_state  ok     - authoritative answer with records (lk_data)
#             absent - authoritative NOERROR (no data) or NXDOMAIN
#             error  - no reply, REFUSED, SERVFAIL, or a non-authoritative answer
#   lk_data   the records as normalised "TYPE rdata" lines (TTL left out, so two
#             servers with different TTLs still compare equal)
#   lk_why    a short reason for absent and error
lookup() {
  lk_state=error lk_data="" lk_why=""
  lk_out=$("$DIG" +time=3 +tries=2 +norec +noall +comments +answer +nottlid +nocl "$1" "$2" @"$3" 2>&1)
  lk_rc=$?
  lk_status=$(printf '%s\n' "$lk_out" | sed -n 's/.*status: \([A-Z]*\).*/\1/p' | head -1)
  if [ -z "$lk_status" ]; then
    lk_why="no reply (dig exit $lk_rc$(printf '%s\n' "$lk_out" | grep -v '^$' | head -1 | sed 's/^;* */: /'))"
    return
  fi
  case "$lk_status" in
    NOERROR|NXDOMAIN) ;;
    *) lk_why="status $lk_status"; return ;;
  esac
  if ! printf '%s\n' "$lk_out" | grep -Eq 'flags:[^;]* aa[ ;]'; then
    lk_why="status $lk_status but not authoritative (no aa flag): $3 does not serve this zone"
    return
  fi
  lk_data=$(printf '%s\n' "$lk_out" | grep -v '^;' \
    | sed -E 's/^[^[:space:]]+[[:space:]]+//; s/^([[:alnum:]]+)[[:space:]]+/\1 /' | norm)
  if [ -n "$lk_data" ]; then
    lk_state=ok
  else
    lk_state=absent lk_why="$lk_status, no record"
  fi
}

# check_name HOST SERVER LABEL [DIG_OPTION...]
# Resolves A and AAAA of HOST at SERVER. A name passes when it has at least one
# public address and no private one. A CNAME to *.cfargotunnel.com in the answer
# means the record is not proxied: visitors cannot reach a tunnel that way.
check_name() {
  host="$1" server="$2" label="$3"; shift 3
  answers=$( { dq "$@" +short A "$host" @"$server"; dq "$@" +short AAAA "$host" @"$server"; } | norm)
  # IPv4 literals, or anything with a colon (IPv6). Host names have neither form.
  addrs=$(printf '%s\n' "$answers" | grep -E '^([0-9]+\.){3}[0-9]+$|^[0-9a-f:]*:[0-9a-f:]*$' || true)
  if printf '%s\n' "$answers" | grep -q 'cfargotunnel\.com$'; then
    unproxied "$label $host: answer is a raw tunnel CNAME (record not proxied): $(printf '%s\n' "$answers" | oneline)"
    return
  fi
  if [ -z "$addrs" ]; then
    fail "$label $host: no A or AAAA address"
    return
  fi
  bad=""; good=""
  for a in $addrs; do
    if is_private "$a"; then bad="$bad $a"; else good="$good $a"; fi
  done
  if [ -n "$bad" ]; then
    unproxied "$label $host: unreachable private address(es):$bad"
  elif ! printf '%s\n' "$addrs" | grep -q '\.'; then
    warn "$label $host: IPv6 only, no IPv4 address:$good"
  else
    pass "$label $host:$good"
  fi
}

echo "== $domain  (mode: $([ $pre = 1 ] && echo pre-cutover || echo post-cutover))"
echo "   expected nameservers: $(printf '%s\n' "$expected_ns" | oneline)"

# 1. The new nameservers serve the zone.
for ns in $expected_ns; do
  comments=$(dq +norec +noall +comments SOA "$domain" @"$ns")
  if ! printf '%s\n' "$comments" | grep -q 'status: NOERROR'; then
    fail "zone at $ns: SOA query did not return NOERROR"
    continue
  fi
  if printf '%s\n' "$comments" | grep -Eq 'flags:[^;]* aa[ ;]'; then
    pass "zone at $ns: authoritative answer"
  else
    fail "zone at $ns: answer is not authoritative (no aa flag)"
  fi
  zone_ns=$(dq +norec +short NS "$domain" @"$ns" | norm)
  if [ "$zone_ns" = "$expected_ns" ]; then
    pass "zone at $ns: NS records match"
  else
    fail "zone at $ns: NS records are [$(printf '%s\n' "$zone_ns" | oneline)]"
  fi
done

# 2. Web names, asked at the new nameserver directly.
for h in $(printf '%s' "$hosts" | tr ',' ' '); do
  check_name "$h" "$first_ns" "new zone" +norec
done

# 3. Mail records: the new zone must keep what the old zone has. A lookup
# that fails on either side is a FAIL: an empty answer from a server that did
# not answer must not count as "both zones have no MX".
show() { if [ -n "$1" ]; then printf '%s\n' "$1" | oneline; else echo none; fi; }
if [ -n "$old_ns" ]; then
  lookup SOA "$domain" "$old_ns"
  if [ "$lk_state" != ok ]; then
    fail "mail: old nameserver $old_ns gives no authoritative SOA for $domain (${lk_why:-no SOA record}); mail records not compared"
  else
    for rr in "MX $domain" "TXT $domain" "TXT _dmarc.$domain"; do
      rtype=${rr%% *} rname=${rr#* }
      lookup "$rtype" "$rname" "$old_ns"; o_state=$lk_state o_data=$lk_data o_why=$lk_why
      lookup "$rtype" "$rname" "$first_ns"; n_state=$lk_state n_data=$lk_data n_why=$lk_why
      if [ "$o_state" = error ]; then
        fail "mail $rtype $rname: lookup at old $old_ns failed ($o_why)"
      elif [ "$n_state" = error ]; then
        fail "mail $rtype $rname: lookup at new $first_ns failed ($n_why)"
      elif [ "$o_data" = "$n_data" ]; then
        pass "mail $rtype $rname: same in old and new zone [$(show "$n_data")]"
      else
        fail "mail $rtype $rname: old [$(show "$o_data")] new [$(show "$n_data")]"
      fi
    done
  fi
else
  lookup MX "$domain" "$first_ns"
  if [ "$lk_state" = error ]; then
    warn "MX in new zone: lookup failed ($lk_why)"
  else
    info "MX in new zone: [$(show "$lk_data")]"
  fi
fi

if [ $pre = 0 ]; then
  # 4. Delegation at the parent zone.
  tld=${domain##*.}
  tld_ns=$(dq +short NS "$tld." | norm | head -1)
  if [ -z "$tld_ns" ]; then
    fail "delegation: no nameserver found for .$tld"
  else
    parent=$(dq +norec +noall +authority NS "$domain" @"$tld_ns" | awk '$4 == "NS" { print $5 }' | norm)
    if [ "$parent" = "$expected_ns" ]; then
      pass "delegation at $tld_ns: [$(printf '%s\n' "$parent" | oneline)]"
    else
      fail "delegation at $tld_ns: [$(printf '%s\n' "$parent" | oneline)]"
    fi
  fi

  # 5. Public resolver (can lag behind for up to the old NS TTL).
  for h in $(printf '%s' "$hosts" | tr ',' ' '); do
    check_name "$h" "$resolver" "resolver $resolver"
  done

  # 6. HTTPS. curl's exit code and its error text are checked on their own:
  # a 200 status with a broken transfer (exit 18, 28...) is a FAIL too.
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/verify-site.XXXXXX") || { fail "https: cannot create a temp dir"; tmp=""; }
  if [ -n "$tmp" ]; then
    for h in $(printf '%s' "$hosts" | tr ',' ' '); do
      : > "$tmp/body"; : > "$tmp/err"
      res=$("$CURL" -sS -L --max-redirs 5 --max-time 15 -o "$tmp/body" -w '%{http_code} %{url_effective}' "https://$h/" 2>"$tmp/err")
      rc=$?
      code=${res%% *}
      err=$(grep -v '^$' "$tmp/err" | tail -1)
      if [ $rc -ne 0 ]; then
        fail "https $h: curl exit $rc, status ${code:-none}: ${err:-no error text}"
      elif [ "$code" != "200" ]; then
        fail "https $h: $res"
      elif [ -n "$expect_text" ] && ! grep -qF -- "$expect_text" "$tmp/body"; then
        fail "https $h: 200 but the expected text is missing (${res#* })"
      else
        pass "https $h: 200 (${res#* })"
      fi
    done
  fi
fi

echo "== result: $fails FAIL, $warns WARN"
[ $fails -eq 0 ]
