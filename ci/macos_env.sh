# shellcheck shell=bash disable=SC2034
# Shared settings for the macOS CI scripts (sourced, not executed).
# Everything is built without Homebrew: Homebrew no longer provides bottles for
# Intel macOS 14, so it would compile everything from source.

QT_VERSION=${QT_VERSION:-5.15.19}
QT_PREFIX=$HOME/qt5-build/Qt/${QT_VERSION}/clang_64 # where ci/build_macos_qt5.sh builds and packs Qt
QT_PACKAGE_URL=https://github.com/${APPVEYOR_REPO_NAME:-knossos-project/knossos}/releases/download/qt5-macos-build/qt-${QT_VERSION}-macos-$(uname -m).tar.gz

# python.org installer, PythonQt supports up to 3.13
PYTHON_VERSION=${PYTHON_VERSION:-3.13.17}
PYTHON_MINOR=${PYTHON_VERSION%.*}
PYTHON_FRAMEWORK=/Library/Frameworks/Python.framework/Versions/${PYTHON_MINOR}

BOOST_VERSION=1.89.0
NINJA_VERSION=1.13.1
SNAPPY_VERSION=1.2.2
QUAZIP_VERSION=1.7.2
QTKEYCHAIN_VERSION=0.18.0

DEPS=$HOME/knossos-deps   # install prefix for all other dependencies
DEPS_SRC=$HOME/knossos-deps-src

export PATH=${DEPS}/bin:${QT_PREFIX}/bin:${PYTHON_FRAMEWORK}/bin:${PATH}

# common CMake arguments; /usr/local (preinstalled Homebrew packages) is ignored,
# so nothing from there ends up in the build by accident
CMAKE_COMMON=(
    -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    "-DCMAKE_PREFIX_PATH=${QT_PREFIX};${DEPS}"
    "-DCMAKE_INSTALL_PREFIX=${DEPS}"
    "-DCMAKE_IGNORE_PREFIX_PATH=/usr/local;/opt/homebrew"
    "-DPython_ROOT_DIR=${PYTHON_FRAMEWORK}"
    -DPython_FIND_STRATEGY=LOCATION
    "-DPython_LIBRARY=${PYTHON_FRAMEWORK}/lib/libpython${PYTHON_MINOR}.dylib"
    "-DPython_INCLUDE_DIR=${PYTHON_FRAMEWORK}/include/python${PYTHON_MINOR}"
)
