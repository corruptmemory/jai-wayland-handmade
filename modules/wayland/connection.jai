// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Wayland Unix socket connection and object ID allocator.

#import "Basic";
#import "Socket";
#import "POSIX";

// sockaddr_un is not in Jai's Socket module — define manually.
// Matches struct sockaddr_un from <sys/un.h> on Linux.
sockaddr_un :: struct {
    sun_family: u16;
    sun_path: [108] u8;
}

// Wayland connection: socket fd and object ID allocator.
Connection :: s32;

// Outgoing message batch buffer.
Send_Buffer :: struct ($MMS: u32 = MAX_MESSAGE_SIZE * 2, $MFDS: u32 = MAX_FDS_OUT) {
    out_buf: [MMS] u8;
    out_used: u32;
    out_fds: [MFDS] s32;
    out_fds_count: u32;
}

// Incoming message receive buffer.
Receive_Buffer :: struct ($MMS: u32 = MAX_MESSAGE_SIZE * 4, $MFDS: u32 = MAX_FDS_OUT) {
    in_buf: [MMS] u8;
    in_used: u32;
    in_read: u32;
    in_fds: [MFDS] s32;
    in_fds_count: u32;
    in_fds_read: u32;
}

// Connect to the Wayland compositor via Unix socket.
// Path: $XDG_RUNTIME_DIR / $WAYLAND_DISPLAY (defaults to "wayland-0").
// Returns true on success, false on failure (socket_fd remains -1).
wayland_connect :: () -> bool {
    runtime_dir_ptr := getenv("XDG_RUNTIME_DIR");
    if runtime_dir_ptr == null  return false;
    runtime_dir := to_string(runtime_dir_ptr);

    display_name: string;
    display_ptr := getenv("WAYLAND_DISPLAY");
    if display_ptr != null {
        display_name = to_string(display_ptr);
    } else {
        display_name = "wayland-0";
    }

    path := tprint("%/%", runtime_dir, display_name);
    if path.count >= 108  return false;  // sun_path limit

    fd := socket(AF_LOCAL, .STREAM, cast(IPPROTO) 0);
    if fd < 0  return false;

    addr := sockaddr_un.{ sun_family = AF_LOCAL };
    memcpy(addr.sun_path.data, path.data, path.count);
    addr.sun_path[path.count] = 0;  // NUL terminate

    result := connect(fd, cast(*sockaddr) *addr, cast(socklen_t)(2 + path.count + 1));
    if result < 0 {
        close(fd);
        return false;
    }

    connection = fd;
    return true;
}

WAYLAND_SERVER_ID_START :: 0xff000000;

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
wayland_disconnect :: (conn: *Connection) {
    if connection >= 0 {
        close(connection);
        connection = -1;
    }
}

// --- New API: ReceiveBuffer helpers ---

// Peek at the next incoming message header.
// Returns pointer to message data and its size, or null/0 if incomplete.
receive_peek_message :: () -> Payload_Header, bool {
    available := receive_buffer.in_used - receive_buffer.in_read;
    if available < HEADER_SIZE  return {}, false;
    src := receive_buffer.in_receive_buffer.data + receive_buffer.in_read;
    header, pos := peek_unpack_header();
    if available < header.size {
        set_recv_buffer_pos(pos);
        return {}, false;
    }
    return header, true;
}

// Advance the read cursor past a consumed message.
receive_consume_message :: (size: u32) {
    receive_buffer.in_read += size;
}

// Closes every fd still queued in buf and empties the queue. For a buffer whose
// connection is being torn down: the fds belong to messages nobody will decode.
receive_close_unread_fds :: () {
    while receive_buffer.in_fds_read < receive_buffer.in_fds_count {
        close(receive_buffer.in_fds[receive_buffer.in_fds_read]);
        receive_buffer.in_fds_read += 1;
    }
    receive_buffer.in_fds_read  = 0;
    receive_buffer.in_fds_count = 0;
}

// --- New API: Send/Receive ---

