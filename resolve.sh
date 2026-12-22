#!/usr/bin/env bash
#
# resolve.sh - resolve bare DNS domains to all of their IPv4/IPv6 addresses,
# in parallel, using dig and the nameservers in /etc/resolv.conf.

set -uo pipefail

PROG=${0##*/}
RESOLV_CONF=${RESOLV_CONF:-/etc/resolv.conf}
VALID='^[A-Za-z0-9_]([A-Za-z0-9_-]*)(\.[A-Za-z0-9_-]+)*$'

usage() {
    cat <<EOF
Usage: $PROG [options] [-f FILE]
       cat domains.txt | $PROG [options]
       cat labels.txt  | $PROG -s BASE [options]

Domains are read one per line. Blank lines and #comments are ignored.

By default each record is printed on its own line:
"name CNAME target", "name A addr", "name AAAA addr".

Options:
  -f, --file FILE      read domains from FILE instead of stdin
  -s, --subdomains BASE
                       treat each input line as a subdomain of BASE: with
                       -s example.com, "www" resolves www.example.com and
                       "a.b" resolves a.b.example.com
  -l, --single-line    one line per domain: "name ALL addr,addr,..."
                       If the IPv4 and IPv6 lookups follow different CNAMEs,
                       you get one "A" line and one "AAAA" line instead.
  -4, --ipv4           IPv4 (A) only
  -6, --ipv6           IPv6 (AAAA) only
  -p, --public         only public internet addresses. Drops private (RFC1918
                       and IPv6 fc00::/7), loopback, link-local, carrier-grade
                       NAT, multicast, documentation, benchmarking and reserved
                       ranges. A CNAME that leads only to such addresses is
                       hidden too. A dangling CNAME (no addresses at all) is
                       still shown.
                       (--non-rfc1918 is accepted as an alias)
      --nc             don't print CNAMEs (their addresses are still shown)
  -j, --jobs N         domains resolved concurrently (default: 20)
  -t, --timeout SECS   per-attempt DNS timeout (default: 3)
  -r, --retries N      attempts per resolver (default: 2)
  -h, --help           show this help

Results are printed in input order, each as soon as it and all earlier ones are
ready.

Exit status: 0 ok, 1 one or more lookups failed or input was invalid,
             2 usage or setup error.
NXDOMAIN is not reported and is not a failure.
EOF
}

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 2; }

# Query one name/type, moving to the next resolver on timeout, SERVFAIL, etc.
# Prints dig output and returns 0 on NOERROR or NXDOMAIN; otherwise returns 1.
query() {
    local name=$1 type=$2 start=$3 out i ns
    local -a servers
    read -r -a servers <<<"$RESOLVERS"
    local n=${#servers[@]}
    for ((i = 0; i < n; i++)); do
        ns=${servers[(start + i) % n]}
        out=$(dig "@$ns" +noall +comments +answer +time="$TIMEOUT" +tries="$TRIES" \
                  -q "$name." -t "$type" 2>/dev/null) || continue
        case $out in
            *"status: NOERROR"*|*"status: NXDOMAIN"*) printf '%s\n' "$out"; return 0 ;;
        esac
    done
    return 1
}

# "Public" means a normal internet destination: not listed as unreachable in
# the IANA special-purpose address registries, and not multicast.
is_public4() {
    local a b rest
    IFS=. read -r a b rest <<<"$1"
    case $1 in
        192.0.0.9|192.0.0.10) return 0 ;;                 # anycast exceptions
        0.*|10.*|127.*) return 1 ;;                       # this-net, private, loopback
        169.254.*|192.168.*) return 1 ;;                  # link-local, private
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1 ;; # private
        192.0.0.*|192.88.99.*) return 1 ;;                # IETF, old 6to4 relay
        192.0.2.*|198.51.100.*|203.0.113.*) return 1 ;;   # documentation
        198.1[89].*) return 1 ;;                          # benchmarking
    esac
    ((a == 100 && b >= 64 && b <= 127)) && return 1       # carrier-grade NAT
    ((a >= 224)) && return 1                              # multicast, reserved
    return 0
}

