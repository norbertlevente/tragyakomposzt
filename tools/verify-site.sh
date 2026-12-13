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
#                     DMARC) of the old zone are compared with the new zone.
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

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) domain="${2:-}"; shift 2 ;;
    --ns) ns_list="${2:-}"; shift 2 ;;
    --old-ns) old_ns="${2:-}"; shift 2 ;;
    --pre) pre=1; shift ;;
    --expect-text) expect_text="${2:-}"; shift 2 ;;
    --resolver) resolver="${2:-}"; shift 2 ;;
    --hosts) hosts="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done
[ -n "$domain" ] && [ -n "$ns_list" ] || usage

norm() { tr 'A-Z' 'a-z' | sed 's/\.$//' | grep -v '^$' | sort -u; }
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
    [Ff][CcDd]*:*|[Ff][Ee]80:*|::1) return 0 ;;
  esac
  return 1
}

# check_name HOST SERVER LABEL [norec]
# Resolves A and AAAA of HOST at SERVER. A name passes when it has at least one
# public address and no private one. A CNAME to *.cfargotunnel.com in the answer
# means the record is not proxied: visitors cannot reach a tunnel that way.
check_name() {
  host="$1" server="$2" label="$3" flag="${4:-}"
  answers=$( { dq $flag +short A "$host" @"$server"; dq $flag +short AAAA "$host" @"$server"; } | norm)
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

# 3. Mail records: the new zone must keep what the old zone has.
if [ -n "$old_ns" ]; then
  for pair in "MX $domain" "TXT $domain" "TXT _dmarc.$domain"; do
    set -- $pair
    old=$(dq +norec +short "$1" "$2" @"$old_ns" | norm)
    new=$(dq +norec +short "$1" "$2" @"$first_ns" | norm)
    if [ "$old" = "$new" ]; then
      pass "mail $1 $2: same in old and new zone [$(printf '%s\n' "$new" | oneline)]"
    else
      fail "mail $1 $2: old [$(printf '%s\n' "$old" | oneline)] new [$(printf '%s\n' "$new" | oneline)]"
    fi
  done
else
  mx=$(dq +norec +short MX "$domain" @"$first_ns" | norm)
  info "MX in new zone: [$(printf '%s\n' "$mx" | oneline)]"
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

  # 6. HTTPS.
  body=$(mktemp "${TMPDIR:-/tmp}/verify-site.XXXXXX")
  for h in $(printf '%s' "$hosts" | tr ',' ' '); do
    res=$("$CURL" -sS -L --max-redirs 5 --max-time 15 -o "$body" -w '%{http_code} %{url_effective}' "https://$h/" 2>&1 | tail -1)
    code=${res%% *}
    if [ "$code" != "200" ]; then
      fail "https $h: $res"
    elif [ -n "$expect_text" ] && ! grep -qF -- "$expect_text" "$body"; then
      fail "https $h: 200 but the expected text is missing (${res#* })"
    else
      pass "https $h: 200 (${res#* })"
    fi
  done
  rm -f "$body"
fi

echo "== result: $fails FAIL, $warns WARN"
[ $fails -eq 0 ]
