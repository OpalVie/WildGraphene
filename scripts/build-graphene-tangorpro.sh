#!/usr/bin/env bash
set -euo pipefail
project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
snapshot="$project_dir/kernel/tangorpro"
build_root="${RUNNER_TEMP:?Run this script on a GitHub-hosted runner}/graphene-kernel-build"
readarray -t pins < <(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["grapheneos_release"]); print(p["wrapper_commit"]); print(p["kernel_commit"])' "$snapshot/provenance.json")
release="${pins[0]}"
wrapper_commit="${pins[1]}"
kernel_commit="${pins[2]}"
if [[ -e "$build_root" && "${WILDGRAPHENE_CANDIDATE_SOURCE:-}" != 1 ]]; then
  echo 'Build directory already exists; refusing to overwrite' >&2; exit 1
fi
mkdir -p "$project_dir/artifacts"
cd "$snapshot"
sha256sum -c SHA256SUMS
cp provenance.json "$project_dir/artifacts/source-provenance.json"
if [[ ! -d "$build_root" ]]; then
  git clone --depth 1 --branch "$release" --no-recurse-submodules \
    https://gitlab.com/grapheneos/kernel_pixel_6.1.git "$build_root"
fi
test "$(git -C "$build_root" rev-parse HEAD)" = "$wrapper_commit"
git -C "$build_root" submodule update --init --depth 1 common/ack
test "$(git -C "$build_root/common/ack" rev-parse HEAD)" = "$kernel_commit"
test -z "$(git -C "$build_root/common/ack" status --porcelain --untracked-files=all)"
git -C "$build_root/common/ack" apply --check "$snapshot/tracked.patch"
git -C "$build_root/common/ack" apply "$snapshot/tracked.patch"
tar -xzf "$snapshot/source-overlay.tar.gz" -C "$build_root/common/ack"
nomount_commit="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("nomount_commit", ""))' "$snapshot/provenance.json")"
if [[ -n "$nomount_commit" ]]; then
  [[ "$nomount_commit" =~ ^[0-9a-f]{40}$ ]]
  kernel="$build_root/common/ack"
  test "$nomount_commit" = dcd77d03e9912f397a586d7da81694d1628f170e
  cp -r "$project_dir/third_party/nomount-2.3.1" "$kernel/fs/nomount"
  printf '\nobj-$(CONFIG_NOMOUNT) += nomount/\n' >> "$kernel/fs/Makefile"
  printf '\nsource "fs/nomount/Kconfig"\n' >> "$kernel/fs/Kconfig"
fi
# WildGraphene sus_unix: hide @jdwp-control from hidden apps and present the
# /proc control nodes so the STOCK adb-hide-susfs module drives the built-in
# SUSFS (no module fork). Pinned component + one net/unix hook applied with
# --check; any context drift stops the build (fail-closed), like tracked.patch.
kernel="$build_root/common/ack"
install -d "$kernel/fs/sus_unix"
for f in sus_unix.c sus_unix.h Kconfig Makefile; do
  install -m644 "$project_dir/third_party/sus-unix/$f" "$kernel/fs/sus_unix/$f"
done
printf '\nobj-$(CONFIG_SUSFS_SUS_UNIX) += sus_unix/\n' >> "$kernel/fs/Makefile"
printf '\nsource "fs/sus_unix/Kconfig"\n' >> "$kernel/fs/Kconfig"
git -C "$kernel" apply --check "$project_dir/third_party/sus-unix/af_unix-connect-hook.patch"
git -C "$kernel" apply "$project_dir/third_party/sus-unix/af_unix-connect-hook.patch"
cd "$build_root"
test -f common/ack/fs/susfs.c
test -f common/ack/include/linux/susfs.h
test -f common/ack/include/linux/susfs_def.h
test -f common/ack/drivers/kernelsu/Kbuild
# WildGraphene: keep ksu/susfs symbols in /proc/kallsyms. KSU_SUSFS_HIDE_KSU_
# SUSFS_SYMBOLS is 'default y' in KernelSU-Next's Kconfig and strips symbols a
# Zygisk implementation needs to resolve. Flip the Kconfig default to n in-source
# rather than editing gki_defconfig: an entry there must match GrapheneOS's
# ordered savedefconfig output, whereas a default-n option simply resolves off
# and stays out of gki_defconfig, leaving savedefconfig unaffected.
hide_kconfigs="$(grep -rl '^config KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS$' common/ack || true)"
test -n "$hide_kconfigs"
for f in $hide_kconfigs; do
  sed -i '/^config KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS$/,/^config /{ s/^\([[:space:]]*\)default y$/\1default n/ }' "$f"
