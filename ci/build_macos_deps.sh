#!/bin/bash
# Build dependencies of KNOSSOS on macOS, without Homebrew.
#
#   build_macos_deps.sh prepare   (job macos-deps)
#       Builds Python (python.org), Boost (headers), snappy, QuaZip, qtkeychain and
#       PythonQt against our Qt and uploads them to the GitHub release, unless a
#       package for exactly this configuration is already there. The package name
#       contains a hash of this script, ci/macos_env.sh and the PythonQt commit,
#       so any change there triggers a rebuild.
#   build_macos_deps.sh install   (job macos)
#       Downloads Qt and that package and installs them, takes about a minute.
set -euo pipefail

MODE=${1:?usage: build_macos_deps.sh prepare|install}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=ci/macos_env.sh
source "${SCRIPT_DIR}/macos_env.sh"
REPO=${APPVEYOR_REPO_NAME:-knossos-project/knossos}
RELEASE_TAG=qt5-macos-build
GITHUB_TOKEN=${GITHUB_TOKEN:-}
# shellcheck source=ci/github_release.sh
source "${SCRIPT_DIR}/github_release.sh"

PYTHONQT_URL=https://github.com/knossos-project/PythonQt.git
PYTHONQT_COMMIT=$(git ls-remote "${PYTHONQT_URL}" refs/heads/new | cut -f1)
DEPS_KEY=$( (cat "${SCRIPT_DIR}/macos_env.sh" "${SCRIPT_DIR}/build_macos_deps.sh"; echo "${PYTHONQT_COMMIT}") | shasum -a 256 | cut -c1-12)
DEPS_PREFIX=macos-deps-$(uname -m)-
DEPS_PACKAGE=${DEPS_PREFIX}${DEPS_KEY}.tar.gz
PYTHON_PACKAGE=${DEPS_PREFIX}${DEPS_KEY}-python.tar.gz
echo "dependency package ${DEPS_PACKAGE} (PythonQt ${PYTHONQT_COMMIT})"

mkdir -p "${DEPS_SRC}"
cd "${DEPS_SRC}"

install_qt() {
    if ! QT5_CHECK_ONLY=1 bash "${SCRIPT_DIR}/build_macos_qt5.sh"; then
        return 1
    fi
    time curl --fail -sS -L --retry 3 -o qt5.tar.gz "${QT_PACKAGE_URL}"
    local base
    base=$(dirname "$(dirname "$(dirname "${QT_PREFIX}")")")
    mkdir -p "${base}"
    time tar -C "${base}" -xzf qt5.tar.gz
    rm qt5.tar.gz
    "${QT_PREFIX}/bin/qmake" -query QT_VERSION
}

if [ "${MODE}" = install ]; then
    install_qt || exit 1
    if ! asset_exists "${DEPS_PACKAGE}" || ! asset_exists "${PYTHON_PACKAGE}"; then
        echo "!!! ${DEPS_PACKAGE} is missing, the macos-deps job has to build it first"
        exit 1
    fi
    time download_asset "${DEPS_PACKAGE}" deps.tar.gz
    time download_asset "${PYTHON_PACKAGE}" python.tar.gz
    mkdir -p "${DEPS}"
    time tar -C "${DEPS}" -xzf deps.tar.gz
    # same location as the python.org installer uses, so all paths match
    sudo mkdir -p "$(dirname "${PYTHON_FRAMEWORK}")"
    time sudo tar -C "$(dirname "${PYTHON_FRAMEWORK}")" -xzf python.tar.gz
    rm deps.tar.gz python.tar.gz
    "${PYTHON_FRAMEWORK}/bin/python3" -c 'import sys, requests; print(sys.version)'
    ninja --version
    exit 0
fi

[ "${MODE}" = prepare ] || { echo "unknown mode ${MODE}"; exit 1; }
if asset_exists "${DEPS_PACKAGE}" && asset_exists "${PYTHON_PACKAGE}"; then
    echo "${DEPS_PACKAGE} is already built, nothing to do"
    exit 0
fi
if ! install_qt; then
    echo "Qt is not complete yet, the dependencies are built in a later run"
    exit 0
fi
[ -n "${GITHUB_TOKEN}" ] || { echo "!!! GITHUB_TOKEN not set (e.g. pull request build), cannot upload"; exit 1; }
set -x
rm -rf "${DEPS}"
mkdir -p "${DEPS}/bin" "${DEPS}/include"

# ----- Python -----
time curl --fail -sS -L --retry 3 -o python.pkg "https://www.python.org/ftp/python/${PYTHON_VERSION}/python-${PYTHON_VERSION}-macos11.pkg"
time sudo installer -pkg python.pkg -target /
rm python.pkg
"${PYTHON_FRAMEWORK}/bin/python3" --version
time "${PYTHON_FRAMEWORK}/bin/python3" -m pip install --upgrade requests # bundled with KNOSSOS

# ----- ninja -----
curl --fail -sS -L --retry 3 -o ninja.zip "https://github.com/ninja-build/ninja/releases/download/v${NINJA_VERSION}/ninja-mac.zip"
unzip -o -q ninja.zip -d "${DEPS}/bin"
rm ninja.zip
ninja --version

