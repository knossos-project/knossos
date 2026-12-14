#!/bin/bash
# Builds KNOSSOS.app on macOS with the dependencies from ci/build_macos_deps.sh
# and bundles Qt and Python into it.
set -euxo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=ci/macos_env.sh
source "${SCRIPT_DIR}/macos_env.sh"

cd "${APPVEYOR_BUILD_FOLDER}" && cd ..
# Build KNOSSOS
mkdir -p knossos-build && cd knossos-build
time cmake ../knossos "${CMAKE_COMMON[@]}" -DCMAKE_CXX_FLAGS=-Wno-deprecated-declarations
time ninja

# OS X housekeeping
# no `rm -rf KNOSSOS.app` before: the file system is case-insensitive, it would delete knossos.app
mv knossos.app KNOSSOS.app
# -libpath: KNOSSOS only has @executable_path/../Frameworks as rpath, so macdeployqt
# needs to be told where the @rpath/Qt*.framework libraries come from
time macdeployqt KNOSSOS.app -libpath="${QT_PREFIX}/lib"

# Python: bundle the whole framework version (standard library, requests, …)
# Possible improvement: the python.org framework is universal2 (x86_64 + arm64), KNOSSOS is
# x86_64 only. Dropping the arm64 parts (e.g. `ditto --arch x86_64` instead of rsync, or
# `lipo -thin x86_64` on the Mach-O files) would make the app noticeably smaller (zip ~155 MB).
# Leaving out unused parts like tkinter/idlelib (Tcl/Tk frameworks) would help as well.
FRAMEWORKS=KNOSSOS.app/Contents/Frameworks
mkdir -p "${FRAMEWORKS}/Python.framework/Versions"
rm -rf "${FRAMEWORKS}/Python.framework/Versions/${PYTHON_MINOR}" # macdeployqt may have copied parts of it
time rsync -a --exclude "lib/python${PYTHON_MINOR}/test" "${PYTHON_FRAMEWORK}" "${FRAMEWORKS}/Python.framework/Versions/"

# macdeployqt reports "ERROR: no file at /Library/lib/Python.framework/…" before this: it cannot
# resolve the python.org framework, but deploys everything else, Python is copied here instead.
# Everything from python.org refers to its libraries with absolute /Library/Frameworks/… paths
# (KNOSSOS → Python, _ssl → libssl, …). Point all of them into the app bundle via @rpath:
# KNOSSOS has @executable_path/../Frameworks as rpath, which dyld also uses for libraries
# loaded by it, and @rpath/… is shorter than the old path, so it always fits into the binary.
OLD_PREFIX=${PYTHON_FRAMEWORK}/
NEW_PREFIX=@rpath/Python.framework/Versions/${PYTHON_MINOR}/
set +x # thousands of files, keep the log readable
python_refs() { # file → absolute python.org paths it refers to (all architectures, unique)
    otool -L "$1" | grep -F "${OLD_PREFIX}" | awk '{print $1}' | sort -u || true
}
# list the Mach-O files first, so nothing in the loop below can interfere with the listing
# Possible improvement: running `file` on every file takes 3–4 minutes (thousands of files in
# the Python framework); only checking *.so, *.dylib and files without extension in bin/,
# Frameworks/ and MacOS/ would be much faster.
MACHO_LIST=$(mktemp)
find KNOSSOS.app -type f -print0 | while IFS= read -r -d '' f; do
    if file -b "${f}" | grep -q 'Mach-O'; then echo "${f}"; fi
done > "${MACHO_LIST}"
echo "checking $(wc -l < "${MACHO_LIST}" | tr -d ' ') Mach-O files for references to ${OLD_PREFIX}"
changed=0
while IFS= read -r file <&3; do
    args=()
    while IFS= read -r dep; do
        [ -n "${dep}" ] && args+=(-change "${dep}" "${NEW_PREFIX}${dep#"${OLD_PREFIX}"}")
    done < <(python_refs "${file}")
    id=$(otool -D "${file}" | grep -F "${OLD_PREFIX}" | head -1 || true)
    if [ -n "${id}" ]; then
        args+=(-id "${NEW_PREFIX}${id#"${OLD_PREFIX}"}")
    fi
    if (( ${#args[@]} )); then
        echo "  ${file}"
        chmod u+w "${file}"
        install_name_tool "${args[@]}" "${file}" </dev/null
        # install_name_tool invalidates signatures; not required for x86_64, so only warn.
        # Signing single files fails for the main executable and Tcl/Tk (codesign treats them as
        # part of a bundle with unsigned subcomponents). Possible improvement: after the loop,
        # sign the whole app ad hoc once, e.g. `codesign --force --deep --sign - KNOSSOS.app`
        # (or with a real Developer ID, which would also allow notarization).
        codesign --force --sign - "${file}" </dev/null || echo "  !!! could not re-sign ${file}"
        changed=$(( changed + 1 ))
    fi
done 3< "${MACHO_LIST}"
echo "rewrote Python library references in ${changed} files"
# check: nothing may refer to the python.org installation any more
left=0
while IFS= read -r file <&3; do
    if [ -n "$(python_refs "${file}")" ]; then echo "!!! ${file} still refers to ${OLD_PREFIX}"; left=1; fi
done 3< "${MACHO_LIST}"
rm "${MACHO_LIST}"
(( left == 0 ))
set -x

# Deployment
time zip -rq "${APPVEYOR_BUILD_FOLDER}/macos.KNOSSOS.nightly.app.zip" KNOSSOS.app
cp -v "${APPVEYOR_BUILD_FOLDER}/macos.KNOSSOS.nightly.app.zip" "${APPVEYOR_BUILD_FOLDER}/macos.${APPVEYOR_REPO_BRANCH2}-KNOSSOS.nightly.app.zip"
