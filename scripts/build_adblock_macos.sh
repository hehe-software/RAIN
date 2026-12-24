#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="${ROOT}/native/adblock-ffi"
OUT="${ROOT}/native/AdblockFFI.xcframework"
TARGET="aarch64-apple-darwin"

if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not found" >&2
  exit 1
fi

installed="$(rustup target list --installed)"
if ! grep -qx "$TARGET" <<<"$installed"; then
  echo "missing rustup target: ${TARGET}" >&2
  echo "rustup target add ${TARGET}" >&2
  exit 1
fi

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

# Panic locations embed source paths. Remap the Cargo home and this checkout so
# the shipped binary carries no build-machine paths (open-source audit, item 1).
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=${CARGO_HOME_DIR}=/cargo --remap-path-prefix=${ROOT}=/rain"

cd "$CRATE"
cp "$CRATE/module.modulemap" "$CRATE/include/module.modulemap"

# Dual crate-type (staticlib + rlib) makes rustc refuse -C lto. The profile
# still lists lto=true; wrap rustc so the FFI crate emits staticlib-only + LTO.
mkdir -p "$CRATE/target"
WRAPPER="$CRATE/target/rustc-staticlib-lto.sh"
cat > "$WRAPPER" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
rustc="$1"
shift
prev=""
is_ffi=0
for a in "$@"; do
  if [[ "$prev" == "--crate-name" && "$a" == "rain_adblock_ffi" ]]; then
    is_ffi=1
  fi
  prev="$a"
done
if ((is_ffi)); then
  new=()
  skip=0
  for a in "$@"; do
    if ((skip)); then skip=0; continue; fi
    if [[ "$a" == "--crate-type" ]]; then skip=1; continue; fi
    new+=("$a")
  done
  exec "$rustc" "${new[@]}" --crate-type staticlib -C lto
fi
exec "$rustc" "$@"
EOF
chmod +x "$WRAPPER"
export RUSTC_WRAPPER="$WRAPPER"

cargo build --locked --release --target "$TARGET" --lib
unset RUSTC_WRAPPER

rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$CRATE/target/${TARGET}/release/librain_adblock_ffi.a" \
  -headers "$CRATE/include" \
  -output "$OUT"

version="$(
  awk '
    $0 == "name = \"adblock\"" { found=1; next }
    found && $1 == "version" {
      gsub(/"/, "", $3)
      print $3
      exit
    }
  ' "$CRATE/Cargo.lock"
)"
echo "adblock ${version:-unknown}"
echo "xcframework ${OUT}"
