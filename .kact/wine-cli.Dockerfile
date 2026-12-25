# The Windows TUI imports bcryptprimitives.dll, unavailable in Wine 8.
FROM debian@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -qy wine64=10.0~repack-6 python3 && rm -rf /var/lib/apt/lists/*
ENV HOME=/tmp WINEPREFIX=/tmp/win WINEDEBUG=-all WINEDLLOVERRIDES=mscoree,mshtml=
USER 65534:65534
