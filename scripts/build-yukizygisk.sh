#!/usr/bin/env bash
# Builds YukiZygisk from pinned source for the exact kernel this CI run compiled.
#
# Yuki's released kernel module cannot load here, by design: this kernel accepts
# only modules signed with its own one-time key, and its randomized structure
# layout only fits modules compiled with the same seed. So the module is compiled
# against this kernel and signed with this kernel's key, and the package uses
# Yuki's own development signing with a key that exists only during this run.
# No kernel protection is relaxed.
#
# Runs last and writes only to its own directories. If anything here fails, the
# kernel and the OTA from the same run are already saved and are not affected.
set -euo pipefail
umask 022
project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
build_root="${RUNNER_TEMP:?Run this script on a GitHub-hosted runner}/graphene-kernel-build"
ack="$build_root/common/ack"
dist="$build_root/out/tangorpro/dist"
# Read back out of the compiled kernel image, so it is the config that shipped.
config="$project_dir/artifacts/device.config"
checker="$project_dir/scripts/check-yukizygisk-module.py"
work="$RUNNER_TEMP/yukizygisk"
output="$project_dir/yuki-output"
kmi=android14-6.1
kmi_id=5

step() { printf '\n== %s\n' "$*"; }
die() { printf 'YukiZygisk build stopped: %s\n' "$*" >&2; exit 1; }
trap 'printf "YukiZygisk build stopped at line %s. The kernel and OTA are not affected.\n" "$LINENO" >&2' ERR
pin() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' \
    "$project_dir/third_party/yukizygisk/pin.json" "$1"
}
setting() { sed -n "s/^CONFIG_$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}\$/\1/p" "$config"; }

rm -rf "$work"
mkdir -p "$work" "$output"

step 'Finding the files this kernel was built from'
test -s "$dist/Image" || die "no kernel image in $dist"
test -s "$config" || die 'no kernel config was extracted from the image'
find -L "$build_root" -type f -size +0 \
  \( -name signing_key.pem -o -name vmlinux.symvers -o -name Module.symvers \) \
  2>/dev/null > "$work/found.txt" || true
grep '/signing_key\.pem$' "$work/found.txt" > "$work/keys.txt" || die 'no module signing key was left on disk'
{ grep '/vmlinux\.symvers$' "$work/found.txt" || true
  grep '/Module\.symvers$' "$work/found.txt" || true; } > "$work/symvers.txt"
module_key="$(python3 "$checker" pick-key --image "$dist/Image" \
  --candidates "$work/keys.txt" --certificate "$work/module-certificate.der")"
symvers="$(python3 "$checker" pick-symvers --dist "$dist" --candidates "$work/symvers.txt")"
compiler="$(setting CC_VERSION_TEXT)"
clang=
while read -r candidate; do
  version="$("$candidate" --version 2>/dev/null | sed -n 1p || true)"
  if [[ "$version" == "$compiler" ]]; then
    clang="$candidate"
    break
  fi
  printf 'compiler %s: is %s\n' "$candidate" "${version:-not usable}"
done < <(find -L "$build_root/prebuilts" "$build_root" -path '*/bin/clang' 2>/dev/null || true)
[[ -n "$clang" ]] || die "cannot find the compiler this kernel used: $compiler"
banner="$(grep -aom1 'Linux version [[:print:]]* SMP PREEMPT [[:print:]]*' "$dist/Image" | sed -n 1p)"
kernel_release="$(awk '{print $3}' <<< "$banner")"
kernel_date="${banner##* SMP PREEMPT }"
[[ -n "$kernel_release" && -n "$kernel_date" ]] || die 'cannot read the kernel version banner'
printf 'kernel:   %s\nbuilt:    %s\ncompiler: %s\nsymvers:  %s\n' \
  "$kernel_release" "$kernel_date" "$compiler" "$symvers"

step 'Preparing a matching tree for external modules'
kernel_out="$work/kernel"
mkdir -p "$kernel_out"
cp "$config" "$kernel_out/.config"
# Export trimming only affects what the kernel itself exports, and its symbol list
# lives inside the Kleaf sandbox. The real exports come from symvers below.
"$ack/scripts/config" --file "$kernel_out/.config" \
  --disable TRIM_UNUSED_KSYMS --undefine UNUSED_KSYMS_WHITELIST
# Kconfig records pahole's version, and that decides whether struct module has BTF
# fields. Report the version the kernel recorded; nothing here runs pahole itself.
recorded="$(setting PAHOLE_VERSION)"
pahole="$work/pahole"
if [[ "$recorded" =~ ^[1-9][0-9][0-9]$ ]]; then
  printf '#!/bin/sh\necho v%s.%s\n' "${recorded%??}" "${recorded#?}" > "$pahole"
  chmod 0755 "$pahole"
fi
export PATH="${clang%/*}:$PATH"
# The layout seed is derived from this date, so it has to be the kernel's own.
export KBUILD_BUILD_TIMESTAMP="$kernel_date" KBUILD_BUILD_USER=build-user KBUILD_BUILD_HOST=build-host
make_args=(ARCH=arm64 LLVM=1 HOSTCC=gcc HOSTCXX=g++ PAHOLE="$pahole" KCFLAGS=-D__ANDROID_COMMON_KERNEL__)
make -s -C "$ack" O="$kernel_out" "${make_args[@]}" olddefconfig
# Compare every enabled option ("not set" and not listed mean the same). Leave out
# probes of the build machine and the export trimming switched off above: none of
# them changes generated module code.
relevant() {
  grep '^CONFIG_' "$1" |
    grep -vE '^CONFIG_(CC_CAN_LINK|CC_CAN_LINK_STATIC|RUST_IS_AVAILABLE|TRIM_UNUSED_KSYMS|UNUSED_KSYMS_WHITELIST)=' |
    LC_ALL=C sort
}
diff <(relevant "$config") <(relevant "$kernel_out/.config") ||
  die 'the module tree resolved to a different kernel config (differences above)'