# Is the IPv4 address held in two 16-bit hex groups public?
is_public_embedded4() {
    local hi=$((16#${1:-0})) lo=$((16#${2:-0}))
    is_public4 "$((hi >> 8)).$((hi & 255)).$((lo >> 8)).$((lo & 255))"
}

# Takes an address in the compressed lowercase form that dig prints. Only
# global unicast (2000::/3) and the NAT64 prefix can be public. This rules out
# ::, ::1, IPv4-mapped, unique local, link-local, multicast and so on.
is_public6() {
    local rest g1 g2 g3 n1 n2
    case $1 in
        64:ff9b::*)                 # NAT64: judged by the IPv4 address inside
            rest=${1#64:ff9b::}
            [[ $rest == *:*:* ]] && return 1
            if [[ $rest == *:* ]]; then
                is_public_embedded4 "${rest%:*}" "${rest#*:}"
            else
                is_public_embedded4 0 "$rest"
            fi
            return ;;
        ::*) return 1 ;;
    esac

    IFS=: read -r g1 g2 g3 rest <<<"$1"
    n1=$((16#$g1)) n2=$((16#${g2:-0}))
    ((n1 >= 0x2000 && n1 <= 0x3fff)) || return 1

    if ((n1 == 0x2002)); then       # 6to4: judged by the IPv4 address inside
        is_public_embedded4 "$g2" "$g3"
        return
    fi
    ((n1 == 0x2001 && n2 == 0x0db8)) && return 1          # documentation
    ((n1 == 0x3fff && n2 < 0x1000)) && return 1           # documentation
    if ((n1 == 0x2001 && n2 < 0x200)); then               # IETF 2001::/23
        case $1 in
            2001:1::[123]) return 0 ;;
            2001:4:112:*) return 0 ;;
        esac
        ((n2 == 3 || (n2 >= 0x20 && n2 <= 0x3f))) && return 0
        return 1
    fi
    return 0
}

is_public() {
    if [[ $1 == *:* ]]; then is_public6 "$1"; else is_public4 "$1"; fi
}

# Put "owner target" CNAME pairs from stdin into chain order, starting at $1,
# dropping duplicate owners. Resolvers don't always return the hops in order.
order_chain() {
    awk -v start="$1" '
        { key = tolower($1) }
        !(key in target) { owner[key] = $1; target[key] = $2; seen[++n] = key }
        function emit(k) { print owner[k], target[k]; done[k] = 1 }
        END {
            for (k = tolower(start); (k in target) && !(k in done); k = tolower(target[k]))
                emit(k)
            # Anything not reachable from the start is kept, not silently lost.
            for (i = 1; i <= n; i++) if (!(seen[i] in done)) emit(seen[i])
        }'
}

# One line of -l output: "domain [CNAME target]... LABEL addr,addr"
single_line() {
    local out=$1 chain=$2 label=$3 addrs=$4 owner target list
    while read -r owner target; do
        [[ -n $owner ]] && out+=" CNAME $target"
    done <<<"$chain"
    list=$(printf '%s\n' "$addrs" | grep . | paste -sd, -)
    if [[ -n $list ]]; then
        echo "$out $label $list"
    elif [[ -n $chain ]]; then
        echo "$out"                 # dangling CNAME: still worth reporting
    fi
}

# Resolve one domain. The caller sends stdout and stderr to per-domain files, so
# output from parallel workers never interleaves.
worker() {
    local idx=$1 domain=$2

    local types type out owner ttl class rtype data these found raw
    local chain4="" chain6="" addrs4="" addrs6="" raw4="" raw6=""
    case $FAMILY in
        4) types="A" ;;
        6) types="AAAA" ;;
        *) types="A AAAA" ;;
    esac

    for type in $types; do
        if ! out=$(query "$domain" "$type" "$idx"); then
            echo "$PROG: $domain: $type lookup failed (timeout/SERVFAIL/refused)" >&2
            : >"$TMP/failed"
            continue
        fi
        these="" found="" raw=""    # raw: any address at all, before filtering
        while read -r owner ttl class rtype data; do
            [[ -z $owner || $owner == \;* ]] && continue
            case $rtype in
                CNAME) these+="${owner%.} ${data%.}"$'\n' ;;
                A|AAAA)
                    raw=1
                    if ((!PUBLIC)) || is_public "$data"; then found+="$data"$'\n'; fi ;;
            esac
        done <<<"$out"

        [[ -n $these ]] && these=$(printf '%s' "$these" | order_chain "$domain")
        if [[ $type == A ]]; then
            chain4=$these raw4=$raw
            addrs4=$(printf '%s' "$found" | LC_ALL=C sort -uV)
        else
            chain6=$these raw6=$raw
            addrs6=$(printf '%s' "$found" | LC_ALL=C sort -u)
        fi
    done

    # The A and AAAA replies can follow different CNAMEs (some CDNs and load
    # balancers do this). An empty reply doesn't count.
    local split=0
    if [[ -n $chain4$raw4 && -n $chain6$raw6 ]]; then
        shopt -s nocasematch
        [[ $chain4 == "$chain6" ]] || split=1
        shopt -u nocasematch
    fi

    # With -p, hide a CNAME that has addresses but no public one. A dangling
    # CNAME (no addresses at all) stays. When both replies took the same path
    # they are judged together: a private-only host has an empty AAAA reply.
    if ((PUBLIC)); then
        if ((split)); then
            [[ -n $raw4 && -z $addrs4 ]] && chain4=""
            [[ -n $raw6 && -z $addrs6 ]] && chain6=""
        elif [[ -n $raw4$raw6 && -z $addrs4$addrs6 ]]; then
            chain4="" chain6=""
        fi
    fi
    ((NO_CNAME)) && chain4="" chain6="" split=0
    [[ -n $chain4$addrs4 && -n $chain6$addrs6 ]] || split=0

    # Every distinct hop from either reply.
    local cnames="" target addr
    if [[ -n $chain4$chain6 ]]; then
        cnames=$(printf '%s\n%s\n' "$chain4" "$chain6" | awk 'NF && !seen[tolower($0)]++')
    fi

    if ((LINE_EACH)); then
        while read -r owner target; do
            [[ -n $owner ]] && echo "$owner CNAME $target"
        done <<<"$cnames"
        for addr in $addrs4; do echo "$domain A $addr"; done
        for addr in $addrs6; do echo "$domain AAAA $addr"; done
    elif ((split)); then
        single_line "$domain" "$chain4" A "$addrs4"
        single_line "$domain" "$chain6" AAAA "$addrs6"
    else
        local label=ALL
        [[ $FAMILY == 4 ]] && label=A
        [[ $FAMILY == 6 ]] && label=AAAA
        single_line "$domain" "$cnames" "$label" "$addrs4"$'\n'"$addrs6"
    fi
    return 0
}

