// Embedded package commands have their own usage after the outer CLI parses its options.
namespace usehelp;
import std;

fn usage() -> u8[>..] {
    var text: u8[>..] = [];
    text.append("aster use — AI Native Package Manager\n\n");
    text.append("usage:\n");
    text.append("  aster use capabilities [--json]\n");
    text.append("  aster use capability snapshot [--json]\n");
    text.append("  aster use capability watch [--after-generation <n>] [--after-revision <sha256>] [--timeout-ms <ms>] [--json]\n");
    text.append("  aster use doctor [--json]\n");
    text.append("  aster use registry package build <source-directory> --output <package.aix> [--json]\n");
    text.append("  aster use registry package check <package.aix> [--json]\n");
    text.append("  aster use registry package prepare <package.aix> --repository <path> --domain <domain> --output <manifest.json> [--json]\n");
    text.append("  aster use install <publisher/name> --scope-id <id> [--scope-kind <user|workspace>] [--registry-name <name>] [--offline] [--json]\n");
    text.append("  aster use upgrade <publisher/name> --scope-id <id> [--scope-kind <user|workspace>] [--registry-name <name>] [--offline] [--json]\n");
    text.append("  aster use uninstall <publisher/name> --scope-id <id> [--scope-kind <user|workspace>] [--json]\n");
    text.append("  aster use component list|status|install|upgrade|uninstall [args] [--json]\n");
    text.append("  aster use plugin search|inspect [args] [--json]\n");
    text.append("  aster use plugin list-installed|status --scope-id <id> [--scope-kind <user|workspace>] [--json]\n");
    text.append("  aster use plugin plan-install|plan-upgrade|plan-uninstall --scope-id <id> [--scope-kind <user|workspace>] [args] [--json]\n");
    text.append("  aster use plugin plan-enable|plan-disable <publisher/name> --scope-id <id> [--scope-kind <user|workspace>] [--json]\n");
    text.append("  aster use plugin apply-plan --operation-id <id> --plan-digest <sha256> --scope-id <id> [--scope-kind <user|workspace>] --yes [--json]\n");
    text.append("  aster use knowledge search <query> [--limit <n>] [--json]\n");
    text.append("  aster use knowledge usage [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge audit [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge backup <path> [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge verify-backup <path> [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge backup-retention <directory> [--max-backups <n>] [--max-bytes <n>] [--plan-digest <sha256> --yes] [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge plan-restore <path> [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge restore <path> --plan-digest <sha256> --yes [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge restore-status [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use knowledge repair-search-index --yes [--scope-kind <user|workspace>] [--scope-id <id>] [--json]\n");
    text.append("  aster use registry source list [--json]\n");
    text.append("  aster use registry source add <name> (--url <https-url> | --github <owner/repository>) --trust-root <sha256> [source options] [--json]\n");
    text.append("  aster use registry source replace <name> (--url <https-url> | --github <owner/repository>) --trust-root <sha256> --expected-revision <sha256> --yes [source options] [--json]\n");
    text.append("  aster use registry source default|enable|disable|remove <name> --expected-revision <sha256> --yes [--json]\n");
    text.append("  aster use registry cache usage [--registry-name <name>] [--json]\n");
    text.append("  aster use registry cache prune [--registry-name <name>] [cache options] --yes [--json]\n");
    text.append("  aster use state backup <path> [--json]\n");
    text.append("  aster use state verify-backup <path> [--json]\n");
    text.append("  aster use state backup-retention <directory> [--max-backups <n>] [--max-bytes <n>] [--plan-digest <sha256> --yes] [--json]\n");
    text.append("  aster use state plan-restore <backup> [--json]\n");
    text.append("  aster use state restore <backup> --rollback-backup <external-path> --plan-digest <sha256> --yes [--json]\n");
    text.append("  aster use state restore-status [--json]\n");
    text.append("  aster use extension list|inspect|doctor [args] [--json]\n");
    text.append("  aster use extension diagnose <publisher/name> [--history] --scope-id <id> [--scope-kind <user|workspace>] [--json]\n");
    text.append("  aster use extension planning-evidence <publisher/name> [--json]\n");
    text.append("  aster use extension snapshot|watch [--after-generation <n>] [--timeout-ms <ms>] [--json]\n");
    return text;
}

fn commands() -> const u8[:] {
    return "{\"commands\":[\"capabilities\",\"capability\",\"doctor\",\"install\",\"upgrade\",\"uninstall\",\"component\",\"plugin\",\"knowledge\",\"registry\",\"state\",\"extension\"]}";
}