done
# Fail fast (before the long compile) if the default did not actually flip.
grep -rA4 '^config KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS$' common/ack | grep -q 'default n'
export TMPDIR="${RUNNER_TEMP}"
export KLEAF_REPO_MANIFEST=aosp_manifest.xml
# Kernel and device modules must be built together. Keep the source build,
# module signature checks, CFI, RANDSTRUCT and ABI checks enabled.
# Both options default to y in the integrated Kconfig. Explicitly adding
# them to gki_defconfig is redundant and fails the savedefconfig check.
# Verify the resolved configuration before spending time compiling.
tools/bazel build --config=stamp --config=tangorpro \
  --jobs=2 --local_cpu_resources=2 //common/ack:kernel_aarch64_config
config_dir="$(tools/bazel cquery --config=stamp --config=tangorpro \
  --output=files //common/ack:kernel_aarch64_config)"
test -f "$config_dir/.config"
cp "$config_dir/.config" "$project_dir/artifacts/gki-resolved.config"
if [[ -n "$nomount_commit" ]]; then
  grep -Fxq CONFIG_NOMOUNT=y "$project_dir/artifacts/gki-resolved.config"
fi
grep -qx 'CONFIG_KSU=y' "$project_dir/artifacts/gki-resolved.config"
grep -qx 'CONFIG_KSU_SUSFS=y' "$project_dir/artifacts/gki-resolved.config"
# sus_unix depends on KSU_SUSFS and defaults y; confirm it resolved on.
grep -qx 'CONFIG_SUSFS_SUS_UNIX=y' "$project_dir/artifacts/gki-resolved.config"
# ksu/susfs symbols must stay visible in /proc/kallsyms (override applied above).
! grep -qx 'CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y' "$project_dir/artifacts/gki-resolved.config"
for option in ARM64_4K_PAGES CFI_CLANG MODVERSIONS MODULE_SIG_FORCE RANDSTRUCT_FULL; do
  grep -qx "CONFIG_${option}=y" "$project_dir/artifacts/gki-resolved.config"
done
./build_tangorpro.sh --jobs=2 --local_cpu_resources=2
test -d out/tangorpro/dist
sh "$project_dir/.github/scripts/extract-ikconfig" out/tangorpro/dist/Image > "$project_dir/artifacts/device.config"
if [[ -n "$nomount_commit" ]]; then
  grep -Fxq CONFIG_NOMOUNT=y "$project_dir/artifacts/device.config"
