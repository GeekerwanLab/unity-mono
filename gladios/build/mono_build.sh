#!/bin/bash
# Build a desktop AOT compiler and a separate iOS interpreter. The only
# managed input to the compiler is the pinned open-source class library.
set -euo pipefail
umask 077
work=$PWD
export LC_ALL=C
export PATH="$work/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset SDKROOT
for project in m4 autoconf automake libtool; do
    (
        cd "gnu/$project"
        ./configure --prefix="$work/tools" --disable-nls
        make -j5
        make install
    )
done
export M4="$work/tools/bin/m4"
export ACLOCAL_PATH="$work/tools/share/aclocal"
(
    cd src
    cp mono/mini/Makefile.am.in mono/mini/Makefile.am
    libtoolize --force --copy
    aclocal -Wnone -I m4 -I .
    autoheader
    automake --add-missing --copy --gnu -Wno-portability -Wno-obsolete
    autoconf
    cd external/bdwgc/libatomic_ops
    autoreconf -fiv
    cd ..
    autoreconf -fi
)
common=(--prefix=/opt/gladios-mono --disable-mcs-build --with-glib=embedded
        --disable-nls --with-mcs-docs=no --enable-unity-define=yes
        --enable-no-threads-discovery=yes --enable-ignore-dynamic-loading=yes
        --enable-dont-register-main-static-data=yes --enable-thread-local-alloc=no
        --enable-dtrace=no --disable-btls --disable-parallel-mark --with-sgen=no
        --enable-icall-export --disable-visibility-hidden --with-runtime=boehm
        --disable-crash-reporting --disable-pedantic)
flags="-O2 -g0 -ffile-prefix-map=$work=/mono -ffile-prefix-map=$(pwd -P)=/mono"
flags="$flags -Wno-error=deprecated-declarations -Wno-error=implicit-function-declaration"
flags="$flags -Wno-error=incompatible-function-pointer-types -Wno-error=int-conversion -Wno-error=incompatible-pointer-types"
runtime_parts() {
    for dir in external/bdwgc mono/eglib mono/arch mono/utils mono/zlib mono/culture mono/metadata mono/mini; do
        make -j5 -C "$dir"
    done
}
mkdir compiler ios
(
    cd compiler
    CC=/usr/bin/clang CXX=/usr/bin/clang++ CFLAGS="$flags" CXXFLAGS="$flags" \
        "$work/src/configure" "${common[@]}" --with-unityjit=yes --with-monotouch=no \
        --enable-minimal=com,shared_perfcounters
    runtime_parts
)
sdk_name=iphoneos
triple=arm64-apple-ios18.0
if [[ "${1:-device}" == simulator ]]; then
    sdk_name=iphonesimulator
    triple=arm64-apple-ios18.0-simulator
fi
sdk=$(xcrun --sdk "$sdk_name" --show-sdk-path)
(
    cd ios
    export CC="$(xcrun --sdk "$sdk_name" --find clang) -target $triple -isysroot $sdk"
    export CXX="$(xcrun --sdk "$sdk_name" --find clang++) -target $triple -isysroot $sdk"
    export AR="$(xcrun --sdk "$sdk_name" --find ar)" RANLIB="$(xcrun --sdk "$sdk_name" --find ranlib)"
    # Unity can request incremental collection after initialization. In
    # this interpreter that caused intermittent faults during path lookups.
    # Leave full collections enabled on both iOS and its simulator.
    export CPPFLAGS="-DGC_DISABLE_INCREMENTAL -DMONOTOUCH=1 -DHOST_IOS=1 -DDISABLE_POLICY_EVIDENCE=1 -DDISABLE_PROCESS_HANDLING=1"
    export CFLAGS="$flags -fPIC $CPPFLAGS" CXXFLAGS="$flags -fPIC $CPPFLAGS"
    export LDFLAGS="-target $triple -isysroot $sdk"
    minimal=com,remoting,shared_perfcounters,ssa,jit,reflection_emit_save,portability,assembly_remapping,attach
    minimal="$minimal,verifier,full_messages,security,sgen_remset,sgen_marksweep_par,sgen_marksweep_fixed"
    # The Unity player expects Mono to start its own finalizer. A lazy
    # build leaves shutdown waiting for a thread nobody created.
    "$work/src/configure" "${common[@]}" --host=aarch64-apple-darwin --build="$("$work/src/config.guess")" \
        --disable-executables --with-unityaot=yes --with-monotouch --disable-shared-handles \
        --with-tls=pthread --without-ikvm-native --with-sigaltstack=no --with-lazy-gc-thread-creation=no \
        --enable-minimal="$minimal,sgen_marksweep_fixed_par,sgen_copying,logging" \
        mono_cv_uscore=yes cv_mono_sizeof_sunpath=104 ac_cv_func_posix_getpwuid_r=yes \
        ac_cv_func_backtrace_symbols=no ac_cv_func_finite=no ac_cv_header_curses_h=no
    grep -q '^#define DISABLE_JIT 1$' config.h
    grep -q '^#define TARGET_IOS 1$' config.h
    runtime_parts
)
export MONO_PATH="$work/MonoRuntime"
options=mtriple=arm64-ios,static,asmonly,interp,no-direct-calls,ntrampolines=8192,nrgctx-trampolines=4096
compiler/mono/mini/mono -O=gsharedvt,float32 --aot="$options,outfile=framework.s" "$MONO_PATH/mscorlib.dll"
xcrun --sdk "$sdk_name" clang -target "$triple" -x assembler -c framework.s -o framework.o
lib=ios/mono/mini/.libs/libmonoboehm-2.0.a
xcrun nm -gU "$lib" | awk '$3 ~ /^_(mono_|monoeg_|GC_|unity_mono_)/ { print $3 }' | sort -u > exports
echo _mono_aot_module_mscorlib_info >> exports
xcrun --sdk "$sdk_name" clang -target "$triple" -dynamiclib -install_name @rpath/libGLaDiOSMono.dylib \
    -Wl,-exported_symbols_list,exports -Wl,-force_load,"$lib" framework.o \
    -framework Foundation -framework CoreFoundation -framework Security -framework UIKit \
    -framework SystemConfiguration -framework CoreGraphics -liconv -lz -lc++ -ldl -o libGLaDiOSMono.dylib
xcrun strip -S -x libGLaDiOSMono.dylib
