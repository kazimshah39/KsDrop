#!/bin/sh
# KsDrop sender. Generated as a single file by scripts/build-agent-runner.mjs.
set -f
LC_ALL=C
export LC_ALL
unset NODE_OPTIONS NODE_PATH
fail() { printf 'KsDrop: %s\n' "$*" >&2; exit 1; }
[ "$#" -ge 2 ] || fail 'Pass a request link and one or more file paths.'
[ "$#" -le 21 ] || fail 'Pass at most 20 files.'
command -v curl >/dev/null 2>&1 || fail 'curl is required.'

resolve_request() {
    if command -v node >/dev/null 2>&1 && node -e 'if (typeof Response !== "function" || !require("node:crypto").webcrypto?.subtle) process.exit(1)' >/dev/null 2>&1; then
        node --input-type=commonjs - "$1" <<'KSDROP_NODE'
@@NODE@@
KSDROP_NODE
        return
    fi
    for python in /usr/bin/python3 python3; do
        command -v "$python" >/dev/null 2>&1 || continue
        if "$python" -IB -c 'from cryptography.hazmat.primitives.ciphers.aead import AESGCM; from cryptography.hazmat.primitives.kdf.hkdf import HKDF' >/dev/null 2>&1; then
            "$python" -IB - "$1" <<'KSDROP_PYTHON'
@@PYTHON@@
KSDROP_PYTHON
            return
        fi
    done
    fail 'Use the link in a browser, or run this command on a machine with Node.js 18+ or Python 3 with cryptography already available.'
}

link=$1
shift
resolved=$(resolve_request "$link") || exit 1
nl='
'
IFS=' ' read -r expires limit count <<EOF
${resolved%%"$nl"*}
EOF
slots=${resolved#*"$nl"}
[ "$#" -le "$count" ] || fail "This request has $count file slot(s). Pass fewer files."
# Check the whole batch before the first write; upload only readable regular files.
index=0
for file do
    index=$((index + 1))
    [ -f "$file" ] && [ -r "$file" ] || fail "File $index isn’t a readable regular file."
    bytes=$(wc -c < "$file") || fail "Couldn’t read file $index."
    [ "$bytes" -gt 0 ] || fail "File $index is empty."
    [ "$bytes" -le "$limit" ] || fail "File $index exceeds the $(($limit / 1000000)) MB request limit."
done

sent=0
for file do
    name=$(printf '%s' "${file##*/}" | od -An -v -tx1 | awk '{for (i=1; i<=NF; i++) printf "%%%s", $i}')
    # Prevent curl from treating a relative path of '-' as stdin or '.' as a stream.
    case "$file" in /*) ;; *) file=./$file ;; esac
    while :; do
        now=$(date +%s) || fail 'Couldn’t check the request deadline.'
        [ "$now" -lt "$expires" ] || fail 'The request expired. Ask for a new link.'
        [ -n "$slots" ] || fail 'All slots are used. Ask for a new request for the remaining files.'
        slot=${slots%%"$nl"*}
        if [ "$slot" = "$slots" ]; then slots=; else slots=${slots#*"$nl"}; fi
        # No redirects, automatic retries, curl config, or response bodies. On lost
        # replies the PUT might already have committed; do not try another slot.
        status=$(curl -qs --globoff --proto '=https' --connect-timeout 15 --max-time 1800 \
            -T "$file" -H 'Content-Type: application/octet-stream' -H 'If-None-Match: *' \
            -H "Content-Disposition: attachment; filename*=UTF-8''$name" -o /dev/null -w '%{http_code}' "$slot") \
            || fail "Upload not confirmed after $sent confirmed file(s). Ask the requester to check what arrived before retrying."
        case "$status" in
            2[0-9][0-9]) sent=$((sent + 1)); printf 'Sent %s of %s file(s).\n' "$sent" "$#"; break ;;
            412) continue ;;
            401|403) fail 'R2 rejected the upload. Check the request deadline or ask for a new link.' ;;
            413) fail 'R2 rejected the file as too large. Choose a smaller file.' ;;
            5[0-9][0-9]) fail "R2 returned HTTP $status after $sent confirmed file(s). Ask the requester to check what arrived before retrying." ;;
            *) fail "R2 returned HTTP $status. Stopped after $sent confirmed file(s)." ;;
        esac
    done
done
