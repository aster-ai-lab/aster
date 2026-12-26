#!/bin/bash
# Run as the live desktop user from an empty, writable build disk.
set -euo pipefail
umask 022
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin LC_ALL=C.UTF-8
test "$(uname -sm)" = 'Linux x86_64'
test "$(getconf GNU_LIBC_VERSION)" = 'glibc 2.31'
grep '^dist_id=Kylin-Desktop-V10-SP1-2503-Release-20250430-X86_64-' /etc/.kyinfo
sha256sum -c SHA256SUMS
mkdir k-work
cd k-work
mkdir tmp home gcc9 runtime src
{
    grep '^dist_id=' /etc/.kyinfo
    uname -smr
    getconf GNU_LIBC_VERSION
    gcc --version | head -1
    id -u
} | tee system.txt
cp ../SHA256SUMS inputs.sha256
tar xzf ../python.tgz
tar xzf ../source.tgz -C src
# Only the compiler needs glibc >= 2.35. Do not install any system packages.
dpkg-deb --fsys-tarfile ../compiler-libc.deb | tar -xf - -C runtime \
    ./lib/x86_64-linux-gnu/{ld-linux-x86-64.so.2,libc.so.6,libm.so.6} ./usr/share/doc/libc6/copyright
# The stock GCC 9 cpuid.h lacks an include guard. K includes it twice.
printf '%s\n' '#pragma once' '#include_next <cpuid.h>' > gcc9/cpuid.h
cat > cc <<'CC'
#!/bin/sh
echo "guest gcc $* -O0" >> "$HOME/gcc.log"
exec /usr/bin/gcc "$@" -O0
CC
chmod 755 cc
export GROK_COMMIT="$(cat ../revision)"
export PATH="$PWD/python/bin:/usr/bin:/bin" TMPDIR="$PWD/tmp" HOME="$PWD/home"
unset LD_LIBRARY_PATH LD_PRELOAD
python3 -IBu ../build.py 2>&1 | tee compile.log
test -s home/gcc.log
bash ../verify.sh
