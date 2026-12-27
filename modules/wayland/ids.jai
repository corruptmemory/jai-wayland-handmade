

// Allocate the next client-side object ID.
// Returns 0 after a log_error when the allocator is uninitialised or the client
// id space is exhausted. 0 is never a valid client id, so a request that uses it
// fails loudly at the compositor rather than aliasing wl_display (id 1) or a
// server-allocated id.
allocate_id :: () -> u32 {
    if next_id <= 1 {
        log_error("Wayland client object ID allocator was not initialized past wl_display id=1 (next_id=%)", next_id);
        return 0;
    }
    if next_id >= WAYLAND_SERVER_ID_START {
        log_error("Wayland client object ID space exhausted (next_id=%)", next_id);
        return 0;
    }

    id := next_id;
    next_id += 1;
    return id;
}
