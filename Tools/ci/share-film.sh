#!/usr/bin/env bash
# Films HerdrUITests/ShareFilm on the job's iPhone simulator (side branch, not for main).
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
: "${MACSERVE_SIMULATOR_ID:?}" "${MACSERVE_APP_DIR:?}" "${MACSERVE_OUTPUT:?}"
DD=${MACSERVE_APP_DIR%/Build/Products/*}; U=$MACSERVE_SIMULATOR_ID; O=$MACSERVE_OUTPUT/share-film; mkdir -p "$O"
X=(-project Herdr.xcodeproj -scheme Herdr -destination "platform=iOS Simulator,id=$U" -derivedDataPath "$DD"
   -clonedSourcePackagesDirPath "$DD/SourcePackages" -only-testing:HerdrUITests/ShareFilm CODE_SIGNING_ALLOWED=NO)
xcodebuild build-for-testing "${X[@]}" > "$O/build.log" 2>&1 || { tail -40 "$O/build.log"; exit 1; }
xcrun simctl bootstatus "$U" -b
xcrun simctl ui "$U" appearance dark
xcrun simctl status_bar "$U" override --time 9:41 --batteryLevel 100 --batteryState charged --wifiBars 3 --cellularBars 4 --operatorName ""
xcrun simctl io "$U" recordVideo --codec h264 --force "$O/share.mp4" > "$O/video.log" 2>&1 & R=$!
xcodebuild test-without-building "${X[@]}" -resultBundlePath "$O/film.xcresult" > "$O/test.log" 2>&1; S=$?
kill -INT "$R"; wait "$R"
xcrun xcresulttool export attachments --path "$O/film.xcresult" --output-path "$O/shots" || true
rm -rf -- "$O/film.xcresult"
tail -15 "$O/test.log"; exit "$S"
