#!/bin/sh
# certspotter script hook → Merkleye backend.
#
# certspotter execs this with the event described entirely in the environment
# (see certspotter-script(8)). This script's only job is to reshape those
# variables into JSON and POST them to the backend's internal endpoint.
#
# Deliberately dependency-light: it runs once per discovered certificate, so it
# stays a shell script with jq rather than growing into a program.
set -eu

: "${MERKLEYE_HOOK_URL:?MERKLEYE_HOOK_URL is required}"

# The shared secret authenticates this hook to the backend. Prefer the _FILE
# form so the secret never appears in the process environment of a container
# anyone can inspect.
if [ -n "${MERKLEYE_HOOK_SECRET_FILE:-}" ]; then
    MERKLEYE_HOOK_SECRET="$(cat "$MERKLEYE_HOOK_SECRET_FILE")"
fi
: "${MERKLEYE_HOOK_SECRET:?MERKLEYE_HOOK_SECRET or MERKLEYE_HOOK_SECRET_FILE is required}"

# DNS names live in the JSON file certspotter writes, not in the environment.
dns_names="[]"
if [ -n "${JSON_FILENAME:-}" ] && [ -r "${JSON_FILENAME:-}" ]; then
    dns_names="$(jq -c '.dns_names // []' "$JSON_FILENAME" 2>/dev/null || echo '[]')"
fi

# CERT_FILENAME is the PEM-encoded certificate certspotter wrote to disk for
# this discovery. It is forwarded on every hit that has one, because the
# backend needs the DER to know things about the certificate, not only to
# keep it: whether it is a precertificate is read off its poison extension
# (backend ADR-0057), and its key and signature algorithms -- post-quantum
# certificate detection -- are classified from the same bytes. Neither fact
# is in certspotter's environment, and both are wanted whatever the backend
# keeps.
#
# Storage is still the backend's call alone: ingest.retain_certificates
# decides whether the DER outlives the observation, and the backend drops it
# when retention is off. This hook used to read that decision off a flag file
# (/var/lib/merkleye/retain_certificates, written by
# certspotter.WriteRetentionFlag onto the shared volume) and send nothing
# without it -- which conflated what the backend stores with what it knows.
# The flag is no longer read here; a backend that still writes it is
# harmless. The cost is a few KB per hit on the internal hook listener, which
# is never published (backend ADR-0043).
cert_pem=""
if [ -n "${CERT_FILENAME:-}" ] && [ -r "${CERT_FILENAME:-}" ]; then
    cert_pem="$(base64 < "$CERT_FILENAME" | tr -d '\n')"
fi

# simplecov:disable -- bashcov attributes a backslash-continued multi-line
# command's execution to only some of its physical lines when the command is
# captured via $(...) (verified empirically: the `--arg` lines below always
# read as uncovered no matter how many times this runs, while the quoted
# filter beneath them reads as covered). This is a coverage-tool limitation
# on multi-line commands, not an untested path -- tests/hook.bats asserts on
# the resulting payload's fields directly.
payload="$(jq -n \
    --arg event         "${EVENT:-}" \
    --arg watch_item    "${WATCH_ITEM:-}" \
    --arg log_uri       "${LOG_URI:-}" \
    --arg entry_index   "${ENTRY_INDEX:-}" \
    --arg cert_sha256   "${CERT_SHA256:-}" \
    --arg tbs_sha256    "${TBS_SHA256:-}" \
    --arg pubkey_sha256 "${PUBKEY_SHA256:-}" \
    --arg subject_dn    "${SUBJECT_DN:-}" \
    --arg issuer_dn     "${ISSUER_DN:-}" \
    --arg serial        "${SERIAL:-}" \
    --arg not_before    "${NOT_BEFORE_RFC3339:-}" \
    --arg not_after     "${NOT_AFTER_RFC3339:-}" \
    --arg summary       "${SUMMARY:-}" \
    --arg parse_error   "${PARSE_ERROR:-}" \
    --arg leaf_hash     "${LEAF_HASH:-}" \
    --arg cert_pem      "$cert_pem" \
    --argjson dns_names "$dns_names" \
    '{
        event: $event, watch_item: $watch_item,
        log_uri: $log_uri, entry_index: $entry_index,
        cert_sha256: $cert_sha256, tbs_sha256: $tbs_sha256, pubkey_sha256: $pubkey_sha256,
        subject_dn: $subject_dn, issuer_dn: $issuer_dn, serial: $serial,
        not_before: $not_before, not_after: $not_after,
        dns_names: $dns_names,
        summary: $summary, parse_error: $parse_error, leaf_hash: $leaf_hash,
        cert_pem: $cert_pem
    }')"
# simplecov:enable

# --fail-with-body surfaces the backend's rejection reason in certspotter's log
# instead of a bare exit code. Retries cover a backend restart; beyond that,
# failing loudly is correct — a silently dropped certificate is the one failure
# mode this whole project exists to prevent.
curl --silent --show-error --fail-with-body \
    --retry 3 --retry-delay 2 --retry-connrefused \
    --max-time 30 \
    -X POST "$MERKLEYE_HOOK_URL" \
    -H 'Content-Type: application/json' \
    -H "X-Merkleye-Hook-Secret: $MERKLEYE_HOOK_SECRET" \
    -d "$payload"
