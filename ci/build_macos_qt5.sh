#!/bin/bash
# Build the Qt 5 modules KNOSSOS and PythonQt (QtAll) need, without Homebrew,
# and package them as a relocatable tarball.
#
# The build is resumable across several CI runs: progress is kept as assets of
# the GitHub release ${RELEASE_TAG}:
#   <package>-state.txt        which modules are done
#   <package>.tar.gz           the Qt installation with all finished modules
#   <package>-build-times.txt  timings of all runs
# Each run downloads them (public, no token), skips finished modules and builds the
# next ones. The script itself uploads nothing: it puts the new files into
# APPVEYOR_BUILD_FOLDER, and the job’s artifacts + GitHub deployment upload them
# (see .appveyor.yml), so the token stays with AppVeyor.
# Only finished modules are packed: a module that is not done before the deadline
# starts from scratch in the next run, so every single module has to fit into one
# run. Once everything is built, <package>.tar.gz is the finished Qt.
# The package also contains its own module list (${MODULES_FILE_NAME}), which is
# what counts when continuing, in case the uploads of a run were incomplete.
#
# Exit status: 0 when the run made progress or stopped in time (the deployment
# only runs for successful jobs), 1 on real errors.
# With QT5_CHECK_ONLY=1 it only checks whether Qt is complete (0) or not (1).
set -uo pipefail

QT_VERSION=${QT_VERSION:-5.15.19}
QT_MODULES=${QT_MODULES:-"qtbase qtsvg qtxmlpatterns qtdeclarative qtmultimedia qttools"}
# minutes after script start at which the build is stopped to leave time for packing and uploading the finished modules
# (AppVeyor’s limit is 60 minutes for the whole job)
DEADLINE_MINUTES=${DEADLINE_MINUTES:-50}
JOBS=${JOBS:-$(( $(sysctl -n hw.ncpu) + 1 ))}
RELEASE_TAG=${RELEASE_TAG:-qt5-macos-build}
REPO=${APPVEYOR_REPO_NAME:-knossos-project/knossos}
QT5_CHECK_ONLY=${QT5_CHECK_ONLY:-0}

BASEDIR=$HOME/qt5-build
QT_PREFIX=${BASEDIR}/Qt/${QT_VERSION}/clang_64
WORKDIR=${BASEDIR}/src
OUTDIR=${APPVEYOR_BUILD_FOLDER:-$PWD}
PACKAGE=qt-${QT_VERSION}-macos-$(uname -m)
# working copies; finish() puts the results into OUTDIR for the artifacts
STATE_FILE=${WORKDIR}/${PACKAGE}-state.txt
TIMES_FILE=${WORKDIR}/${PACKAGE}-build-times.txt
INSTALL_TARBALL=${WORKDIR}/${PACKAGE}.tar.gz
MODULES_FILE_NAME=.knossos-ci-modules
MODULES_FILE=${QT_PREFIX}/${MODULES_FILE_NAME}
DEADLINE=$(( DEADLINE_MINUTES * 60 ))
QT_URL=https://download.qt.io/archive/qt/${QT_VERSION%.*}/${QT_VERSION}/submodules

set -m # background jobs get their own process group, so the watchdog can stop make with all its children

log_time() {
    printf '%-16s %s\n' "$1" "$2" | tee -a "${TIMES_FILE}"
}

fmt() {
    printf '%dm%02ds' $(( $1 / 60 )) $(( $1 % 60 ))
}

contains() { # contains "list" word
    [[ " $1 " == *" $2 "* ]]
}

# runs "$@" and stops it when the deadline is reached; returns 124 on deadline
run_until_deadline() {
    "$@" &
    local pid=$!
    while kill -0 ${pid} 2>/dev/null; do
        if (( SECONDS > DEADLINE )); then
            echo "!!! deadline of ${DEADLINE_MINUTES} minutes reached, stopping: $*"
            kill -TERM -- -${pid} 2>/dev/null
            sleep 5
            kill -KILL -- -${pid} 2>/dev/null
            wait ${pid} 2>/dev/null
            return 124
        fi
        sleep 10
    done
    wait ${pid}
}

# ----- GitHub release (downloads only) -----
# shellcheck source=ci/github_release.sh
source "$(cd "$(dirname "$0")" && pwd)/github_release.sh"

# ----- state -----

DONE_MODULES=""

write_state() {
    {
        echo "QT_VERSION=${QT_VERSION}"
        echo "DONE_MODULES=${DONE_MODULES}"
    } > "${STATE_FILE}"
}

