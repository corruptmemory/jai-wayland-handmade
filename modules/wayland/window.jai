Window :: struct {
    id          : Wl_Surface;          // == surface.id; the window's identity key
    width       : s32;          // current size (source of truth; pump updates on configure)
    height      : s32;
    size_dirty  : bool;         // set by the pump when a configure CHANGES the size; consumers (Input) emit a resize event and clear it
    xdg_surface : Xdg_Surface;
    toplevel    : Xdg_Toplevel;

}
