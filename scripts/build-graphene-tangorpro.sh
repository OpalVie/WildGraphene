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
# WildGraphene: allow the stock (unsigned) YukiZygisk LKM to load by disabling
# kernel module-signature *enforcement*. MODULE_SIG_FORCE can be turned on two
# ways: a Kconfig 'default y' for the symbol (like the HIDE symbol), or an
# explicit CONFIG_MODULE_SIG_FORCE=y line in a defconfig (how GrapheneOS hardens,
# same place the project strips redundant CONFIG_KSU=y). Handle both; neither edit
# fails the build on its own (one of them legitimately matches nothing). The
# resolved-config assert further down is the real gate. KSU stays built-in and
# modules are still signed - they are just no longer *required* to be, so the
# stock YukiZygisk .ko loads without re-signing (re-signing breaks its viola check).
# Print where the symbol is set first, so any miss is diagnosable from the log.
echo "WG: MODULE_SIG_FORCE occurrences in source:"
grep -rn 'MODULE_SIG_FORCE' common/ack \
  --include=Kconfig --include='Kconfig.*' --include='*defconfig*' || true
# (a) flip any Kconfig 'default y' for the symbol to 'default n'
for f in $(grep -rl '^config MODULE_SIG_FORCE$' common/ack || true); do
  sed -i '/^config MODULE_SIG_FORCE$/,/^config /{ s/^\([[:space:]]*\)default y$/\1default n/ }' "$f"
done
# (b) drop any explicit enable from a defconfig; with no 'default y' it resolves
# off, and savedefconfig then omits it too, so the savedefconfig check stays happy.
for f in $(grep -rl '^CONFIG_MODULE_SIG_FORCE=y$' common/ack || true); do
  sed -i '/^CONFIG_MODULE_SIG_FORCE=y$/d' "$f"
done
# WildGraphene: GrapheneOS forces kernel lockdown to 'confidentiality', a SECOND
# gate that blocks loading *unsigned* modules independently of MODULE_SIG_FORCE
# (dmesg: "unsigned module loading is restricted; see man kernel_lockdown.7").
# Both gates must be open for the stock, unmodified YukiZygisk .ko to load - and
# signing it to satisfy lockdown is not an option because that modifies the .ko,
# which YukiZygisk's own viola loader then rejects. So drop the forced lockdown
# mode; the choice falls back to its 'none' default and nothing raises lockdown
# afterwards. This is a deliberate kernel-hardening trade, paired with the
# MODULE_SIG_FORCE change above. Verified boot / AVB, SELinux, CFI and RANDSTRUCT
# are unaffected. Print occurrences; the resolved-config asserts below are the gate.
echo "WG: kernel lockdown force occurrences in source:"
grep -rn 'LOCK_DOWN_KERNEL_FORCE' common/ack \
  --include=Kconfig --include='Kconfig.*' --include='*defconfig*' || true
# (a) if the lockdown choice defaults to a forced mode in Kconfig, make NONE default
for f in $(grep -rl 'default LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY' common/ack || true); do
  sed -i 's/default LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY/default LOCK_DOWN_KERNEL_FORCE_NONE/' "$f"
done
for f in $(grep -rl 'default LOCK_DOWN_KERNEL_FORCE_INTEGRITY' common/ack || true); do
  sed -i 's/default LOCK_DOWN_KERNEL_FORCE_INTEGRITY/default LOCK_DOWN_KERNEL_FORCE_NONE/' "$f"
done
# (b) drop any explicit forced-mode line from a defconfig; the choice then resolves
# to its 'none' default, which savedefconfig omits, so the savedefconfig check stays happy.
for f in $(grep -rl '^CONFIG_LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY=y$' common/ack || true); do
  sed -i '/^CONFIG_LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY=y$/d' "$f"
done
for f in $(grep -rl '^CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y$' common/ack || true); do
  sed -i '/^CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y$/d' "$f"
done
export TMPDIR="${RUNNER_TEMP}"
export KLEAF_REPO_MANIFEST=aosp_manifest.xml
# Kernel and device modules must be built together. Keep the source build,
# CFI, RANDSTRUCT, MODVERSIONS and ABI checks enabled; MODULE_SIG_FORCE is
# intentionally disabled above so the unsigned YukiZygisk LKM can load.
# These default to y in the integrated Kconfig, so they need no gki_defconfig
# entry (which would be redundant and fail the savedefconfig check).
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
for option in ARM64_4K_PAGES CFI_CLANG MODVERSIONS RANDSTRUCT_FULL; do
  grep -qx "CONFIG_${option}=y" "$project_dir/artifacts/gki-resolved.config"
done
# Module-signature enforcement must now be OFF (flipped above) so the stock,
# unsigned YukiZygisk LKM loads. Fail the build here if it somehow resolved on.
! grep -qx 'CONFIG_MODULE_SIG_FORCE=y' "$project_dir/artifacts/gki-resolved.config"
# Kernel lockdown must not be forced into a mode that blocks unsigned modules.
! grep -qx 'CONFIG_LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY=y' "$project_dir/artifacts/gki-resolved.config"
! grep -qx 'CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y' "$project_dir/artifacts/gki-resolved.config"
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
# Confirm the compiled image also dropped module-signature enforcement, so the
# stock unsigned YukiZygisk LKM can be loaded on-device.
! grep -qx 'CONFIG_MODULE_SIG_FORCE=y' "$project_dir/artifacts/device.config"
# Confirm the compiled image also did not end up with lockdown forced on.
! grep -qx 'CONFIG_LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY=y' "$project_dir/artifacts/device.config"
! grep -qx 'CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY=y' "$project_dir/artifacts/device.config"
# Distribution outputs must never include generated private module keys.
tar --exclude='*.pem' --exclude='*.key' --exclude='*.pk8' \
    --exclude='*.p12' --exclude='*.pfx' \
    -czf "$project_dir/artifacts/tangorpro-dist.tar.gz" -C out/tangorpro/dist .
sha256sum "$project_dir/artifacts/tangorpro-dist.tar.gz" > "$project_dir/artifacts/dist-sha256.txt"
echo 'Experimental kernel build complete. No Android OTA signing or flashing performed.'
