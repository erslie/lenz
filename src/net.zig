const std = @import("std");
const cpu = @import("arch/cpu.zig");
const pci = @import("pci.zig");
const virtio = @import("virtio.zig");
const sched = @import("sched.zig");
const uart = @import("uart.zig");
const trace = @import("trace.zig");
const log = std.log.scoped(.net);

const NET_F_MAC: u64 = 1 << 5;
const HDR = 12;

pub const my_ip = [4]u8{ 10, 0, 2, 15 };
pub var mac: [6]u8 = @splat(0);
pub var ready = false;
pub var rx_count: u64 = 0;
pub var tx_count: u64 = 0;
pub var dump_packets = false;

var t: virtio.Transport = undefined;
var rxq: virtio.Queue = undefined;
var txq: virtio.Queue = undefined;
var tx_next: u16 = 0;

pub fn init(a: std.mem.Allocator) !void {
    const d = pci.find(0x1af4, 0x1000) orelse pci.find(0x1af4, 0x1041) orelse return error.NoDevice;
    t = virtio.findTransport(d) orelse return error.NoVirtioCapability;
    t.setStatus(0);
    t.setStatus(virtio.S_ACKNOWLEDGE);
    t.setStatus(virtio.S_ACKNOWLEDGE | virtio.S_DRIVER);

    const f = t.setDriverFeatures();
    if (f & virtio.F_VERSION_1 == 0) return error.NoVersion1;
    t.setDriverFeatures(virtio.F_VERSION_1 | (f & NET_F_MAC));
    t.setStatus(virtio.S_ACKNOWLEDGE | virtio.S_DRIVER | virtio.S_FEATURES_OK);

    if (t.status() & virtio.S_FEATURES_OK == 0) return error.FeaturesRejected;
    rxq = try virtio.setupQueue(&t, 0, a);
    txq = try virtio.setupQueue(&t, 1, a);
    for (0..virtio.N) |i| rxq.put(@intCast(i), virtio.BUF, true);
    t.setStatus(virtio.S_ACKNOWLEDGE | virtio.S_DRIVER | virtio.S_FEATURES_OK | virtio.S_DRIVER_OK);
    rxq.kick();
    for (&mac, 0..) |*b, i| b.* = t.deviceByte(i);
    log.info("virtio-net: MAC {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, IP {d}.{d}.{d}.{d}, features 0x{x}, {d} queues", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], my_ip[0], my_ip[1], my_ip[2], my_ip[3], f, t.numQueues(),
    });
    ready = true;
}

pub fn send(frame: []const u8) void {
    while (txq.take()) |_| {}
    const i = tx_next;
    tx_next = (tx_next + 1) % virtio.N;
    const b = &txq.bufs[i];
    @memset(b[0..HDR], 0);
    @memcpy(b[HDR..][0..frame.len], frame);
}

pub fn poll() void {
    if (!ready) return;
    var got = false;
    while (rxq.take()) |e| {
        const i: u16 = @intCast(e.id);
        const frame = rxq.bufs[i][HDR..e.len];
        rx_count += 1;
        trace.record(.mark, rd16(frame[12..14]), frame.len, "net: rx");
        if (dump_packets) hexdump("rx", frame);
        handle(frame);
        rxq.put(i, virtio.BUF, true);
        got = true;
    }
    if (got) rxq.kick();
}

pub fn task(_: usize) void {
    while (true) {
        poll();
        sched.sleepMs(10);
    }
}

const ETH_ARP: u16 = 0x0806;
const ETH_IPV4: u16 = 0x0800;
const HARDWARE_ETH: u16 = 0x0001;
const broadcast = [6]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };

fn rd16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}
fn wr16(b: []u8, v: u16) void {
    std.mem.writeInt(u16, b[0..2], v, .big);
}
fn handle(frame: []const u8) void {
    if (frame.len < 14) return;
    switch (rd16(frame[12..14])) {
        ETH_ARP => arpIn(frame[14..]),
        ETH_IPV4 => ipIn(frame[14..]),
        else => {},
    }
}

fn ethHeader(buf: []u8, dst: [6]u8, ethertype: u16) void {
    @memcpy(buf[0..6], &dst);
    @memcpy(buf[6..12], &mac);
    wr16(buf[12..14], ethertype);
}

const ArpEntry = struct { ip: [4]u8, mac: [6]u8 };
var arp_table: [8]ArpEntry = undefined;
var arp_count: usize = 0;

fn arpLearn(ip: [4]u8, m: [6]u8) void {
    for (arp_table[0..arp_count]) |*e| {
        if (std.mem.eql(u8, &e.ip, &ip)) {
            e.mac = m;
            return;
        }
    }
    if (arp_count < arp_table.len) {
        arp_table[arp_count] = .{ .ip = ip, .mac = m };
        arp_count += 1;
        log.info("ARP: {d}.{d}.{d}.{d} is {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ ip[0], ip[1], ip[2], ip[3], m[0], m[1], m[2], m[3], m[4], m[5] });
    }
}

fn arpLookup(ip: [4]u8) ?[6]u8 {
    for (arp_table[0..arp_count]) |e| {
        if (std.mem.eql(u8, &e.ip, &ip)) return e.mac;
    }
    return null;
}

fn arpSend(op: u16, dst_mac: [6]u8, target_mac: [6]u8, target_ip: [4]u8) void {
    var f: [14 + 28]u8 = undefined;
    ethHeader(&f, dst_mac, ETH_ARP);
    const p = f[14..];
    wr16(p[0..2], HARDWARE_ETH); //hardware type (eth)
    wr16(p[2..4], ETH_IPV4); //protocol type (ipv4)
    p[4] = 6; //hardware address size
    p[5] = 4; //protocol address size
    wr16(p[6..8], op);
    @memcpy(p[8..14], &mac);
    @memcpy(p[14..18], &my_ip);
    @memcpy(p[18..24], &target_mac);
    @memcpy(p[24..28], &target_ip);
    send(&f);
}

fn arpIn(p: []const u8) void {
    if (p.len < 28 or rd16(p[2..4]) != ETH_IPV4) return;
    const op = rd16(p[6..8]);
    const sha = p[8..14].*;
    const
}
