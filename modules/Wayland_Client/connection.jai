FP :: #import "Flat_Pool";
#import "Socket";

WAYLAND_SERVER_ID_START :: 0xff000000;

// sockaddr_un is not in Jai's Socket module — define manually.
// Matches struct sockaddr_un from <sys/un.h> on Linux.
sockaddr_un :: struct {
    sun_family: u16;
    sun_path: [108] u8;
}

Connection :: struct {
    socket_fd: s32 = -1;
    next_id: u32 = 1;
    // Set true once the socket is closed (wayland_receive <= 0) or the
    // compositor sends wl_display.error. The drain exits; consumers can check
    // this after their loop to detect disconnection.
    connection_lost: bool;

    // All connection, and connection-adjacent data goes into the same
    // pool and will be cleaned up in one go. So o need to free stuff here
    pool: FP.Flat_Pool;
    allocator: Allocator;
}

// Connect to the Wayland compositor via Unix socket.
// Path: $XDG_RUNTIME_DIR / $WAYLAND_DISPLAY (defaults to "wayland-0").
// Returns true on success, false on failure (socket_fd remains -1).
wayland_connect :: (conn: *$T/interface Connection) -> bool {
    runtime_dir_ptr := getenv("XDG_RUNTIME_DIR");
    if runtime_dir_ptr == null  return false;
    runtime_dir := to_string(runtime_dir_ptr);

    display_name := "wayland-0";
    display_ptr := getenv("WAYLAND_DISPLAY");
    if display_ptr display_name = to_string(display_ptr);

    addr := sockaddr_un.{ sun_family = AF_LOCAL };
    path := tprint("%/%", runtime_dir, display_name);
    if path.count >= size_of(type_of(addr.sun_path)) return false;  // sun_path limit

    fd := socket(AF_LOCAL, .STREAM, cast(IPPROTO) 0);
    if fd < 0  return false;

    memcpy(addr.sun_path.data, path.data, path.count);
    addr.sun_path[path.count] = 0;  // NUL terminate

    result := connect(fd, cast(*sockaddr) *addr, cast(socklen_t)(2 + path.count + 1));
    if result < 0 {
        close(fd);
        return false;
    }

    conn.socket_fd = fd;
    FP.init(*conn.pool);
    conn.allocator.proc = FP.flat_pool_allocator_proc;
    conn.allocator.data = *conn.pool;
    return true;
}

// A stateful ID recycler for short-lived Wayland objects (e.g. wl_callback).
//
// Mutter (and libwayland in general) requires client-allocated IDs to be
// strictly sequential — no gaps. Pre-reserving a block by advancing next_id
// violates this: the compositor rejects the first message whose new_id skips
// any value. Id_Cache avoids this by falling back to allocate_id() when all
// cached entries are live. Destroyed IDs are marked reusable via cache_free and
// returned on the next allocation without touching next_id.
Cached_Id :: struct {
    id:   u32;
    live: bool;
}

Id_Cache :: struct {
    entries: [..] Cached_Id;
}

// Allocate an ID: reuse a dead cached entry, or fall back to sequential allocation.
cache_alloc :: (cache: *Id_Cache, conn: *Connection) -> u32 {
    for * entry: cache.entries {
        if !entry.live {
            entry.live = true;
            return entry.id;
        }
    }

    id := allocate_id(conn);
    if id == 0  return 0;  // allocate_id logged why; a failed id never enters the cache
    array_add(*cache.entries, .{ id = id, live = true });
    return id;
}

// Mark a destroyed ID reusable. The ID must belong to this cache and be live;
// a double free or an unknown id is logged and changes nothing.
cache_free :: (cache: *Id_Cache, id: u32) {
    for * entry: cache.entries {
        if entry.id == id {
            if !entry.live {
                log_error("Wayland ID cache double free: id=%", id);
                return;
            }
            entry.live = false;
            return;
        }
    }

    log_error("Wayland ID cache free of unknown id=%", id);
}

// Close the Wayland connection.
wayland_disconnect :: (conn: *$T/interface Connection) {
    if conn.socket_fd >= 0 {
        close(conn.socket_fd);
        conn.socket_fd = -1;
        conn.connection_lost = true;
        // Clear all the memory for "connection-related" data
        FP.reset(*conn.pool, overwrite_memory=true);
        // Return the stuff to the OS.
        FP.fini(*conn.pool);
    }
}

// Allocate the next client-side object ID.
// Returns 0 after a log_error when the allocator is uninitialised or the client
// id space is exhausted. 0 is never a valid client id, so a request that uses it
// fails loudly at the compositor rather than aliasing wl_display (id 1) or a
// server-allocated id.
allocate_id :: (conn: *$T/interface Connection) -> u32 {
    if conn.next_id <= 1 {
        log_error("Wayland client object ID allocator was not initialized past wl_display id=1 (next_id=%)", conn.next_id);
        return 0;
    }
    if conn.next_id >= WAYLAND_SERVER_ID_START {
        log_error("Wayland client object ID space exhausted (next_id=%)", conn.next_id);
        return 0;
    }

    id := conn.next_id;
    conn.next_id += 1;
    return id;
}
