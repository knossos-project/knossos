#!/bin/bash
set -euxo pipefail

# don’t, because slow and unnecessary
sed -i 's/CheckSpace/#CheckSpace/' /etc/pacman.conf
# no need wasting time updating msys and 32 bits
sed -i "s?#IgnorePkg   =?IgnorePkg   = $(pacman -Slq msys mingw32 | xargs pacman -Qq 2>/dev/null | tr '\n' ' ') ?" /etc/pacman.conf

# don’t verify twice, only during install
sed -i 's/Required/Never/' /etc/pacman.conf
time pacman --noconfirm --needed -Syuuw ${MINGW_PACKAGE_PREFIX}-{boost,cmake,jasper,ninja,python,qt5-static,snappy,toml11,toolchain}
# Download and install static PythonQt and QuaZIP, also only directly works like this with disabled signature checking
time pacman --noconfirm -U https://github.com/knossos-project/knossos/releases/download/nightly-dev/mingw-w64-${MSYSTEM}-{pythonqt,quazip}-static.pkg.tar.zst
sed -i 's/Never/Required/' /etc/pacman.conf
time pacman --noconfirm --needed -Syuu ${MINGW_PACKAGE_PREFIX}-{boost,cmake,jasper,ninja,python,qt5-static,snappy,toml11,toolchain}

# the mingw package doesn't contain the static lib so we build it from source
time git clone "https://github.com/frankosterfeld/qtkeychain" && cd qtkeychain && mkdir build && cd build
time cmake -G Ninja -DCMAKE_PREFIX_PATH=${MINGW_PREFIX}/qt5-static -DBUILD_WITH_QT5=ON -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX=${MINGW_PREFIX}/qt5-static ..
time ninja
time ninja install

PROJECTPATH=$(cygpath ${APPVEYOR_BUILD_FOLDER})

mkdir knossos-build
cd knossos-build
DEBUG_FLAGS=-DCMAKE_CXX_FLAGS="-g -fno-omit-frame-pointer"
time cmake -G Ninja -DPython_ROOT_DIR="C:/Python312-x64" -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=RELEASE "${DEBUG_FLAGS}" ${PROJECTPATH}

# Build
time ninja

# Deploy
cp -v knossos.exe $PROJECTPATH/win.${APPVEYOR_REPO_BRANCH2}-KNOSSOS.nightly.exe
strip -v knossos.exe
mv -v knossos.exe $PROJECTPATH/win.KNOSSOS.nightly.exe
