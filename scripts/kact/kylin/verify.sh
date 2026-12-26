#!/bin/bash
set -euo pipefail
mkdir results
cp system.txt inputs.sha256 compile.log home/gcc.log candidate/{pair.json,cli-input.json,agent.json,client.lock} results/
python3 -IBu ../verify.py 2>&1 | tee results/install.log
(cd install/bin; sha256sum -c SHA256SUMS)
python3 -IB src/scripts/check-glibc-symbols.py --max 2.31 install/bin/aster install/bin/aster-acp | tee results/glibc.txt
python3 -IB ../k_pty.py "$PWD/install/bin/aster" --timeout 180 | tee results/pty.json
(cd results; sha256sum * > SHA256SUMS)
sync
echo 'PASS Kylin native K pair'
