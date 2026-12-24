#!/bin/sh
# Collect Debian's signed release metadata, then extract the verified ABI packages.
set -eu
if [ "$1" = vm-metadata ]; then
  case "$2" in amd64|arm64) ;; *) exit 2 ;; esac
  # Resolve the target ABI without using the VM's installed packages or changing its APT sources.
  keyring=/usr/share/keyrings/debian-archive-keyring.gpg
  if [ ! -r "$keyring" ]; then
    apt-get download debian-archive-keyring
    dpkg-deb -x debian-archive-keyring_*.deb keys
    keyring="$PWD/keys$keyring"
  fi
  mkdir -p lists/partial archives/partial empty
  cat >sources.list <<EOF
deb [signed-by=$keyring] https://deb.debian.org/debian bookworm main
deb [signed-by=$keyring] https://deb.debian.org/debian bookworm-updates main
deb [signed-by=$keyring] https://deb.debian.org/debian-security bookworm-security main
EOF
  export APT_CONFIG="$PWD/apt.conf"
  cat >apt.conf <<EOF
Dir::Etc::Parts "$PWD/empty";
Dir::Etc::main "/dev/null";
Dir::Etc::sourcelist "$PWD/sources.list";
Dir::Etc::sourceparts "$PWD/empty";
Dir::State::lists "$PWD/lists";
Dir::Cache "$PWD";
APT::Architecture "$2";
APT::Architectures { "$2"; };
Acquire::Languages "none";
Debug::NoLocking "true";
EOF
  status="$PWD/status"
  set -- metadata
else
  cd /output
  status=/tmp/status
fi
case "$1" in
  metadata)
    touch "$status"
    apt-get update -o APT::Update::Error-Mode=any -o Acquire::Retries=3
    apt-get --print-uris -o Dir::State::status="$status" install --download-only \
      -y --no-install-recommends libwebkit2gtk-4.1-dev libgtk-3-dev \
      libayatana-appindicator3-dev librsvg2-dev libxdo-dev libx11-dev libssl-dev > uris
    awk '/^\x27/ {split($2,name,"_"); print name[1]}' uris > packages
    apt-cache -o Dir::State::status="$status" show --no-all-versions $(cat packages) > records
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
