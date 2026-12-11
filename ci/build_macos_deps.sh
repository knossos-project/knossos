#!/bin/bash
# Installs all build dependencies of KNOSSOS on macOS without Homebrew:
# Qt from the release qt5-macos-build (built by ci/build_macos_qt5.sh), Python from
# python.org, and everything else built from source against that Qt.
set -euxo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=ci/macos_env.sh
source "${SCRIPT_DIR}/macos_env.sh"

mkdir -p "${DEPS}/bin" "${DEPS}/include" "${DEPS_SRC}"
cd "${DEPS_SRC}"

# ----- Qt -----
QT5_CHECK_ONLY=1 bash "${SCRIPT_DIR}/build_macos_qt5.sh" # fails with a clear message if Qt is not complete yet
time curl --fail -sS -L --retry 3 -o qt5.tar.gz "${QT_PACKAGE_URL}"
mkdir -p "$(dirname "$(dirname "$(dirname "${QT_PREFIX}")")")"
time tar -C "$(dirname "$(dirname "$(dirname "${QT_PREFIX}")")")" -xzf qt5.tar.gz
rm qt5.tar.gz
"${QT_PREFIX}/bin/qmake" -query QT_VERSION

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
rm -rf "${DEPS}/include/boost"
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

# ----- PythonQt (static) -----
time git clone -q --depth 1 --single-branch --branch new https://github.com/knossos-project/PythonQt.git PythonQt
cmake -S PythonQt -B PythonQt-build "${CMAKE_COMMON[@]}" -DCMAKE_CXX_FLAGS='-Wno-deprecated-declarations -Wno-register'
time cmake --build PythonQt-build
cmake --install PythonQt-build
