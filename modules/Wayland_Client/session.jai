
Wayland_Session :: struct {
    using conn: Connection;
    registry: Wl_Registry;
    compositor: Wl_Compositor;
    wm_base: Xdg_Wm_Base;
    globals: [..] Global_Info;
    // Persistent receive buffer: messages read from the socket but not yet
    // peeked/consumed survive across `for session()` calls. A fresh local
    // buffer per call would silently drop any message that was coalesced into
    // the same socket read as the message a loop body broke on.
    recv: ReceiveBuffer;
    // Where a roundtrip drain sends a message that is neither its sync nor one of
    // its own objects (see route_foreign). Null in a bare session.
    foreign_handler: Foreign_Message_Handler;
    // Destroyed objects whose late events can carry fds, oldest first (see
    // note_zombie).

    id_cache: Id_Cache;

    windows: [..] Window;

    zombies: [MAX_ZOMBIES] Zombie;
    zombie_count: s32;
}

#add_context wayland_session: *Wayland_Session;

wayland_receive :: (sess: *Wayland_Session) -> s64 {
    return wayland_receive(sess, *sess.recv);
}