read_state() {
    if ! download_asset "${PACKAGE}-state.txt" "${STATE_FILE}"; then
        echo "no previous state found, starting from scratch"
        return
    fi
    cat "${STATE_FILE}"
    # parse instead of sourcing
    DONE_MODULES=$(sed -n 's/^DONE_MODULES=//p' "${STATE_FILE}")
    download_asset "${PACKAGE}-build-times.txt" "${TIMES_FILE}" || : > "${TIMES_FILE}"
}

restore_state() {
    if [ -z "${DONE_MODULES}" ]; then
        return
    fi
    if ! download_asset "${PACKAGE}.tar.gz" "${INSTALL_TARBALL}"; then
        echo "!!! ${PACKAGE}.tar.gz is missing although the state lists ${DONE_MODULES}, starting from scratch"
        DONE_MODULES=""
        return
    fi
    tar -C "${BASEDIR}" -xzf "${INSTALL_TARBALL}" || exit 1
    rm "${INSTALL_TARBALL}"
    # the package knows what it contains; this wins over the state file
    # (packages from before the module list existed: trust the state file)
    if [ ! -f "${MODULES_FILE}" ]; then
        echo "restored finished modules: ${DONE_MODULES} (package without module list)"
        return
    fi
    local packed
    packed=$(cat "${MODULES_FILE}")
    if [ "${packed}" != "${DONE_MODULES}" ]; then
        echo "!!! state file lists '${DONE_MODULES}', the package contains '${packed}', using the package"
        DONE_MODULES=${packed}
    fi
    echo "restored finished modules: ${DONE_MODULES:-none}"
}

# puts the results into OUTDIR (picked up as artifacts and deployed to the release), then exits
finish() { # exit_status note
    local status=$1 note=$2
    log_time "run total" "$(fmt ${SECONDS}) (${note})"
    write_state

    if [ "${status}" = 0 ]; then
        if [ "${DONE_MODULES}" != "${DONE_AT_START}" ]; then
            echo "${DONE_MODULES}" > "${MODULES_FILE}"
            # gzip -1: packing time counts against the job time limit
            tar -C "${BASEDIR}" -cf - Qt | gzip -1 > "${OUTDIR}/${PACKAGE}.tar.gz"
            ls -lh "${OUTDIR}/${PACKAGE}.tar.gz"
        fi
        cp "${STATE_FILE}" "${TIMES_FILE}" "${OUTDIR}/"
    else
        echo "!!! failed, nothing is uploaded"
    fi
    echo "===== timings ====="
    cat "${TIMES_FILE}"
    exit "${status}"
}

# ----- main -----

mkdir -p "${WORKDIR}" "${QT_PREFIX}" "${BASEDIR}/bin"
: > "${TIMES_FILE}"
echo "Qt ${QT_VERSION}, modules: ${QT_MODULES}, ${JOBS} make jobs, deadline ${DEADLINE_MINUTES} min, release ${REPO}@${RELEASE_TAG}"
sw_vers
xcodebuild -version || true

remaining_modules() {
    local module result=""
    for module in ${QT_MODULES}; do
        contains "${DONE_MODULES}" "${module}" || result="${result} ${module}"
    done
    echo "${result}"
}

read_state
log_time "run start" "$(date -u '+%Y-%m-%d %H:%M UTC') done: ${DONE_MODULES:-none}"

REMAINING=$(remaining_modules)
if [ -z "${REMAINING}" ] && [ "${QT5_CHECK_ONLY}" != 1 ]; then
    # The deployment uploads state and package in no particular order: make sure the
    # package really contains everything (reads only its module list, nothing is extracted).
    PACKED=$(curl -sS --fail -L --retry 3 "${DOWNLOAD_URL}/${PACKAGE}.tar.gz" \
        | tar -xzOf - "Qt/${QT_VERSION}/clang_64/${MODULES_FILE_NAME}" 2>/dev/null) || PACKED=""
    if [ -n "${PACKED}" ] && [ "${PACKED}" != "${DONE_MODULES}" ]; then
        echo "!!! the state lists '${DONE_MODULES}', but the package contains '${PACKED}', continuing the build"
        REMAINING=" (package differs)"
    fi
fi
if [ -z "${REMAINING}" ]; then
    echo "all modules are already built: ${DOWNLOAD_URL}/${PACKAGE}.tar.gz"
    exit 0
