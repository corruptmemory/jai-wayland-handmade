Global_Info :: struct {
    name: u32;
    interface_name: string;   // heap-allocated copy, stable after return
    version: u32;
}

// Sends wl_display.get_registry and wl_display.sync on sess, then reads into recv
// until the sync callback's done, adding each advertised global to globals
// (interface names are copied with the current allocator). Returns the
// registry's id, which wl_registry_bind needs. Messages are consumed up to and
// including that done; every byte after it stays in recv for the caller's next
// read. ok is false when the connection closes first or the compositor sends
// wl_display.error, with one error logged either way.
discover_globals :: (sess: *Wayland_Session) -> registry_id: u32, ok: bool {
    new_context := context;
    new_context.allocator = sess.allocator;
    push_context new_context {
        display := init_display(sess);

        registry_id := allocate_id(sess);
        sync_id := allocate_id(sess);

        batch: MessageBuilder;
        wl_display_get_registry(*batch, *display, registry_id);
        wl_display_sync(*batch, *display, sync_id);
        if !wayland_send(sess, *batch)  return registry_id, false;

        while true {
            ok, reader := receive_peek_message(*sess.recv);
            while ok {
                if reader.object_id == registry_id && reader.opcode == WL_REGISTRY_GLOBAL {
                    gname := read_u32(*reader);
                    iface := read_string(*reader);
                    ver := read_u32(*reader);
                    array_add(*sess.globals, .{
                        name = gname,
                        interface_name = copy_string(iface),
                        version = ver,
                    });
                } else if reader.object_id == sync_id && reader.opcode == WL_CALLBACK_DONE {
                    receive_consume_message(*sess.recv, reader.size);
                    return registry_id, true;
                } else if reader.object_id == 1 && reader.opcode == WL_DISPLAY_ERROR {
                    err_obj := read_u32(*reader);
                    err_code := read_u32(*reader);
                    err_msg := read_string(*reader);
                    log_error("Wayland registry discovery: wl_display.error object=% code=%: %", err_obj, err_code, err_msg);
                    receive_consume_message(*sess.recv, reader.size);
                    return registry_id, false;
                }

                receive_consume_message(*sess.recv, reader.size);
                ok, reader = receive_peek_message(*sess.recv);
            }

            if wayland_receive(sess) <= 0  break;
        }
        // wayland_receive logged the cause of the result <= 0 that ended the loop.
        return registry_id, false;
    }
}

// discover_globals on the context's session: reads into the session's receive
// buffer, fills its globals and records its registry. A failure also marks the
// session's connection lost. Runs once, on a fresh session (init_wayland_session
// calls it): its drain consumes every message before its sync, so on a session
// with other objects it would drop their events, fds included. A session that
// already has a registry is refused with one logged error, before anything is
// sent or read.
discover_globals :: () -> registry_id: u32, ok: bool {
    s := context.wayland_session;
    if s.registry.id != 0 {
        log_error("Wayland discover_globals: the session already has registry %; a second discovery would drop other objects' messages and their fds, so it is refused", s.registry.id);
        return 0, false;
    }
    registry_id, ok := discover_globals(*s.sess);
    if !ok  s.connection_lost = true;
    s.registry = Wl_Registry.{ id = registry_id };
    return registry_id, ok;
}

dump_globals :: (sess: *Wayland_Session) {
    for g: sess.globals {
        log("-- %", g);
    }
}

// Look up a global by interface name.
get_global :: (globals: [] Global_Info, iface_name: string) -> Global_Info, bool {
    for globals {
        if it.interface_name == iface_name  return it, true;
    }
    return .{}, false;
}

// Same as above, but uses the context session.
get_global :: (iface_name: string) -> Global_Info, bool {
    for context.wayland_session.globals {
        if it.interface_name == iface_name  return it, true;
    }
    return .{}, false;
}

// Overload 1: common case — pass the struct, type known at compile time.
// Version negotiated automatically as min(advertised, supported).
wl_registry_bind :: (batch: *MessageBuilder, self: *Wl_Registry, target: *$T/interface Versionable) -> bool {
    return wl_registry_bind(batch, self, target.id, type_info(T));
}

// Overload 2: explicit type + id
wl_registry_bind :: (batch: *MessageBuilder, self: *Wl_Registry, id: u32, $T: Type) -> bool {
    return wl_registry_bind(batch, self, id, type_info(T));
}

// Overload 3: fully dynamic — id + *Type_Info.
// Binds the FIRST global advertising the type's interface (get_global), which is
// right for singletons (wl_compositor, xdg_wm_base, ...). For an interface the
// compositor can advertise several times (wl_output, wl_seat), loop over the
// globals and use overload 4.
wl_registry_bind :: (batch: *MessageBuilder, self: *Wl_Registry, id: u32, ti: *Type_Info) -> bool {
    md, found := find_type_metadata(ti);
    if !found return false;

    gi, gfound := get_global(md.interface_name);
    if !gfound return false;

    return wl_registry_bind(batch, self, gi, id, ti);
}

// Overload 4: bind the specific global the caller names by its Global_Info.
// Several globals can share an interface name (one wl_output per monitor, one
// wl_seat per seat), each with its own compositor-assigned gi.name; binding each
// of them needs the Global_Info, since get_global() only finds the first.
// The one place the wl_registry.bind wire bytes are written. Pure wire: reads
// no context session.
// Wire: header, gi.name u32, interface string, min(gi.version, supported) u32, id u32.
wl_registry_bind :: (batch: *MessageBuilder, self: *Wl_Registry, gi: Global_Info, id: u32, ti: *Type_Info) -> bool {
    md, found := find_type_metadata(ti);
    if !found return false;

    version: u32 = ifx gi.version < md.version then gi.version else md.version;

    buf: [MAX_MESSAGE_SIZE] u8;
    offset: u32 = HEADER_SIZE;
    write_u32(buf.data + offset, gi.name); offset += 4;
    offset += write_string(buf.data + offset, md.interface_name);
    write_u32(buf.data + offset, version); offset += 4;
    write_u32(buf.data + offset, id); offset += 4;
    pack_header(buf.data, self.id, WL_REGISTRY_BIND, offset);
    message_queue(batch, buf.data, offset);
    return true;
}

// Initialize a wl_display proxy. Always ID 1.
// Advances the ID allocator past 1 so subsequent allocate_id calls start at 2.
init_display :: (sess: *$T/interface Connection) -> Wl_Display {
    display: Wl_Display;
    display.id = 1;
    if sess.next_id <= 1  sess.next_id = 2;
    return display;
}