wayland_send :: () -> bool {
    if send_buffer.out_used == 0  return true;

    cmsg_buf: [CMSG_BUF_SIZE] u8;
    sent: u32 = 0;
    while sent < send_buffer.out_used {
        iov := iovec.{ iov_base = send_buffer.out_buf.data + sent, iov_len = cast(u64)(send_buffer.out_used - sent) };
        msg := msghdr.{ msg_iov = *iov, msg_iovlen = 1 };

        // Ancillary data for fd passing, on the first sendmsg only.
        if sent == 0 && send_buffer.out_fds_count > 0 {
            fd_data_size := cast(int)(send_buffer.out_fds_count * size_of(s32));
            msg.msg_control = cmsg_buf.data;
            msg.msg_controllen = cast(u64) CMSG_SPACE(fd_data_size);

            cmsg := CMSG_FIRSTHDR(*msg);
            cmsg.cmsg_level = SOL_SOCKET;
            cmsg.cmsg_type = cast(s32) SCM.RIGHTS;
            cmsg.cmsg_len = cast(u64) CMSG_LEN(fd_data_size);
            memcpy(CMSG_DATA(cmsg), cast(*u8) send_buffer.out_fds.data, fd_data_size);
        }

        bytes_sent := sendmsg(connection, *msg, MSG.NOSIGNAL);
        if bytes_sent <= 0 {
            err := errno();
            if bytes_sent < 0 && err == EINTR  continue;  // interrupted before any byte moved: retry

            log_error("Wayland sendmsg returned % (errno %) after % of % bytes; the % unsent bytes stay in the batch", bytes_sent, err, sent, send_buffer.out_used, send_buffer.out_used - sent);
            if sent > 0 {
                // Drop the prefix that did go out, fds included: they left with it.
                remaining := send_buffer.out_used - sent;
                for i: 0..(cast(s64) remaining) - 1  send_buffer.out_buf[i] = send_buffer.out_buf[(cast(s64) sent) + i];
                send_buffer.out_used = remaining;
                send_buffer.out_fds_count = 0;
            }
            return false;
        }
        sent += cast(u32) bytes_sent;
    }

    send_buffer.out_used = 0;
    send_buffer.out_fds_count = 0;
    return true;
}

