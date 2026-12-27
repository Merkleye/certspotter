# Shared bats setup for the certspotter test suite.

# mock_curl_setup — put the mock curl on PATH ahead of the real one and
# initialize its log + response queue. Call from every test's setup().
mock_curl_setup() {
    export PATH="$BATS_TEST_DIRNAME/bin:$PATH"
    export MOCK_CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
    export MOCK_CURL_QUEUE_DIR="$BATS_TEST_TMPDIR/curl-queue"
    mkdir -p "$MOCK_CURL_QUEUE_DIR"
    : >"$MOCK_CURL_LOG"
    MOCK_CURL_QUEUE_NEXT=1
}

# queue_curl_response EXIT_CODE [BODY_LINE...] — append one response to the
# mock curl's queue, consumed in the order queued.
queue_curl_response() {
    local exit_code="$1"
    shift
    local file
    file="$MOCK_CURL_QUEUE_DIR/$(printf '%03d' "$MOCK_CURL_QUEUE_NEXT")"
    MOCK_CURL_QUEUE_NEXT=$((MOCK_CURL_QUEUE_NEXT + 1))
    {
        echo "$exit_code"
        printf '%s\n' "$@"
    } >"$file"
}

# curl_call_count — how many curl invocations the mock has recorded so far.
curl_call_count() {
    grep -c '^MOCK_CURL_CALL$' "$MOCK_CURL_LOG" 2>/dev/null || true
}

# nth_curl_call N — print the Nth (1-based) recorded curl invocation's
# arguments, one per line, for assertions.
nth_curl_call() {
    awk -v n="$1" '
        /^MOCK_CURL_CALL$/ { count++; capturing = (count == n); next }
        /^MOCK_CURL_END$/  { capturing = 0; next }
        capturing          { print }
    ' "$MOCK_CURL_LOG"
}

# curl_call_body N — the request body of the Nth recorded curl call, whether
# it was passed as a "-d"/"--data" argument (hook.sh, healthcheck.sh) or
# piped in via "--data @-" (supervise.sh's report_status; see the mock
# curl's MOCK_CURL_STDIN marker). Exact-line matching against "-d"/"--data",
# not a substring grep, since flags like --retry-delay legitimately contain
# "-d". Prints every remaining line, not just the next one: the body is one
# shell word but jq's default pretty-printed output embeds newlines in it.
curl_call_body() {
    local block
    block="$(nth_curl_call "$1")"
    if printf '%s\n' "$block" | grep -qx 'MOCK_CURL_STDIN'; then
        printf '%s\n' "$block" | awk '/^MOCK_CURL_STDIN$/ { found = 1; next } found { print }'
    else
        printf '%s\n' "$block" | awk '$0 == "-d" || $0 == "--data" { found = 1; next } found { print }'
    fi
}

# retain_flag_setup / retain_flag_teardown -- the backend still writes a
# retention flag file at a real, fixed path on the volume it shares with this
# container. hook.sh no longer reads it (cert_pem is forwarded whatever it
# says), and the test that pins that down has to put the flag where a backend
# would. Created/removed per-test rather than left behind, since it is
# outside the repo's own tree.
#
# /var/lib is root-owned, so a plain `mkdir` only works when the suite runs as
# root (true in some sandboxes) or the directory already exists. On CI, whose
# runner has passwordless sudo, fall back to `sudo -n`; anywhere else -- a
# developer's laptop -- skip the test rather than reach for sudo. The
# directory is left world-writable so later touch/rm calls in the test body
# don't each need sudo too. Skipping costs no coverage: hook.sh has no branch
# on the flag, and the flag-absent test runs everywhere.
retain_flag_setup() {
    RETAIN_FLAG=/var/lib/merkleye/retain_certificates
    if [ -d /var/lib/merkleye ] && [ -w /var/lib/merkleye ]; then
        return 0
    fi
    if mkdir -p /var/lib/merkleye 2>/dev/null && chmod 1777 /var/lib/merkleye 2>/dev/null; then
        return 0
    fi
    if [ -n "${CI:-}" ]; then
        sudo -n mkdir -p /var/lib/merkleye && sudo -n chmod 1777 /var/lib/merkleye
        return
    fi
    skip "needs write access to /var/lib/merkleye (run as root, or with CI set and passwordless sudo)"
}

retain_flag_teardown() {
    rm -f /var/lib/merkleye/retain_certificates
}

# fake_certspotter_setup — put the fake certspotter binary on PATH ahead of
# any real one, for supervise.sh integration tests.
fake_certspotter_setup() {
    export PATH="$BATS_TEST_DIRNAME/bin:$PATH"
    export FAKE_CERTSPOTTER_LOG="$BATS_TEST_TMPDIR/certspotter.log"
    : >"$FAKE_CERTSPOTTER_LOG"
}

# wait_until CONDITION_CMD... — poll a condition (e.g. `wait_until test -f
# "$file"`) for up to $WAIT_UNTIL_MAX_ITER * 0.1s (default 50, i.e. 5s)
# before failing, instead of a fixed sleep. supervise.sh runs as a background
# process in integration tests, so its side effects (writing $watchlist,
# calling report_status) happen asynchronously.
wait_until() {
    local waited=0
    local max_iter="${WAIT_UNTIL_MAX_ITER:-50}"
    while ! "$@"; do
        waited=$((waited + 1))
        if [ "$waited" -ge "$max_iter" ]; then
            echo "wait_until: condition never became true: $*" >&2
            return 1
        fi
        sleep 0.1
    done
}
