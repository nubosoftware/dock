# Sourced by build.sh and test.sh, from remote-mac. The static libraries of libdatachannel and Mbed TLS, and what they were built from.
ROOT=$(pwd)
D="$ROOT/build/deps"
UC="$ROOT/third_party/mbedtls_user_config.h"
COMMON="-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX=$D/prefix -DCMAKE_PREFIX_PATH=$D/prefix"
# Paths inside the libraries start here, so that the app does not name the folders of whoever built it.
MAP="-ffile-prefix-map=$ROOT/="
MBED_FLAGS="-DCMAKE_C_FLAGS=$MAP -DENABLE_TESTING=OFF -DENABLE_PROGRAMS=OFF -DMBEDTLS_FATAL_WARNINGS=OFF -DMBEDTLS_USER_CONFIG_FILE=$UC"
LDC_FLAGS="-DUSE_MBEDTLS=ON -DNO_MEDIA=ON -DNO_WEBSOCKET=ON -DNO_EXAMPLES=ON -DNO_TESTS=ON"
STAMP="$D/.done-v0.25.0"
# Changes when a submodule's commit, the user config or the cmake flags change; the stamp holds it.
DEPS_KEY=$(printf '%s\n' "$(git -C third_party/libdatachannel rev-parse HEAD)" "$(git -C third_party/mbedtls rev-parse HEAD)" "$(shasum < "$UC")" "$COMMON" "$MBED_FLAGS" "$LDC_FLAGS" "$MAP")
DEPLIBS="$D/build-ldc/libdatachannel-static.a $D/build-ldc/deps/libjuice/libjuice-static.a $D/build-ldc/deps/usrsctp/usrsctplib/libusrsctp.a $D/build-mbedtls/library/libmbedtls.a $D/build-mbedtls/library/libmbedx509.a $D/build-mbedtls/library/libmbedcrypto.a $D/build-mbedtls/3rdparty/everest/libeverest.a $D/build-mbedtls/3rdparty/p256-m/libp256m.a -lc++"