make -s -C "$ack" O="$kernel_out" "${make_args[@]}" -j"$(nproc)" modules_prepare
# Building any SELinux object also generates the SELinux headers the module includes.
make -s -C "$ack" O="$kernel_out" "${make_args[@]}" security/selinux/avc.o
test -s "$kernel_out/security/selinux/flask.h"
cp "$symvers" "$kernel_out/Module.symvers"
printf '%s\n' "$kernel_release" > "$kernel_out/include/config/kernel.release"
printf '#define UTS_RELEASE "%s"\n' "$kernel_release" > "$kernel_out/include/generated/utsrelease.h"

step "Fetching YukiZygisk $(pin version)"
commit="$(pin commit)"
yuki="$work/source"
git clone --quiet --no-checkout https://github.com/Rouyashiki/YukiZygisk "$yuki"
git -C "$yuki" -c advice.detachedHead=false checkout --quiet --detach "$commit"
git -C "$yuki" submodule --quiet update --init --recursive --depth 1
curl --fail --silent --show-error --location --retry 3 \
  --output "$work/release.zip" "$(pin release_zip_url)"
printf '%s  %s\n' "$(pin release_zip_sha256)" "$work/release.zip" | sha256sum --check
# Same commit's published web interface, so CI runs no npm packages next to the
# module signing key.
unzip -q "$work/release.zip" 'webroot/*' -x '*.sha256' -d "$work/release"
mkdir -p "$yuki/build"
cp -R "$work/release/webroot" "$yuki/build/webui"
# Yuki's own feed would offer builds this kernel rejects.
sed -i '/^updateJson=/d' "$yuki/module/module.prop"

step 'Fetching the Android NDK'
curl --fail --silent --show-error --location --retry 3 --output "$work/ndk.zip" "$(pin ndk_url)"
printf '%s  %s\n' "$(pin ndk_sha1)" "$work/ndk.zip" | sha1sum --check
unzip -q "$work/ndk.zip" -d "$work/ndk"
rm -f "$work/ndk.zip"
ndk="$(echo "$work"/ndk/android-ndk-*)"
grep -qx "Pkg.Revision *= *$(pin ndk_revision)" "$ndk/source.properties" || die 'unexpected NDK revision'
missing=()
command -v ninja >/dev/null || missing+=(ninja-build)
python3 -c 'import ensurepip' 2>/dev/null || missing+=(python3-venv)
[[ "${#missing[@]}" == 0 ]] || sudo apt-get install -y "${missing[@]}"

step 'Creating a one-time package signing key'
python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install --quiet --disable-pip-version-check -r "$yuki/tools/requirements-viola.txt"
export GNUPGHOME="$work/gnupg"
trap 'gpgconf --kill gpg-agent >/dev/null 2>&1 || true; rm -rf -- "$GNUPGHOME"' EXIT
mkdir -m 0700 "$GNUPGHOME"
fingerprints() { gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10}'; }
new_key=(gpg --batch --quiet --pinentry-mode loopback --passphrase '')
"${new_key[@]}" --quick-generate-key 'WildGraphene one-time build key' nistp521 cert never
primary="$(fingerprints | sed -n 1p)"
"${new_key[@]}" --quick-add-key "$primary" nistp521/sign sign never
signer="$(fingerprints | sed -n 2p)"
[[ "$signer" =~ ^[0-9A-F]{40}$ ]] || die 'could not create the signing subkey'
yuki_build() {
  (cd "$yuki" && ANDROID_NDK="$ndk" VIOLA_PYTHON="$work/venv/bin/python" \
    ./build.sh "$1" -k "$kmi" --viola-profile dev --viola-key "$signer" "${@:2}")
}

step 'Building the verifier the kernel module will trust'
yuki_build viola

step 'Building and signing the kernel module'
module_source="$work/module"
mkdir -p "$module_source/build"
cp -a "$yuki/kernel" "$yuki/shared" "$yuki/uapi" "$module_source/"
cp -a "$yuki/build/viola" "$module_source/build/"
make -C "$module_source/kernel" -j"$(nproc)" KDIR="$kernel_out" VIOLA_KMI_ID="$kmi_id" "${make_args[@]}"
module="$yuki/build/out/lkm/${kmi}_yukizygisk.ko"
mkdir -p "${module%/*}"
cp "$module_source/kernel/yukizygisk.ko" "$module"
llvm-strip -d "$module"
"$kernel_out/scripts/sign-file" "$(setting MODULE_SIG_HASH)" "$module_key" "$work/module-certificate.der" "$module"
python3 "$checker" check --dist "$dist" --image "$dist/Image" --symvers "$symvers" --module "$module"

step 'Building and signing the package'
yuki_build package --skip-viola --skip-kernel --skip-webui
packages=("$yuki"/build/out/YukiZygisk-*.zip)
[[ "${#packages[@]}" == 1 && -s "${packages[0]}" ]] || die 'expected exactly one package'
# The package must carry the module that was just checked, byte for byte.
unzip -p "${packages[0]}" "lkm/${kmi}_yukizygisk.ko" | cmp - "$module"
release="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["grapheneos_release"])' \
  "$project_dir/artifacts/source-provenance.json")"
name="YukiZygisk-$(pin version)-tangorpro-$release-r${GITHUB_RUN_ID:-local}.zip"
cp "${packages[0]}" "$output/$name"
(cd "$output" && sha256sum "$name" > SHA256SUMS)
step "Done: $name"