# Turn input lines into "index domain" pairs as they arrive. $1 is the base
# domain for -s, or empty.
read_domains() {
    local base=$1 line domain count=0
    while read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        line=${line//$'\r'/}
        read -r domain <<<"$line"    # trim whitespace
        domain=${domain%.}
        [[ -z $domain ]] && continue
        [[ -n $base ]] && domain+=".$base"
        if [[ ! $domain =~ $VALID ]]; then
            printf '%s: skipping invalid domain: %q\n' "$PROG" "$domain" >&2
            : >"$TMP/failed"
            continue
        fi
        count=$((count + 1))
        printf '%s %s\n' "$count" "$domain"
    done
}

# Read the numbers of finished jobs, and print each result as soon as all the
# earlier ones have been printed.
print_in_order() {
    local idx next=1
    local -a ready
    while read -r idx; do
        ready[idx]=1
        while [[ -n ${ready[next]:-} ]]; do
            [[ -s $TMP/$next.err ]] && cat "$TMP/$next.err" >&2
            if [[ -s $TMP/$next.out ]]; then
                # Fails when the reader has gone away, e.g. "| head".
                cat "$TMP/$next.out" || { : >"$TMP/closed"; return 1; }
            fi
            unset "ready[next]"
            next=$((next + 1))
        done
    done
}

main() {
    local file="" jobs=20 base="" subdomains=0
    FAMILY=all LINE_EACH=1 PUBLIC=0 NO_CNAME=0 TIMEOUT=3 TRIES=2

    while (($#)); do
        case $1 in
            -f|--file)        (($# > 1)) || die "$1 needs a file"; file=$2; shift ;;
            -s|--subdomains)  (($# > 1)) || die "$1 needs a base domain"; base=${2%.}; subdomains=1; shift ;;
            -l|--single-line) LINE_EACH=0 ;;
            -4|--ipv4)        [[ $FAMILY != 6 ]] || die "-4 and -6 are mutually exclusive"; FAMILY=4 ;;
            -6|--ipv6)        [[ $FAMILY != 4 ]] || die "-4 and -6 are mutually exclusive"; FAMILY=6 ;;
            -p|--public|--non-rfc1918) PUBLIC=1 ;;
            --nc)             NO_CNAME=1 ;;
            -j|--jobs)        (($# > 1)) || die "$1 needs a number"; jobs=$2; shift ;;
            -t|--timeout)     (($# > 1)) || die "$1 needs a number"; TIMEOUT=$2; shift ;;
            -r|--retries)     (($# > 1)) || die "$1 needs a number"; TRIES=$2; shift ;;
            -h|--help)        usage; exit 0 ;;
            *)                die "unknown argument: $1 (see --help)" ;;
        esac
        shift
    done

    local v
    for v in "$jobs" "$TIMEOUT" "$TRIES"; do
        [[ $v =~ ^[1-9][0-9]*$ ]] || die "not a positive integer: $v"
    done

    if ((subdomains)) && [[ ! $base =~ $VALID ]]; then
        die "invalid base domain: '$base'"
    fi

    command -v dig >/dev/null || die "dig not found (sudo apt install bind9-dnsutils)"
    [[ -r $RESOLV_CONF ]] || die "cannot read $RESOLV_CONF"
    RESOLVERS=$(awk '$1 == "nameserver" && $2 != "" { printf "%s ", $2 }' "$RESOLV_CONF")
    [[ -n $RESOLVERS ]] || die "no nameservers in $RESOLV_CONF"

    if [[ -n $file ]]; then
        [[ -r $file && ! -d $file ]] || die "cannot read file: $file"
        exec <"$file"
    elif [[ -t 0 ]]; then
        usage >&2
        exit 2
    fi

    TMP=$(mktemp -d "${TMPDIR:-/tmp}/resolve.XXXXXX") || die "mktemp failed"
    trap 'rm -rf "$TMP"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    export PROG TMP RESOLVERS FAMILY LINE_EACH PUBLIC NO_CNAME TIMEOUT TRIES
    export -f worker query order_chain single_line
    export -f is_public is_public4 is_public6 is_public_embedded4

    # One pipeline, so results appear while lookups, and input, are still
    # arriving. Each job reports its number when its files are complete.
    local status=0
    read_domains "$base" |
        xargs -n 2 -P "$jobs" bash -c '
            (($#)) || exit 0
            worker "$@" >"$TMP/$1.out" 2>"$TMP/$1.err"
            echo "$1"' _ 2>"$TMP/xargs.err" |
        print_in_order || status=1
    # xargs complains if the reader went away; that isn't worth reporting.
    [[ -s $TMP/xargs.err && ! -e $TMP/closed ]] && cat "$TMP/xargs.err" >&2
    [[ -e $TMP/failed ]] && status=1
    exit "$status"
}

main "$@"
