namespace sdk;
import std;
import aster_core;
import .sdk;
import .sdk_governance;

fn worker_agents(app: const Agent&, id: i64) -> workers::Spec[>..] {
    if !valid(app, id) { return []; }
    return workers::select(app.workers, id);
}

fn publish_workers(app: Agent&, id: i64) {
    let host: tools::HostFeatures& = app.sessions[id].host;
    host.worker_names.clear();
    for record in app.workers {
        if record.owner == id && !record.worker.hidden { format(host.worker_names, ",\"", record.worker.name[..], "\""); }
    }
}

fn register_worker_agent(app: Agent&, id: i64, profile: const workers::Spec&) -> bool {
    if !governance_idle(app, id) || !workers::valid(profile, app.model_id) { return false; }
    var count = 0;
    var found = false;
    for record, i in app.workers {
        if record.owner != id { continue; }
        if record.worker.name[..] == profile.name[..] {
            app.workers[i].worker = profile;
            found = true;
            break;
        }
        count++;
    }
    if !found {
        if count >= workers::MAX_WORKERS { return false; }
        app.workers.push(workers::Registration { owner: id, worker: profile });
    }
    publish_workers(app, id);
    return true;
}

fn unregister_worker_agent(app: Agent&, id: i64, name: const u8[:]) -> bool {
    if !governance_idle(app, id) || name.len == 0 || !workers::remove(app.workers, id, name) { return false; }
    publish_workers(app, id);
    return true;
}
