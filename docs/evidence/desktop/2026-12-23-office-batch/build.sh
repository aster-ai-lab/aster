set -e
export D=$PWD/apps/$1
export T=/tmp/aster-batch/$1
mkdir -p "$T"
(cd packages/office && node --input-type=module < "$D/apps/web/scripts/office/fixtures.mjs")
(cd "$D/apps/web";node --input-type=module -e 'import { build } from "vite";await build({build:{outDir:process.env.T+"/dist",emptyOutDir:true,rolldownOptions:{input:"scripts/office/index.html"}}})')
(cd "$D";cargo build --locked -p aster-cli --all-features --bin aster-client)
