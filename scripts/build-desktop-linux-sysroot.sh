#!/bin/sh
# Collect Debian's signed release metadata, then extract the verified ABI packages.
set -eu
cd /output
case "$1" in
  metadata)
    touch /tmp/status
    apt-get update -o APT::Update::Error-Mode=any -o Acquire::Retries=3
    apt-get --print-uris -o Dir::State::status=/tmp/status install --download-only \
      -y --no-install-recommends libwebkit2gtk-4.1-dev libgtk-3-dev \
      libayatana-appindicator3-dev librsvg2-dev libxdo-dev libx11-dev libssl-dev > uris
    awk '/^\x27/ {split($2,name,"_"); print name[1]}' uris > packages
    apt-cache -o Dir::State::status=/tmp/status show --no-all-versions $(cat packages) > records
    ;;
  extract)
    mkdir -p /tmp/root
    for pkg in archives/*.deb; do
      dpkg-deb -x "$pkg" /tmp/root
    done
    cd /tmp/root
    tar -cf - lib/*-linux-gnu usr/lib/*-linux-gnu usr/include usr/share/pkgconfig | tar -C /output -xf -
    touch /output/ready
    ;;
  *) exit 2 ;;
esac