// Read incoming data into a ReceiveBuffer via the connection socket.
// Returns the number of bytes read, or <= 0 when the connection is lost, and
// every <= 0 result is logged with its cause (callers treat <= 0 as a lost
// connection, but are not the only signal):
//   0  the peer closed the socket, or the buffer is full of one unread partial
//      message (a message larger than the buffer), which nothing can complete;
//  -1  recvmsg failed (errno logged; EINTR is retried, not reported), the
//      control data was truncated (MSG_CTRUNC), or more fds arrived than the
//      incoming fd queue holds. In the last two the fd queue no longer lines up
//      with the messages that reference it, so the connection is unusable.
wayland_receive :: () -> s64 {
    // Compact the incoming message buffer: move unread data to front.
    available := recv_buffer.in_used - recv_buffer.in_read;
    if recv_buffer.in_read > 0 && available > 0 {
        src := recv_buffer.in_buf.data + recv_buffer.in_read;
        dst := recv_buffer.in_buf.data;
        for i: 0..cast(s64)(available - 1) {
            dst[i] = src[i];
        }
    }
    recv_buffer.in_used = available;
    recv_buffer.in_read = 0;

    // Compact the incoming fd queue.
    fds_available := recv_buffer.in_fds_count - recv_buffer.in_fds_read;
    if recv_buffer.in_fds_read > 0 && fds_available > 0 {
        for i: 0..cast(s64)(fds_available - 1) {
            recv_buffer.in_fds[i] = recv_buffer.in_fds[recv_buffer.in_fds_read + cast(u32) i];
        }
    }
    recv_buffer.in_fds_count = fds_available;
    recv_buffer.in_fds_read = 0;

    // A buffer still full after compaction holds one unread partial message that
    // fills all of it. There is no room to read the rest, and a zero-length
    // recvmsg on a live, quiet socket would block rather than return.
    if recv_buffer.in_used >= recv_buffer.in_buf.count {
        log_error("Wayland receive buffer is full: % unread bytes and no complete message (an incoming message larger than the buffer?); the connection cannot make progress", recv_buffer.in_used);
        return 0;
    }

    // Set up iovec for remaining buffer space.
    iov := iovec.{ iov_base = recv_buffer.in_buf.data + recv_buffer.in_used, iov_len = cast(u64)(recv_buffer.in_buf.count - recv_buffer.in_used) };
    msg := msghdr.{ msg_iov = *iov, msg_iovlen = 1 };

    // Set up ancillary data buffer for receiving fds.
    cmsg_buf: [CMSG_BUF_SIZE] u8;

    bytes_read: s64;
    while true {
        msg.msg_control = cmsg_buf.data;
        msg.msg_controllen = cast(u64) cmsg_buf.count;
        msg.msg_flags = 0;
        bytes_read = recvmsg(connection, *msg, cast(MSG) 0);
        if bytes_read >= 0  break;
        err := errno();
        if err == EINTR  continue;  // interrupted before any byte arrived: retry
        log_error("Wayland recvmsg failed (errno %); the connection is lost", err);
        return -1;
    }
    if bytes_read == 0 {
        log_error("Wayland compositor closed the connection (recvmsg returned 0)");
        return 0;
    }

    // MSG_CTRUNC: the control data did not fit, so the kernel discarded fds the
    // compositor sent. The fd queue no longer lines up with the messages that
    // reference it, so the connection is unusable; libwayland treats this case
    // the same way. The fds that did arrive are closed below, and the result is -1,
    // which callers treat as a lost connection.
    truncated := (msg.msg_flags & cast(s32) MSG.CTRUNC) != 0;

    recv_buffer.in_used += cast(u32) bytes_read;

    // More fds than the incoming queue holds breaks the FIFO the same way: the
    // fds that do not fit (and every later one in this read) are closed, and the
    // result is -1.
    fd_overflow := false;

    // Walk the cmsg chain extracting file descriptors.
    cmsg := CMSG_FIRSTHDR(*msg);
    while cmsg != null {
        if cmsg.cmsg_level == SOL_SOCKET && cmsg.cmsg_type == cast(s32) SCM.RIGHTS {
            fd_data := CMSG_DATA(cmsg);
            payload_size := cmsg.cmsg_len - cast(u64) size_of(cmsghdr);
            num_fds := payload_size / cast(u64) size_of(s32);
            for i: 0..cast(s64)(num_fds - 1) {
                fd := (cast(*s32)(fd_data + i * size_of(s32))).*;
                if truncated || fd_overflow {
                    close(fd);
                } else if recv_buffer.in_fds_count < recv_buffer.in_fds.count {
                    recv_buffer.in_fds[recv_buffer.in_fds_count] = fd;
                    recv_buffer.in_fds_count += 1;
                } else {
                    // Nothing can ever pop this fd, so close it rather than leak it.
                    fd_overflow = true;
                    close(fd);
                }
            }
        }
        cmsg = __cmsg_nxthdr(*msg, cmsg);
    }

    if truncated {
        log_error("Wayland recvmsg truncated the control data (MSG_CTRUNC): the kernel discarded received fds, so the connection is unusable");
        return -1;
    }
    if fd_overflow {
        log_error("Wayland incoming fd queue overflow: more fds arrived than its % slots hold; the extra fds were closed and the fd queue no longer lines up with its messages, so the connection is unusable", recv_buffer.in_fds.count);
        return -1;
    }
    return bytes_read;
}

// Send then receive in one call.
wayland_send_receive :: () -> bool, s64 {
    if !wayland_send()  return false, 0;
    bts := wayland_receive();
    return true, bts;
}

#scope_file

// Compute the space needed for a cmsg with the given data length.
// Equivalent to CMSG_SPACE from Linux headers.
CMSG_SPACE :: (len: int) -> int {
    return CMSG_ALIGN(size_of(cmsghdr)) + CMSG_ALIGN(len);
}

// Pre-computed at compile time for use as array sizes.
CMSG_BUF_SIZE :: #run CMSG_SPACE(MAX_FDS_OUT * size_of(s32));
