#!/usr/bin/env bash
set -euo pipefail

# Build the fixed OpenMinis/iSH native inputs used by the App build.
# The output is a verified tree, not a package and not an indication that the
# guest has booted. The caller passes the tree to Xcode through ISH_NATIVE_ROOT.

output="${1:?output directory is required}"
openminis_repo="https://github.com/OpenMinis/OpenMinis.git"
openminis_commit="91901db77349579890c2449d607a19e93caf5274"
ish_repo="https://github.com/OpenMinis/ish-arm64.git"
ish_commit="8a61cd5d3a6e226d6a56cfd556123b8658225f69"
ish_branch="master"
source_dir="${RUNNER_TEMP:?RUNNER_TEMP must be set}/openminis"

rm -rf -- "${source_dir:?}"
rm -rf -- "${output:?}"
mkdir -p "$output"

git init "$source_dir"
git -C "$source_dir" remote add origin "$openminis_repo"
echo "fetching OpenMinis $openminis_commit"
git -C "$source_dir" fetch --no-tags --depth=1 origin "$openminis_commit"
git -C "$source_dir" checkout --detach "$openminis_commit"

ish_url="$(git -C "$source_dir" config -f .gitmodules --get submodule.deps/ish.url)"
ish_gitlink="$(git -C "$source_dir" ls-tree "$openminis_commit" deps/ish | awk '{print $3}')"
ish_declared_branch="$(git -C "$source_dir" config -f .gitmodules --get submodule.deps/ish.branch)"
if [[ "$ish_url" != "$ish_repo" || "$ish_gitlink" != "$ish_commit" || "$ish_declared_branch" != "$ish_branch" ]]; then
    echo "iSH pin mismatch: url=$ish_url gitlink=$ish_gitlink branch=$ish_declared_branch" >&2
    exit 1
fi
echo "updating iSH submodule $ish_commit"
git -C "$source_dir" submodule sync --recursive
git -C "$source_dir" submodule update --init --recursive deps/ish
if [[ "$(git -C "$source_dir/deps/ish" rev-parse HEAD)" != "$ish_commit" ]]; then
    echo "iSH checkout mismatch: $(git -C "$source_dir/deps/ish" rev-parse HEAD)" >&2
    exit 1
fi

for required in deps/build_ish.sh deps/build_aot.sh LICENSE THIRD_PARTY_LICENSES.md \
    deps/ish/LICENSE.md deps/ish/LICENSE.IOS deps/ish/.gitmodules; do
    [[ -e "$source_dir/$required" ]] || { echo "missing pinned source: $required" >&2; exit 1; }
done

echo "building iSH static libraries"

llvm_prefix="$(brew --prefix llvm)"
export PATH="$llvm_prefix/bin:$PATH"
(
    cd "$source_dir"
    ./deps/build_ish.sh release
)

libs=("$source_dir"/deps/libs/*.a)
[[ -e "${libs[0]}" ]]
for required in libish.a libish_emu.a libfakefs.a libish_aot.a; do
    [[ -s "$source_dir/deps/libs/$required" ]] || { echo "missing iSH archive: $required" >&2; exit 1; }
done
[[ -s "$source_dir/deps/resources/libvdso.so.elf" ]]
[[ -f "$source_dir/deps/include/ish/ish.h" ]]
for lib in "${libs[@]}"; do
    info="$(lipo -info "$lib")"
    grep -Eq 'arm64([[:space:]]|$)' <<<"$info" || { echo "archive lacks arm64: $lib" >&2; exit 1; }
done

mkdir -p "$output/deps" "$output/provenance"
cp -R "$source_dir/deps/libs" "$output/deps/"
cp -R "$source_dir/deps/include" "$output/deps/"
cp -R "$source_dir/deps/resources" "$output/deps/"
cp "$source_dir/LICENSE" "$output/provenance/OpenMinis-LICENSE"
cp "$source_dir/THIRD_PARTY_LICENSES.md" "$output/provenance/OpenMinis-THIRD_PARTY_LICENSES.md"
cp "$source_dir/.gitmodules" "$output/provenance/OpenMinis.gitmodules"
cp "$source_dir/deps/ish/LICENSE.md" "$output/provenance/ish-LICENSE.md"
cp "$source_dir/deps/ish/LICENSE.IOS" "$output/provenance/ish-LICENSE.IOS"
cp "$source_dir/deps/ish/.gitmodules" "$output/provenance/ish.gitmodules"
git -C "$source_dir/deps/ish" submodule status --recursive > "$output/provenance/ISH-SUBMODULES.txt"

license_root="$output/provenance/ish-source-licenses"
mkdir -p "$license_root"
while IFS= read -r -d '' license; do
    relative="${license#"$source_dir/deps/ish/"}"
    destination="$license_root/$relative"
    mkdir -p "$(dirname "$destination")"
    cp "$license" "$destination"
done < <(
    find "$source_dir/deps/ish" -path '*/.git' -prune -o -type f \(
        -iname 'LICENSE' -o -iname 'LICENSE.*' -o -iname 'LICENSE-*' -o
        -iname 'COPYING' -o -iname 'COPYING.*' -o -iname 'NOTICE' -o -iname 'NOTICE.*'
    \) -print0 | sort -z
)
find "$license_root" -type f -print | sort > "$output/provenance/ISH-LICENSE-FILES.txt"

cat > "$output/provenance/SOURCE-COMMIT.txt" <<EOF
OpenMinis repository: $openminis_repo
OpenMinis commit: $openminis_commit
OpenMinis license: GPL-3.0 (LICENSE)

ish-arm64 repository: $ish_repo
ish-arm64 branch: $ish_branch
ish-arm64 commit: $ish_commit
ish-arm64 license: GPL-3.0 (LICENSE.md); later contributions also GPL-2.0
ish-arm64 iOS terms: LICENSE.IOS

Build entry point: deps/build_ish.sh release
AOT entry point: deps/build_aot.sh
Rootfs overlay: deps/resources/RootfsPatch.bundle
EOF
(
    cd "$output"
    find . -type f -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS
)
echo "verified iSH native tree: $output"
