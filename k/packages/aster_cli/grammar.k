namespace grammar;

struct Command {
    index: i64,
    name: const u8[:],
    path: const u8[:],
    aliases: const u8[:] = "",
    alternate: const u8[:] = "",
    order: i64 = 999,
    about: const u8[:] = "",
    detail: const u8[:] = "",
    before: const u8[:] = "",
    after: const u8[:] = "",
    required: bool = false,
    hidden: bool = false,
    exclusive: bool = false,
    depth: i64,
    parent: i64,
    first: i64,
    end: i64,
    next: i64,
}

struct Argument {
    id: const u8[:],
    short: const u8[:] = "",
    long: const u8[:] = "",
    short_aliases: const u8[:] = "",
    aliases: const u8[:] = "",
    environment: const u8[:] = "",
    display: const u8[:] = "",
    help: const u8[:] = "",
    detail: const u8[:] = "",
    hidden: bool = false,
    positional: bool = false,
    required: bool = false,
    multiple: bool = false,
    minimum: i64 = 0,
    maximum: i64 = 0,
    hint: const u8[:] = "",
    value_name: const u8[:] = "",
    fallback: const u8[:] = "",
    order: i64 = 999,
    choices: i64 = 0,
    limit: i64 = 0,
    conflicts: const u8[:] = "",
}

struct Choice {
    name: const u8[:],
    help: const u8[:] = "",
    hidden: bool = false,
}