# ----- Boost (KNOSSOS only uses the header-only parts) -----
# Copying the headers and writing a minimal CMake config is much faster than b2.
time curl --fail -sS -L --retry 3 -o boost.tar.xz "https://github.com/boostorg/boost/releases/download/boost-${BOOST_VERSION}/boost-${BOOST_VERSION}-b2-nodocs.tar.xz"
time tar -xf boost.tar.xz "boost-${BOOST_VERSION}/boost"
mv "boost-${BOOST_VERSION}/boost" "${DEPS}/include/"
rm -rf boost.tar.xz "boost-${BOOST_VERSION}"
BOOST_CMAKE_DIR=${DEPS}/lib/cmake/Boost-${BOOST_VERSION}
mkdir -p "${BOOST_CMAKE_DIR}"
cat > "${BOOST_CMAKE_DIR}/BoostConfig.cmake" <<EOF
# minimal config for the header-only part of Boost ${BOOST_VERSION} (written by ci/build_macos_deps.sh)
get_filename_component(_boost_include "\${CMAKE_CURRENT_LIST_DIR}/../../../include" ABSOLUTE)
if(NOT TARGET Boost::headers)
    add_library(Boost::headers INTERFACE IMPORTED)
    set_target_properties(Boost::headers PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "\${_boost_include}")
endif()
if(NOT TARGET Boost::boost)
    add_library(Boost::boost ALIAS Boost::headers)
endif()
set(Boost_INCLUDE_DIRS "\${_boost_include}")
set(Boost_VERSION ${BOOST_VERSION})
set(Boost_FOUND TRUE)
EOF
cat > "${BOOST_CMAKE_DIR}/BoostConfigVersion.cmake" <<EOF
set(PACKAGE_VERSION ${BOOST_VERSION})
if(PACKAGE_FIND_VERSION VERSION_GREATER PACKAGE_VERSION)
    set(PACKAGE_VERSION_COMPATIBLE FALSE)
else()
    set(PACKAGE_VERSION_COMPATIBLE TRUE)
    if(PACKAGE_FIND_VERSION VERSION_EQUAL PACKAGE_VERSION)
        set(PACKAGE_VERSION_EXACT TRUE)
    endif()
endif()
EOF

# ----- small libraries, built static, so nothing has to be bundled separately -----
build_cmake_project() { # name git_url tag [cmake args...]
    local name=$1 url=$2 tag=$3
    shift 3
    rm -rf "${name}" "${name}-build"
    git clone -q -c advice.detachedHead=false --depth 1 --branch "${tag}" "${url}" "${name}"
    cmake -S "${name}" -B "${name}-build" "${CMAKE_COMMON[@]}" -DBUILD_SHARED_LIBS=OFF "$@"
    cmake --build "${name}-build"
    cmake --install "${name}-build"
}

time build_cmake_project snappy https://github.com/google/snappy.git "${SNAPPY_VERSION}" \
    -DSNAPPY_BUILD_TESTS=OFF -DSNAPPY_BUILD_BENCHMARKS=OFF
time build_cmake_project quazip https://github.com/stachenov/quazip.git "v${QUAZIP_VERSION}" \
    -DQUAZIP_QT_MAJOR_VERSION=5 -DQUAZIP_BZIP2=OFF -DQUAZIP_FETCH_LIBS=OFF
time build_cmake_project qtkeychain https://github.com/frankosterfeld/qtkeychain.git "${QTKEYCHAIN_VERSION}" \
    -DBUILD_WITH_QT5=ON -DBUILD_TRANSLATIONS=OFF -DBUILD_TEST_APPLICATION=OFF

# ----- PythonQt (static), exactly the commit the package name was computed from -----
rm -rf PythonQt PythonQt-build
git init -q PythonQt
git -C PythonQt fetch -q --depth 1 "${PYTHONQT_URL}" "${PYTHONQT_COMMIT}"
git -C PythonQt checkout -q FETCH_HEAD
cmake -S PythonQt -B PythonQt-build "${CMAKE_COMMON[@]}" -DCMAKE_CXX_FLAGS='-Wno-deprecated-declarations -Wno-register'
time cmake --build PythonQt-build
cmake --install PythonQt-build

# ----- pack and upload -----
time tar -C "${DEPS}" -czf "${DEPS_SRC}/${DEPS_PACKAGE}" .
time tar -C "$(dirname "${PYTHON_FRAMEWORK}")" -czf "${DEPS_SRC}/${PYTHON_PACKAGE}" "${PYTHON_MINOR}"
set +x
id=$(release_id)
upload_asset "${id}" "${DEPS_SRC}/${PYTHON_PACKAGE}"
upload_asset "${id}" "${DEPS_SRC}/${DEPS_PACKAGE}"
# packages of older configurations are not needed any more
delete_assets "${id}" prefix "${DEPS_PREFIX}" "${DEPS_PREFIX}${DEPS_KEY}"
echo "uploaded ${DEPS_PACKAGE}"
