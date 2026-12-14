#!/bin/bash
# Build the Rust host for this machine (Linux x86-64 musl for now) and put it,
# with the C runtime files Roc links against, in platform/targets/x64musl/.
#
# The musl runtime (rcrt1.o, libc.a, ...) is copied from a roc-net checkout
# that has fetched and verified it (ROC_NET, default ../roc-net). A fetch of
# our own replaces this once the platform is released.
set -euo pipefail
cd "$(dirname "$0")"

target=x64musl
triple=x86_64-unknown-linux-musl
dest=platform/targets/$target
roc_net=${ROC_NET:-../roc-net}

mkdir -p "$dest"
for f in rcrt1.o libc.a libunwind.a libzigc.a libcompiler_rt.a; do
    if [ ! -f "$dest/$f" ]; then
        src="$roc_net/platform/targets/$target/$f"
        [ -f "$src" ] || { echo "missing $src: build roc-net once (./build.sh there) or set ROC_NET" >&2; exit 1; }
        cp "$src" "$dest/"
    fi
done

cargo build --release --lib --target "$triple"
cp "target/$triple/release/libhost.a" "$dest/"

# Drop debug info and embedded LLVM bitcode, which linking never uses.
tools="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin"
"$tools/llvm-objcopy" --strip-debug --remove-section=.llvmbc --remove-section=.llvmcmd "$dest/libhost.a"
echo "built $dest/libhost.a"
