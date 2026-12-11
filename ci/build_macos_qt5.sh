#!/bin/bash
# Build the Qt 5 modules KNOSSOS and PythonQt (QtAll) need, without Homebrew,
# and package them as a relocatable tarball.
#
# The build is resumable across several CI runs: progress is stored as assets of
# a GitHub release (tag ${RELEASE_TAG}):
#   <package>-state.txt        which modules are done
#   <package>.tar.gz           the Qt installation with all finished modules
#   <package>-build-times.txt  timings of all runs
# Each run downloads that state, skips finished modules and builds the next ones.
# Only finished modules are uploaded: a module that is not done before the
# deadline starts from scratch in the next run, so every single module has to
# fit into one run. Once everything is built, <package>.tar.gz is the finished Qt.
#
# Exit status: 0 when the run made progress or stopped in time and saved it (so
# several of these jobs can run one after another), 1 on real errors.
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
GITHUB_TOKEN=${GITHUB_TOKEN:-}

BASEDIR=$HOME/qt5-build
QT_PREFIX=${BASEDIR}/Qt/${QT_VERSION}/clang_64
WORKDIR=${BASEDIR}/src
OUTDIR=${APPVEYOR_BUILD_FOLDER:-$PWD}
PACKAGE=qt-${QT_VERSION}-macos-$(uname -m)
STATE_FILE=${OUTDIR}/${PACKAGE}-state.txt
TIMES_FILE=${OUTDIR}/${PACKAGE}-build-times.txt
INSTALL_TARBALL=${OUTDIR}/${PACKAGE}.tar.gz
DEADLINE=$(( DEADLINE_MINUTES * 60 ))
QT_URL=https://download.qt.io/archive/qt/${QT_VERSION%.*}/${QT_VERSION}/submodules
DOWNLOAD_URL=https://github.com/${REPO}/releases/download/${RELEASE_TAG}
API_URL=https://api.github.com/repos/${REPO}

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

# ----- GitHub release handling -----

github_api() { # method path [curl args...]
    local method=$1 path=$2
    shift 2
    curl -sS --fail-with-body -X "${method}" \
        -H "Authorization: Bearer ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$@" "${path}"
}

release_id() {
    local json
    if json=$(github_api GET "${API_URL}/releases/tags/${RELEASE_TAG}" 2>/dev/null); then
        python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<< "${json}"
        return
    fi
    echo "creating release ${RELEASE_TAG}" >&2
    github_api POST "${API_URL}/releases" \
        -d "{\"tag_name\": \"${RELEASE_TAG}\", \"name\": \"Qt ${QT_VERSION} for macOS (CI build in progress)\", \"prerelease\": true, \"body\": \"Built by ci/build_macos_qt5.sh, possibly over several CI runs. See the state file for progress.\"}" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'
}

upload_asset() { # release_id file
    local id=$1 file=$2 name old
    name=$(basename "$2")
    # replace an existing asset of the same name
    old=$(github_api GET "${API_URL}/releases/${id}/assets?per_page=100" \
        | python3 -c 'import json,sys; print(" ".join(str(a["id"]) for a in json.load(sys.stdin) if a["name"] == sys.argv[1]))' "${name}")
    for asset in ${old}; do
        github_api DELETE "${API_URL}/releases/assets/${asset}" >/dev/null
    done
    echo "uploading ${name} ($(du -h "${file}" | cut -f1))"
    github_api POST "https://uploads.github.com/repos/${REPO}/releases/${id}/assets?name=${name}" \
        -H "Content-Type: application/octet-stream" -T "${file}" >/dev/null
}

download_asset() { # name destination
    curl -sS --fail -L --retry 3 -o "$2" "${DOWNLOAD_URL}/$1"
}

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
    if [ -n "${DONE_MODULES}" ]; then
        echo "restoring finished modules: ${DONE_MODULES}"
        download_asset "${PACKAGE}.tar.gz" "${INSTALL_TARBALL}" || { echo "missing ${PACKAGE}.tar.gz"; exit 1; }
        tar -C "${BASEDIR}" -xzf "${INSTALL_TARBALL}" || exit 1
    fi
}

# packs and uploads the current state, then exits
finish() { # exit_status note
    local status=$1 note=$2 id
    log_time "run total" "$(fmt ${SECONDS}) (${note})"
    write_state

    if [ "${DONE_MODULES}" != "${DONE_AT_START}" ]; then
        # gzip -1: packing time counts against the job time limit
        tar -C "${BASEDIR}" -cf - Qt | gzip -1 > "${INSTALL_TARBALL}"
    fi

    if [ -z "${GITHUB_TOKEN}" ]; then
        echo "!!! GITHUB_TOKEN not set (e.g. pull request build), progress is not saved"
    elif id=$(release_id); then
        local ok=1
        if [ "${DONE_MODULES}" != "${DONE_AT_START}" ]; then upload_asset "${id}" "${INSTALL_TARBALL}" || ok=0; fi
        upload_asset "${id}" "${TIMES_FILE}" || ok=0
        # state last, so it never points to assets that failed to upload
        if (( ok )); then upload_asset "${id}" "${STATE_FILE}" || ok=0; fi
        (( ok )) || { echo "!!! upload failed, progress of this run is lost"; status=1; }
    else
        echo "!!! could not access or create release ${RELEASE_TAG}"
        status=1
    fi

    if command -v appveyor >/dev/null; then
        appveyor PushArtifact "${TIMES_FILE}" || true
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

read_state
DONE_AT_START=${DONE_MODULES}
log_time "run start" "$(date -u '+%Y-%m-%d %H:%M UTC') done: ${DONE_MODULES:-none}"

REMAINING=""
for module in ${QT_MODULES}; do
    contains "${DONE_MODULES}" "${module}" || REMAINING="${REMAINING} ${module}"
done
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
