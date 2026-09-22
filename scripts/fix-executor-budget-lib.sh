#!/usr/bin/env bash
#
# fix-executor-budget-lib.sh — context-size guard for the fix-executor model
# call (gm-au1pnl).
#
# WHY THIS EXISTS
#   run_fix_executor (commands/run-pr.sh) assembles its model input from the
#   prompt + fix plan + review summary + the FULL original PR diff. On a
#   huge-diff PR that input can exceed the model's context window. The call
#   then fails with:
#       API Error: 400 request (278536 tokens) exceeds the available context
#       size (262144 tokens)
#   recorded as fix-executor.json status=model_failed. The call is wasted —
#   and worse, the orchestrator's retry ladder (deep-review + a second
#   fix-executor on the SAME oversized diff) burns two or three more doomed
#   calls. This is one root of the "executor failed twice" human-holds
#   (parent bead gm-3sgjssy). We refuse fast, before the call, and route the
#   PR to a human hold instead.
#
#   The fix-executor invokes `claude-fallback` with CLAUDE_FALLBACK_MODE=local
#   by default, so the binding context is the LOCAL fallback model's window
#   (262144 tokens in the observed incident), NOT Claude's larger window. The
#   default ctx below reflects that worst case.
#
# TOKEN ESTIMATION
#   We have only the assembled byte count (wc -c) at guard time, not a real
#   tokenizer. We estimate tokens = bytes / BYTES_PER_TOKEN. Code is token-
#   dense (lots of short symbols), so a SMALL bytes-per-token value
#   over-estimates the token count for a given byte count and trips the guard
#   EARLIER — deliberately conservative, since a false "too large" costs only
#   a human hold while a false "fits" costs a wasted 400 + retries. The
#   observed incident (278536 tokens) calibrates well at ~3 bytes/token for
#   diff-heavy input, which is the default.
#
# CONFIG (all env, all with defaults — override per-invocation or per-repo):
#   GC_MPR_FIX_EXECUTOR_CTX_TOKENS             model context window (default 262144)
#   GC_MPR_FIX_EXECUTOR_OUTPUT_HEADROOM_TOKENS tokens reserved for the model's
#                                              own output + overhead (default 49152)
#   GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS       hard input ceiling; default is
#                                              ctx - headroom. Set directly to
#                                              bypass the ctx/headroom math.
#   GC_MPR_FIX_EXECUTOR_BYTES_PER_TOKEN        bytes-per-token proxy (default 3)
#
# This lib is sourced by commands/run-pr.sh and exercised directly by
# tests/test-fix-executor-budget.sh (no orchestrator run needed).

fix_executor_ctx_tokens() {
    echo "${GC_MPR_FIX_EXECUTOR_CTX_TOKENS:-262144}"
}

fix_executor_output_headroom_tokens() {
    echo "${GC_MPR_FIX_EXECUTOR_OUTPUT_HEADROOM_TOKENS:-49152}"
}

fix_executor_bytes_per_token() {
    local bpt="${GC_MPR_FIX_EXECUTOR_BYTES_PER_TOKEN:-3}"
    # Guard against a zero/blank override that would divide-by-zero below.
    [[ "$bpt" =~ ^[0-9]+$ ]] && (( bpt > 0 )) || bpt=3
    echo "$bpt"
}

# Input token ceiling: explicit override, else ctx - output headroom.
fix_executor_max_input_tokens() {
    if [[ -n "${GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS:-}" ]]; then
        echo "$GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS"
        return 0
    fi
    echo $(( $(fix_executor_ctx_tokens) - $(fix_executor_output_headroom_tokens) ))
}

# Estimate tokens from a byte count (integer division).
fix_executor_est_tokens() {
    local bytes="${1:-0}" bpt
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    bpt="$(fix_executor_bytes_per_token)"
    echo $(( bytes / bpt ))
}

# Predicate: is an input of $1 bytes too large for the fix-executor model call?
# Returns 0 (true) when over the ceiling, 1 (false) when it fits.
fix_executor_input_too_large() {
    local bytes="${1:-0}" est max
    est="$(fix_executor_est_tokens "$bytes")"
    max="$(fix_executor_max_input_tokens)"
    if (( est > max )); then
        return 0
    fi
    return 1
}

# Human-readable escalation detail for an oversized input of $1 bytes. Used as
# the human-hold reason so the operator sees exactly why and by how much.
fix_executor_too_large_detail() {
    local bytes="${1:-0}" est max
    est="$(fix_executor_est_tokens "$bytes")"
    max="$(fix_executor_max_input_tokens)"
    printf 'fix-executor input too large for the model context: ~%s tokens (%s bytes at ~%s B/tok) exceeds the input budget of %s tokens (model ctx %s − %s output headroom). Skipped the model call to avoid a 400 + doomed retries (gm-au1pnl).' \
        "$est" "$bytes" "$(fix_executor_bytes_per_token)" \
        "$max" "$(fix_executor_ctx_tokens)" "$(fix_executor_output_headroom_tokens)"
}
