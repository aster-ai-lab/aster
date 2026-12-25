namespace sdk;
import std;
import aster_core;
import json;

const SDK_CAPABILITIES_SCHEMA_V2 = "aster/sdk-capabilities/v2";
enum CapabilityTier { Baseline, Advanced }

struct Operation { id: u8[..80] = "" }

struct SdkCapability {
    id: u8[..64] = "",
    category: u8[..64] = "",
    description: u8[..512] = "",
    operations: Operation[..16] = [],
    host_owned: bool,
    tier: CapabilityTier,
}

fn sdk_capabilities_schema() -> const u8[:] { return SDK_CAPABILITIES_SCHEMA_V2; }

fn tier_name(tier: CapabilityTier) -> const u8[:] {
    match tier {
        .Baseline => { return "baseline"; },
        .Advanced => { return "advanced"; },
    }
}

fn descriptor(list: SdkCapability[>..]&, baseline: bool, tier: CapabilityTier, host: bool, id: const u8[:],
              category: const u8[:], description: const u8[:], operations: const u8[:]) {
    if baseline && tier_name(tier) != "baseline" { return; }
    var item = SdkCapability { host_owned: host, tier: tier, .. };
    item.id.append(id);
    item.category.append(category);
    item.description.append(description);
    for name in split(operations, ' ') {
        var op = Operation { .. };
        op.id.append(name);
        item.operations.push(op);
    }
    list.push(item);
}

fn serialized(items: const SdkCapability[:]) -> u8[>..] {
    var out = str("[");
    for item, i in items {
        if i > 0 { out.push(','); }
        format(out, "{\"id\":", value::quoted(item.id)[..], ",\"category\":", value::quoted(item.category)[..],
            ",\"description\":", value::quoted(item.description)[..], ",\"host_owned\":", item.host_owned,
            ",\"tier\":\"", tier_name(item.tier), "\",\"operations\":[");
        for op, j in item.operations {
            if j > 0 { out.push(','); }
            json::format_string(out, op.id);
        }
        out.append("]}");
    }
    out.push(']');
    return out;
}
