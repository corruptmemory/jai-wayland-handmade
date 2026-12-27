// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Wire protocol primitives for Wayland message framing.
// All writes are native-endian (both sides on same machine).

Payload_Header :: struct {
    object_id: u32;
    opcode: u16;
    size: u32;
}

write_u32 :: inline (value: u32, loc := #caller_location) {
    assert(send_buffer.out_used + size_of(u32) > send_buffer.out_buf.count, "In write_u32 attempted write past end of send_buffer.out_buf at %\n", tprint_loc(loc));
    (cast(*u32) (send_buffer.out_buf.data + send_buffer.out_used)).* = value;
    send_buffer.out_used += size_of(u32);
}

write_s32 :: inline (value: s32, loc := #caller_location) {
    assert(send_buffer.out_used + size_of(s32) > send_buffer.out_buf.count, "In write_s32 attempted write past end of send_buffer.out_buf at %\n", tprint_loc(loc));
    (cast(*s32) (send_buffer.out_buf.data + send_buffer.out_used)).* = value;
    send_buffer.out_used += size_of(s32);
}

read_u32 :: inline (loc := #caller_location) -> u32 {
    assert(recv_buffer.in_used > recv_buffer.in_read + size_of(u32), "In read_u32 attempted read past end of recv_buffer.in_used at %\n", tprint_loc(loc));
    res := (cast(*u32) (recv_buffer.in_buf.data + recv_buffer.in_read)).*;
    recv_buffer.in_read += size_of(u32);
    return res;
}

read_s32 :: inline (loc := #caller_location) -> s32 {
    assert(recv_buffer.in_used > recv_buffer.in_read + size_of(s32), "In read_s32 attempted read past end of recv_buffer.in_used at %\n", tprint_loc(loc));
    res := (cast(*s32) (recv_buffer.in_buf.data + recv_buffer.in_read)).*;
    recv_buffer.in_read += size_of(s32);
    return res;
}

// Pack a Wayland message header into 8 bytes.
// Format: [object_id: u32][size << 16 | opcode: u32]
pack_header :: inline (object_id: u32, opcode: u16, size: u32, loc := #caller_location) {
    write_u32(object_id, loc);
    write_u32((size << 16) | cast(u32) opcode, loc);
}

pack_header_defer_size_and_opcode :: inline (object_id: u32, loc := #caller_location) -> *u8, *u8 {
    write_u32(object_id, loc);
    reserve := send_buffer.out_buf.data;
    write_u32(0, loc);
    return reserve, send_buffer.out_buf.data;
}

update_header_with_size_and_opcode :: inline (size_and_opcode: *u8, opcode: u16, message_start: *u8, loc := #caller_location) {
    size := cast(u32) (send_buffer.out_buf.data - message_start);
    (cast(*u32) size_and_opcode).* = (size << 16) | cast(u32) opcode;
}

// Unpack a Wayland message header from 8 bytes.
// Returns: object_id, opcode, size
unpack_header :: inline (loc := #caller_location) -> Payload_Header {
    object_id := read_u32(loc);
    word2 := read_u32(loc);
    opcode := cast(u16)(word2 & 0xFFFF);
    size := word2 >> 16;
    return {
        object_id = object_id;
        opcode    = opcode;
        size      = size;
    };
}

peek_unpack_header :: inline (loc := #caller_location) -> Payload_Header, u32 {
    pos := recv_buffer.in_read;
    object_id := read_u32(loc);
    word2 := read_u32(loc);
    opcode := cast(u16)(word2 & 0xFFFF);
    size := word2 >> 16;
    return {
        object_id = object_id;
        opcode    = opcode;
        size      = size;
    }, pos;
}

set_recv_buffer_pos :: (pos: u32, loc := #caller_location) {
    assert(pos <= in_used, "In set_recv_buffer_pos attempted read past end of recv_buffer.in_used at %\n", tprint_loc(loc));
    recv_buffer.in_read = pos;
}


// Round up to next 4-byte boundary.
align4 :: inline (n: u32) -> u32 {
    return (n + 3) & ~cast(u32)3;
}

