# Run `just` to list recipes.
set positional-arguments

# Roc 0.1.0's default build (--opt=speed), like RC2's, miscompiles some programs (see
# roc-net's tests/specialization_bug), so build with --opt=size for now.
roc_build_opt := "--opt=size"
# Roc itself: `.tools/bin/roc` (0.1.0, first on the PATH below), the glue source next to it.
roc_glue := env("ROC_GLUE", ".tools/roc-source-0.1.0/src/glue/src/RustGlue.roc")

# Agents run the malachi built by `just malachi` when there is one.
export PATH := justfile_directory() + "/.tools/bin:" + env("PATH")
malachi_rev := env("MALACHI_REV", "origin/main")
# The viewer's port for `just tailnet`; not legion's 7070, so both can be shared at once.
port := env("MALACHI_ROC_PORT", "7777")

default:
    @just --list

# Build malachi at MALACHI_REV (default origin/main) from ../malachi into .tools/bin,
# without touching that checkout
malachi:
    rm -rf .tools/malachi-src && mkdir -p .tools/malachi-src .tools/bin
    git -C ../malachi archive {{malachi_rev}} | tar -x -C .tools/malachi-src
    cd .tools/malachi-src && go build -trimpath -ldflags "-X github.com/ddombrow/malachi/coding.Version=$(git -C ../../../malachi describe --tags --always {{malachi_rev}})" -o ../bin/malachi ./cmd/malachi
    .tools/bin/malachi -version

# Build the Rust host into platform/targets/
build:
    ./build.sh

# Regenerate src/roc_platform_abi.rs after changing platform/Host.roc
glue:
    roc glue {{roc_glue}} ./src/ platform/main.roc

# Type-check every example
check:
    for f in examples/*/main.roc apps/*/main.roc; do roc check "$f" || exit 1; done

# Build the host, then build and run an example: just run fan_out opencode-go/claude-haiku-5-5
run example *args: build
    roc build {{roc_build_opt}} --output=examples/{{example}}/main examples/{{example}}/main.roc
    shift && ./examples/{{example}}/main "$@"

# Replay a finished run in the viewer: just view [runs/<run>] [address]   (default: the latest run, on localhost)
view run="" addr=env("MALACHI_ROC_VIEWER_ADDR", "127.0.0.1:7777"): build
    roc build {{roc_build_opt}} --output=tools/view/main tools/view/main.roc
    ./tools/view/main {{ if run == "" { `ls -d runs/*/ | tail -1` } else { run } }} {{addr}}

# Run the Roc tests (the viewer UI and JSON values, and legion's pipeline, journal, model and answers)
test:
    roc test platform/Ui.roc
    roc test platform/JsonValue.roc
    roc test platform/Html.roc
    roc test platform/Datastar.roc
    roc test apps/legion/Journal.roc
    roc test apps/legion/Workflow.roc
    roc test apps/legion/Pipeline.roc
    roc test apps/legion/Legion.roc
    roc test apps/legion/Answers.roc
    roc test apps/legion/Profiles.roc
    roc test apps/legion/Pages.roc
    roc test apps/legion/Roles.roc
    roc test apps/legion/Limits.roc
    roc test apps/legion/Gate.roc
    roc test apps/legion/Bench.roc
    roc test apps/legion/Chases.roc

# legion end to end, with tools/fake-malachi playing the agents: scripted work
# orders on throwaway repositories (tools/fake-malachi/tests/legion.rs), no model.
# KEEP_E2E=1 keeps each test's directory.
e2e *args: build
    mkdir -p target/e2e
    roc build {{roc_build_opt}} --output=target/e2e/legion apps/legion/main.roc
    LEGION=$PWD/target/e2e/legion cargo test -q -p fake_malachi -- {{args}}

# Build and run the legion port: just legion show | new "request" | decide 1 approve ...
legion *args: build
    roc build {{roc_build_opt}} --output=apps/legion/legion apps/legion/main.roc
    ./apps/legion/legion "$@"

# Usage: just tailnet --model=opencode-go/claude-haiku-5-5   (port: MALACHI_ROC_PORT, default 7777)
# Run legion with its viewer on the tailnet only (HTTPS via tailscale serve, else plain HTTP on the tailnet address)
tailnet *args: build
    #!/usr/bin/env bash
    set -euo pipefail
    roc build {{roc_build_opt}} --output=apps/legion/legion apps/legion/main.roc
    if tailscale serve --bg --https={{port}} http://127.0.0.1:{{port}}; then
        addr=127.0.0.1:{{port}}
        echo "shared over HTTPS: https://$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))'):{{port}}/"
    else
        # tailscale serve needs root when the serve config already holds a
        # path or Unix socket share; binding to the tailnet address does not.
        ip=$(tailscale ip -4)
        addr=$ip:{{port}}
        echo "tailscale serve refused (above): serving plain HTTP on the tailnet address instead (tailnet only; WireGuard encrypts it)"
        echo "open http://$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))'):{{port}}/ or http://$ip:{{port}}/"
    fi
    exec ./apps/legion/legion run --viewer="$addr" "$@"

# Stop sharing the viewer with the tailnet.
untailnet:
    tailscale serve --https={{port}} off
