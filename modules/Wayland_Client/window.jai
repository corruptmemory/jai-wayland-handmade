
Window :: struct {
    id          : u32;          // == surface.id; the window's identity key
    width       : s32;          // current size (source of truth; pump updates on configure)
    height      : s32;
    size_dirty  : bool;         // set by the pump when a configure CHANGES the size; consumers (Input) emit a resize event and clear it
    surface     : Wl_Surface;
    xdg_surface : Xdg_Surface;
    toplevel    : Xdg_Toplevel;

    // Per-window dmabuf negotiation result, kept for slot (re)allocation.
    wl_dmabuf_info: Dmabuf_Info;              // bound zwp_linux_dmabuf_v1 + advertised formats
    wl_format:      u32;                         // chosen DRM fourcc
    wl_modifier:    u64;                         // chosen DRM modifier

    // Explicit sync (wp_linux_drm_syncobj_v1), decided in wl_window_init_gl. When on,
    // every buffer commit carries acquire/release points, wl_finish_frame exports a
    // GL fence instead of calling glFinish, and a slot is reused only once its release
    // point has signalled (the protocol makes wl_buffer.release undefined).
    wl_explicit_sync:     bool;
    wl_syncobj_surface:   Wp_Linux_Drm_Syncobj_Surface_V1;

    // wp_viewport crops the bucketed buffer to the logical surface size.
    wl_viewport:      Wp_Viewport;
    wl_have_viewport: bool;

    // Set by the pump on xdg_toplevel.close. Read by Simp.window_should_close
    // (and, once wired, by Input to emit .QUIT).
    wl_close_requested: bool;

    // Vsync pacing for the asynchronous present. wl_pending_frame_callback is the
    // id of the in-flight wl_surface.frame callback (the PREVIOUS frame's); the
    // pump sets wl_frame_done when its wl_callback.done arrives. wl_present_and_pace
    // throttles on the PREVIOUS callback (already fired for a CPU-bound app → no
    // wait; not yet for a fast app → capped to vsync). See
    // docs/plans/2026-05-31-wayland-async-present.md.
    wl_pending_frame_callback: u32;
    wl_frame_done: bool;

    // Set when a present timed out waiting for this window's frame callback —
    // i.e. the compositor is not presenting this surface (occluded: a hidden tab
    // in a Hyprland group, minimized, or on another workspace), so it sends no
    // wl_surface.frame callbacks. While starved, wl_present_and_pace does not
    // block on this window's callback, so a VISIBLE sibling keeps full vsync
    // pacing. Only a genuine timeout sets it: a configure/close interrupting the
    // wait is an app turn, not occlusion. Cleared by the router when ANY frame
    // callback this window allocated fires — the one being paced on, or a late
    // one from wl_orphaned_frame_callbacks — since either proves the surface is
    // being presented again. See wl_present_and_pace.
    wl_pacing_starved: bool;

    // Frame-callback ids a pacing wait gave up on (timeout, or an app-turn bail)
    // whose wl_callback.done may STILL arrive. When one does, the router clears
    // wl_pacing_starved and recycles the id. Matching only the CURRENT pending id
    // latched starvation forever: a starved window polls with timeout 0, so each
    // frame abandoned its id before its done arrived and no done ever matched.
    // Bounded by WL_ORPHANED_CALLBACK_CAP; see wl_orphan_frame_callback.
    wl_orphaned_frame_callbacks: [..] u32;
}

