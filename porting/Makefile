all: adb-mobile libsdl ffmpeg scrcpy scrcpy-server ish

ifeq ($(IPHONEOS_ONLY),1)
IOS_CMAKE_TARGETS := iphoneos/arm64:OS64
else
IOS_CMAKE_TARGETS := iphoneos/arm64:OS64 iphonesimulator/arm64:SIMULATORARM64 iphonesimulator/x86_64:SIMULATOR64
endif

scrcpy-config:
	cd ../scrcpy && PKG_CONFIG_PATH=$$PWD/../porting/libs/lib/pkgconfig:$$PKG_CONFIG_PATH \
		meson setup x --reconfigure --buildtype=release --strip -Db_lto=true -Dusb=false

mkdir-output:
	[[ ! -d libs ]] && mkdir -pv libs || echo ""

adb-mobile: mkdir-output
ifeq ($(IPHONEOS_ONLY),1)
	mkdir -p ../external/adb-mobile/output/iphoneos/arm64 ../external/adb-mobile/output/include ./libs/iphoneos/arm64 ./libs/include
	make -C ../external/adb-mobile check-protobuf-version
	make -C ../external/adb-mobile/porting lz4/iphoneos/arm64 zstd/iphoneos/arm64 brotli/iphoneos/arm64 protobuf/iphoneos/arm64 adb/iphoneos/arm64
	rm -fv ../external/adb-mobile/output/iphoneos/arm64/libadb-full.a
	libtool -static -o ../external/adb-mobile/output/iphoneos/arm64/libadb-full.a ../external/adb-mobile/output/iphoneos/arm64/*.a
	cp -av ../external/adb-mobile/porting/adb/include/*.h ../external/adb-mobile/output/include
	cp -av ../external/adb-mobile/output/iphoneos/arm64/libadb-full.a ./libs/iphoneos/arm64
	cp -av ../external/adb-mobile/output/include/adb_public.h ./libs/include
else
	make -C ../external/adb-mobile
	cp -av ../external/adb-mobile/output/iphoneos/arm64/libadb-full.a ./libs/iphoneos/arm64
	cp -av ../external/adb-mobile/output/iphonesimulator/arm64/libadb-full.a ./libs/iphonesimulator/arm64
	cp -av ../external/adb-mobile/output/iphonesimulator/x86_64/libadb-full.a ./libs/iphonesimulator/x86_64
	cp -av ../external/adb-mobile/output/include/adb_public.h ./libs/include
endif

libsdl: mkdir-output
	OUTPUT=libs bash ./scripts/make-libsdl.sh

ffmpeg: mkdir-output
	OUTPUT=libs bash ./scripts/make-ffmpeg.sh

vncclient: mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-vncclient.sh || exit $$?; \
	done

moonlight: mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-moonlight.sh || exit $$?; \
	done

openssl:
ifeq ($(IPHONEOS_ONLY),1)
	mkdir -p ./libs/iphoneos/arm64 ./libs/include
	cd ../external/OpenSSL-for-iPhone && \
		./build-libssl.sh --disable-bitcode --targets="ios-cross-arm64" && \
		cp -av ./bin/iPhoneOS*-arm64.sdk/lib/*.a ../../porting/libs/iphoneos/arm64 && \
		cp -av ./include/openssl ../../porting/libs/include
else
	cd ../external/OpenSSL-for-iPhone && \
		./build-libssl.sh --disable-bitcode --targets="ios-sim-cross-x86_64 ios-sim-cross-arm64 ios-cross-arm64" && \
		cp -av ./bin/iPhoneSimulator*-x86_64.sdk/lib/*.a ../../porting/libs/iphonesimulator/x86_64 && \
		cp -av ./bin/iPhoneSimulator*-arm64.sdk/lib/*.a ../../porting/libs/iphonesimulator/arm64 && \
		cp -av ./bin/iPhoneOS*-arm64.sdk/lib/*.a ../../porting/libs/iphoneos/arm64;
	cp -av ../external/OpenSSL-for-iPhone/include/openssl ./libs/include;
endif

scrcpy: scrcpy-config mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-scrcpy.sh || exit $$?; \
	done
	cp -v include/*.h ./libs/include

scrcpy-server:
	set -x && \
	export SCRCPY_VERSION=4.0 && \
	export ANDROID_SDK_ROOT=~/Library/Android/sdk && \
	export JAVA_HOME="/opt/homebrew/opt/openjdk@17" && \
	export PATH="$$JAVA_HOME/bin:$$PATH" && \
	cd server && rm -rf scrcpy-* && \
	curl -o scrcpy.zip -L https://github.com/Genymobile/scrcpy/archive/refs/tags/v$$SCRCPY_VERSION.zip && \
	unzip scrcpy.zip && find src -name "*.java" -exec cp -v {} scrcpy-$$SCRCPY_VERSION/server/{} \; && \
	cd scrcpy-$$SCRCPY_VERSION && \
	meson setup x --buildtype=release --strip -Db_lto=true -Dcompile_app=false -Dcompile_server=true && \
	sed -ibak 's/exit/echo/g' server/scripts/build-wrapper.sh && \
	ninja -Cx -v && \
	find . -type f -name "scrcpy-server" -exec cp -v {} ../../../scrcpy-app/ADBClient/scrcpy-server \;

tsnet-forwarder:
ifeq ($(IPHONEOS_ONLY),1)
	mkdir -p ./libs/iphoneos/arm64 ./libs/include
	cd libtsnet && \
		make build-iphoneos-arm64 && \
		echo  "✅ Build libtsnet-forwarder finished!"
	cp -v libtsnet/build/iphoneos/arm64/libtsnet-forwarder.a ./libs/iphoneos/arm64/
	cp -v libtsnet/build/include/libtsnet-forwarder.h ./libs/include/
else
	cd libtsnet && \
		make build-iphoneos-arm64 && \
		make build-iphonesimulator-arm64 && \
		make build-iphonesimulator-x86_64 && \
		echo  "✅ Build libtsnet-forwarder finished!"
	cd libtsnet/build && \
		find . -name "*.a" -exec cp -v {} ../../libs/{} \; && \
		find include -name "*.h" -exec cp -v {} ../../libs/{} \;
endif

server-diff:
	bash ./scripts/server-diff.sh
