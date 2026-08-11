//! Deferred-dispatch storage. The payload union is reified at comptime from
//! the bus's event set, so a queued event is one tagged value — no erasure,
//! no allocation beyond the backing list.

const std = @import("std");

/// `union(Event) { onDamage: ArgsTuple(...), ... }` — one field per event,
/// holding that event's argument tuple by value.
pub fn PayloadUnion(comptime Event: type, comptime Events: type) type {
    const tags = @typeInfo(Event).@"enum".fields;
    var names: [tags.len][]const u8 = undefined;
    var types: [tags.len]type = undefined;
    for (tags, &names, &types) |tag, *name, *T| {
        name.* = tag.name;
        T.* = std.meta.ArgsTuple(@field(Events, tag.name));
    }
    return @Union(.auto, Event, &names, &types, &@splat(.{}));
}