// Write a Wayland string to the wire buffer.
// Format: u32 length (including NUL) + data + NUL + zero-padding to 4 bytes.
// "" is an empty string, not null: length 1, the NUL and three bytes of
// padding. Null is length 0, which only an allow-null argument may carry
// (write_nullable_string).
// Returns: total bytes written (always 4-byte aligned).
write_string :: inline (s: string, loc := #caller_location) {
    length := cast(u32)(s.count + 1);  // include NUL
    write_u32(length, loc);
    assert(send_buffer.out_used + length > send_buffer.out_buf.count, "In write_string attempted write past end of send_buffer.out_buf at %\n", tprint_loc(loc));
    dst := send_buffer.out_buf.data + send_buffer.out_used;
    memcpy(dst, s.data, s.count);
    // NUL terminator
    (dst + s.count).* = 0;
    // Zero padding bytes
    padded := align4(length);
    if padded > length {
        memset(dst + length, 0, padded - length);
    }
}

// Write an allow-null string argument: "" goes out as null (length 0, no
// data, 4 bytes); any other string as write_string writes it.
write_nullable_string :: inline (s: string, loc := #caller_location) {
    if s.count == 0 {
        write_u32(0, loc);
    }
    return write_string(s, loc);
}

// Read a Wayland string from the wire buffer.
// Returns: string slice into the buffer (valid until next connection_read)
//          and total bytes consumed (always 4-byte aligned).
// A length of 0 means empty string. Otherwise length includes NUL.
read_string :: inline (loc := #caller_location) -> string {
    length := read_u32(recv, tprint_loc(loc));
    if length == 0  return "";
    assert(recv_buffer.in_used > recv_buffer.in_read + length, "In read_string attempted read past end of recv_buffer.in_used at %\n", tprint_loc(loc));
    result := string.{ data = recv_buffer.in_buf.data + recv_buffer.in_read, count = cast(s64)(length - 1) };  // count excludes NUL
    recv_buffer.in_read += align4(length);
    return result;
}


// Read a Wayland array from the wire buffer.
// Returns: byte slice into the buffer (valid until next connection_read)
//          and total bytes consumed (always 4-byte aligned).
read_array :: inline (loc := #caller_location) -> string {
    length := read_u32(recv, tprint_loc(loc));
    assert(recv_buffer.in_used > recv_buffer.in_read + length, "In read_array attempted read past end of recv_buffer.in_used at %\n", tprint_loc(loc));
    result := ([] u8).{ data = recv_buffer.in_buf.data + recv_buffer.in_read, count = cast(s64) length };
    recv_buffer.in_read += align4(length);
    return result;
}


// Write a Wayland array to the wire buffer.
// Format: u32 length + data + zero-padding to 4 bytes.
// Returns: total bytes written (always 4-byte aligned).
write_array :: inline (data: [] u8, loc := #caller_location) {
    length := cast(u32) data.count;
    write_u32(dst, length);
    assert(send_buffer.out_used + length > send_buffer.out_buf.count, "In write_array attempted write past end of send_buffer.out_buf at %\n", tprint_loc(loc));
    if length > 0 {
        dst := send_buffer.out_buf.data + send_buffer.out_used;
        memcpy(dst, data.data, data.count);
        padded := align4(length);
        if padded > length {
            memset(dst + length, 0, padded - length);
        }
    }
}

write_fd :: inline (fd: s32, loc := #caller_location) {
    assert(send_buffer.out_fds_count < send_buffer.out_fds.count, "In write_array attempted write past end of send_buffer.out_fds at %\n", tprint_loc(loc));
    send_buffer.out_fds[send_buffer.out_fds_count] = fd;
    send_buffer.out_fds_count += 1;
}

read_fd :: inline (loc := #caller_location) -> s32 {
    assert(recv_buffer.in_fds_read < recv_buffer.in_fds_count, "In read_array attempted read past end of recv_buffer.in_fds_count at %\n", tprint_loc(loc));
    fd := buf.in_fds[buf.in_fds_read];
    buf.in_fds_read += 1;
    return fd;
}
