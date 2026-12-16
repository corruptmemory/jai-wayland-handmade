// TODO(jim): Should look for a way to not use basic if possible.
#import "Basic";
#import "POSIX";
#import "wayland";

#load "connection.jai";
#load "window.jai";
#load "session.jai";
#load "registry.jai";

// True when WAYLAND_DISPLAY is set (a Wayland session); false under X11 (an X11
// app on XWayland sees DISPLAY, not WAYLAND_DISPLAY). getenv returns a null *u8
// when unset.
running_wayland :: () -> bool {
    wd := getenv("WAYLAND_DISPLAY");
    if !wd  return false;
    return to_string(wd).count > 0;
}
