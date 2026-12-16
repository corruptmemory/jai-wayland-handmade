// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "POSIX";
#import "String";
WC :: #import "Wayland_Client";

main :: () {
    print("=== Connection Tests ===\n\n");

    test_connection();
    test_basic_session();

    print("\n=== All connection tests passed ===\n");
}

test_connection :: () {
    conn: WC.Connection;
    assert(WC.wayland_connect(*conn), "failed to connect to the wayland server");
    WC.wayland_disconnect(*conn);
    print("  PASS: connection\n");
}

test_basic_session :: () {
    sess: WC.Wayland_Session;
    assert(WC.wayland_connect(*sess), "failed to connect to the wayland server");
    WC.discover_globals(*sess);
    WC.dump_globals(*sess);
    WC.wayland_disconnect(*sess);
    print("  PASS: basic_session\n");
}