fi
# Confirm the compiled image, not just the resolved config, carries sus_unix.
grep -Fxq CONFIG_SUSFS_SUS_UNIX=y "$project_dir/artifacts/device.config"
# Confirm the compiled image also kept ksu/susfs symbols visible in kallsyms.
! grep -qx 'CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y' "$project_dir/artifacts/device.config"
# WildGraphene: bring YukiZygisk's out-of-tree LKM into the signed-module model.
# This kernel is built with MODULE_SIG_FORCE=y and rejects any unsigned module
# ("Key was rejected by service"), which is why KSU-Next (built-in, CONFIG_KSU=y)
# is fine but a bolt-on .ko is not. resolve-yukizygisk.py fuzzy-finds the newest
# all-KMI arm64 zip (so a pruned CI tag or renamed asset never dead-links), we
# fuzzy-extract the android14-6.1 LKM from it, and sign it with the SAME module
# key this build used for its own (prepare-ota-images-verified) modules. No key
# is kept; each build's signed .ko is paired to that build's embedded public key.
#
# Fail-SOFT: the step is isolated so nothing here can fail the kernel/OTA build.
# A signed .ko is emitted ONLY when every stage passes; any failure (resolve/
# download/sha/key/sign) drops partial output, warns, and the build continues
# without the LKM. Correctness stays hard (a bad or unsigned .ko never ships);
# only build-breaking strictness is removed. Each stage is `|| return 1` because
# `set -e` does not apply inside a function used as an `if` condition.
#
# Pin knobs in provenance.json:
#   yukizygisk_zip_url    "latest" (default, fuzzy self-healing) | an explicit https URL (reproducible)
#   yukizygisk_zip_sha256 ""/"any" (accept resolved zip)         | a sha256 (enforced)
#   yukizygisk_zip_url "" turns the whole step off.
yuki_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("yukizygisk_zip_url",""))' "$snapshot/provenance.json")"
yuki_sha="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("yukizygisk_zip_sha256",""))' "$snapshot/provenance.json")"
yuki_ko="$project_dir/artifacts/android14-6.1_yukizygisk.ko"
sign_yuki_lkm() {
  local sign_key sign_x509 sign_tool crypto_dir yuki_zip url ko_in_zip
  sign_key="$(find -L "$build_root" -name signing_key.pem 2>/dev/null | head -1)"
  [ -n "$sign_key" ] || { echo '  no module signing key on disk (pin CONFIG_MODULE_SIG_KEY if kleaf signs in-sandbox)'; return 1; }
  sign_x509="${sign_key%.pem}.x509"; [ -f "$sign_x509" ] || { echo '  no matching .x509'; return 1; }
  # sign-file is compiled into the build output (kleaf: under bazel-out), not the
  # source checkout, so locate it the same way as the key rather than hardcoding.
  sign_tool="$(find -L "$build_root" -type f -name sign-file 2>/dev/null | head -1)"
  if [ -z "$sign_tool" ]; then
    echo '  sign-file tool not found under build tree; sign-file* candidates:'
    find -L "$build_root" -name 'sign-file*' 2>/dev/null | head
    return 1
  fi
  chmod +x "$sign_tool" 2>/dev/null || true
  url="$(YUKI_SPEC="$yuki_url" python3 "$project_dir/scripts/resolve-yukizygisk.py")" || { echo '  could not resolve Yuki zip URL'; return 1; }
  [ -n "$url" ] || { echo '  empty Yuki zip URL'; return 1; }
  yuki_zip="$build_root/yukizygisk.zip"
  curl --fail --location --retry 3 --output "$yuki_zip" "$url" || { echo '  zip download failed'; return 1; }
  if [ -n "$yuki_sha" ] && [ "$yuki_sha" != any ]; then
    printf '%s  %s\n' "$yuki_sha" "$yuki_zip" | sha256sum -c - || { echo '  zip sha256 mismatch'; return 1; }
  fi
  # Fuzzy-match the android14-6.1 LKM inside the all-KMI zip, any folder/name drift.
  ko_in_zip="$(unzip -Z1 "$yuki_zip" | grep -iE '(^|/)android14-6\.1[^/]*\.ko$' | head -1)"
  [ -n "$ko_in_zip" ] || { echo '  android14-6.1 LKM not found in zip'; return 1; }
  unzip -p "$yuki_zip" "$ko_in_zip" > "$yuki_ko" || { echo '  extract failed'; return 1; }
  [ -s "$yuki_ko" ] || { echo '  extracted LKM is empty'; return 1; }
  # The bazel-built sign-file is dynamically linked against libcrypto-host.so,
  # which is not on the loader path when run outside bazel ("error while loading
  # shared libraries: libcrypto-host.so"). Point LD_LIBRARY_PATH at wherever that
  # lib lives in the build tree. Capture stderr + paths so any remaining failure
  # is fully diagnosed in a single build instead of one line per round.
  crypto_dir="$(find -L "$build_root" -name libcrypto-host.so -printf '%h\n' 2>/dev/null | head -1)"
  if ! LD_LIBRARY_PATH="${crypto_dir}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
       "$sign_tool" sha256 "$sign_key" "$sign_x509" "$yuki_ko" 2>/tmp/yuki-signerr; then
    echo '  sign-file failed:'; sed 's/^/    /' /tmp/yuki-signerr 2>/dev/null
    echo "    tool=$sign_tool"
    echo "    key=$sign_key"
    echo "    x509=$sign_x509"
    echo "    libcrypto_dir=${crypto_dir:-<not found>}"
    return 1
  fi
  tail -c 64 "$yuki_ko" | grep -aq 'Module signature appended' || { echo '  no signature appended'; return 1; }
  rm -f "$yuki_zip"
  return 0
}
if [ -z "$yuki_url" ]; then
  echo 'YukiZygisk disabled (yukizygisk_zip_url empty); skipping signed-LKM step.'
elif sign_yuki_lkm; then
  echo "Signed YukiZygisk LKM -> $yuki_ko"
else
  rm -f "$yuki_ko"   # never ship a partial or unsigned .ko
  echo "::warning title=YukiZygisk::signed-LKM step skipped; kernel/OTA build continues without it (check resolve/download/key)." >&2
fi
# Distribution outputs must never include generated private module keys.
tar --exclude='*.pem' --exclude='*.key' --exclude='*.pk8' \
    --exclude='*.p12' --exclude='*.pfx' \
    -czf "$project_dir/artifacts/tangorpro-dist.tar.gz" -C out/tangorpro/dist .
sha256sum "$project_dir/artifacts/tangorpro-dist.tar.gz" > "$project_dir/artifacts/dist-sha256.txt"
echo 'Experimental kernel build complete. No Android OTA signing or flashing performed.'