fi
if [ "${QT5_CHECK_ONLY}" = 1 ]; then
    echo "!!! Qt ${QT_VERSION} is not complete yet, missing:${REMAINING}"
    echo "!!! the qt5 build jobs need more runs, start a new build"
    exit 1
fi
restore_state
DONE_AT_START=${DONE_MODULES}
REMAINING=$(remaining_modules)

# qtdeclarative’s build scripts call `python`, macOS only ships python3.
# A wrapper script instead of a symlink: /usr/bin/python3 is an xcrun shim that
# picks the tool by the name it is called with, so a symlink named python fails.
printf '#!/bin/sh\nexec python3 "$@"\n' > "${BASEDIR}/bin/python"
chmod +x "${BASEDIR}/bin/python"
export PATH=${BASEDIR}/bin:${QT_PREFIX}/bin:$PATH

# sources of the remaining modules
cd "${WORKDIR}" || exit 1
start=${SECONDS}
for module in ${REMAINING}; do
    archive=${module}-everywhere-opensource-src-${QT_VERSION}.tar.xz
    curl --fail --retry 3 -sS -L -o "${archive}" "${QT_URL}/${archive}" && tar -xf "${archive}" && rm "${archive}" \
        || { log_time "download" "FAILED ${archive}"; exit 1; }
done
log_time "download" "$(fmt $(( SECONDS - start )))"

# clang 15 (Xcode 15) errors out on Qt 5 code otherwise (same flag Homebrew uses)
EXTRA_CXXFLAGS="QMAKE_CXXFLAGS+=-Wno-enum-constexpr-conversion"

for module in ${REMAINING}; do
    echo "===== ${module} ====="
    start=${SECONDS}
    srcdir=${WORKDIR}/${module}-everywhere-src-${QT_VERSION}
    builddir=${WORKDIR}/build-${module}

    mkdir -p "${builddir}" && cd "${builddir}" || exit 1
    if [ "${module}" = qtbase ]; then
        # bundled third-party libs only, so nothing from Homebrew is needed;
        # default rpath handling keeps the installation relocatable
        configure_cmd=("${srcdir}/configure" -prefix "${QT_PREFIX}" -release -opensource -confirm-license
            -nomake examples -nomake tests -no-pkg-config
            -qt-zlib -qt-libpng -qt-libjpeg -qt-pcre -qt-freetype -qt-harfbuzz -sql-sqlite -qt-sqlite
            "${EXTRA_CXXFLAGS}")
    else
        configure_cmd=("${QT_PREFIX}/bin/qmake" "${srcdir}" "${EXTRA_CXXFLAGS}")
    fi
    run_until_deadline "${configure_cmd[@]}"; status=$?
    if (( status == 124 )); then log_time "${module}" "stopped during configure"; finish 0 "stopped, will continue"; fi
    if (( status != 0 )); then log_time "${module}" "FAILED configure"; finish 1 failed; fi

    run_until_deadline make -j"${JOBS}"; status=$?
    if (( status == 124 )); then log_time "${module}" "+$(fmt $(( SECONDS - start ))) make stopped, starts again next run"; finish 0 "stopped, will continue"; fi
    if (( status != 0 )); then log_time "${module}" "FAILED make after $(fmt $(( SECONDS - start )))"; finish 1 failed; fi

    # install into a staging directory first and only copy complete modules into the
    # Qt installation, so an interrupted install never ends up in the uploaded package
    stage=${WORKDIR}/stage-${module}
    rm -rf "${stage}"
    run_until_deadline make install INSTALL_ROOT="${stage}"; status=$?
    if (( status == 124 )); then log_time "${module}" "+$(fmt $(( SECONDS - start ))) install stopped, starts again next run"; finish 0 "stopped, will continue"; fi
    if (( status != 0 )); then log_time "${module}" "FAILED install"; finish 1 failed; fi
    if command -v ditto >/dev/null; then
        ditto "${stage}${QT_PREFIX}" "${QT_PREFIX}" || { log_time "${module}" "FAILED copying into ${QT_PREFIX}"; exit 1; }
    else
        cp -a "${stage}${QT_PREFIX}/." "${QT_PREFIX}/" || { log_time "${module}" "FAILED copying into ${QT_PREFIX}"; exit 1; }
    fi
    rm -rf "${stage}"

    log_time "${module}" "+$(fmt $(( SECONDS - start ))) done"
    DONE_MODULES="${DONE_MODULES:+${DONE_MODULES} }${module}"
    cd "${WORKDIR}" || exit 1
    rm -rf "${builddir}"
done

finish 0 "all modules done"
