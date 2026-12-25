FROM debian@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -qy wine64=8.0~repack-4 python3-minimal && rm -rf /var/lib/apt/lists/*
RUN apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -qy python3 && rm -rf /var/lib/apt/lists/*
ENV HOME=/tmp WINEPREFIX=/tmp/win WINEDEBUG=-all WINEDLLOVERRIDES=mscoree,mshtml=
USER 65534:65534
