#!/bin/bash
# Check every library linked by Scrcpy Remote and VNCClient before xcodebuild.
set -euo pipefail
dir=${1:?expected iphoneos/arm64 library directory}
failed=0
for lib in adb-full scrcpy tsnet-forwarder ssl crypto vncclient moonlight-ios SDL3 avfilter swscale swresample avdevice avformat avcodec avutil; do
    archive="$dir/lib$lib.a"
    if [[ ! -s "$archive" ]] || ! otool -hv "$archive" | awk '
        $1 ~ /^MH_MAGIC/ && $5 == "OBJECT" { count++; if ($2 != "ARM64") bad=1 }
        END { exit (!count || bad) }'; then
        echo "::error::Missing, empty or incompatible archive $archive" >&2
        failed=1
    fi
done

check_definition() {
    local archive=$1 symbol=$2
    # Read all nm output, so a successful match cannot cause SIGPIPE.
    if ! nm -arch arm64 -gU "$archive" | awk -v sym="_$symbol" '
        $NF == sym && $(NF-1) == "T" { print; found=1 }
        END { exit !found }'; then
        echo "::error::$archive does not define $symbol for arm64" >&2
        failed=1
    fi
}
check_definition "$dir/libscrcpy.a" adb_commandline_porting_safe
check_definition "$dir/libadb-full.a" adb_commandline_porting
check_definition "$dir/libmoonlight-ios.a" LiStartConnection
check_definition "$dir/libmoonlight-ios.a" opus_decoder_create
exit "$failed"
