#!/bin/zsh
set -eu
root=${0:A:h}
cd "$root"
mkdir -p Release
flags=(-swift-version 5 -target arm64-apple-macosx14.0 -O -whole-module-optimization)
if [[ ${1:-} == offline-measure ]]; then
  swiftc $flags -D OFFLINE_MEASURE Index.swift Sleep.swift Core.swift Consumption.swift App.swift -o Release/offline-measure
  exec Release/offline-measure
fi
if [[ ${1:-} == watch ]]; then
  swiftc $flags -D WATCHCHECK Index.swift Sleep.swift Core.swift Consumption.swift App.swift WatchChecks.swift -o Release/watch-check
  Release/watch-check "${2:-}"
  exit 0
fi
if [[ ${1:-} == layout ]]; then
  swiftc $flags -D LAYOUT Index.swift Sleep.swift Core.swift Consumption.swift Mountain.swift Panel.swift ConsumptionView.swift LayoutChecks.swift -o Release/layout-check
  Release/layout-check
  exit 0
fi
if [[ ${1:-} == savings-layout ]]; then
  swiftc -swift-version 5 -D SAVINGS_LAYOUT Index.swift Sleep.swift Core.swift Consumption.swift Mountain.swift Throttle.swift Savings.swift SavingsView.swift SavingsLayoutChecks.swift -o Release/savings-layout
  exec Release/savings-layout
fi
swiftc -swift-version 5 Throttle.swift Savings.swift SavingsChecks.swift -o Release/savings-check
Release/savings-check
swiftc -swift-version 5 Throttle.swift Savings.swift ThrottleChecks.swift -o Release/throttle-check
Release/throttle-check
swiftc $flags -D CHECKS Index.swift Sleep.swift Core.swift Consumption.swift Checks.swift -o Release/check
Release/check
if [[ ${1:-} == test ]]; then exec /bin/zsh "$root/build.sh" watch --silent; fi
app=Release/见微.app
[[ ! -L "$app" && ! -L "$app/Contents" && ! -L "$app/Contents/MacOS" ]] || exit 2
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc $flags Index.swift Sleep.swift Core.swift Consumption.swift Mountain.swift Panel.swift ConsumptionView.swift Throttle.swift Savings.swift SavingsView.swift App.swift -o "$app/Contents/MacOS/Jianwei"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
du -sh "$app"
