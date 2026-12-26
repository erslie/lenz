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

    const f = t.deviceFeatures();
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
    txq.put(i, @intCast(HDR + frame.len), false);
    txq.kick();
    tx_count += 1;
    if (dump_packets) hexdump("tx", frame);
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
    const sha = p[8..14].*; //sender mac
    const spa = p[14..18].*; //sender ip
    arpLearn(spa, sha);
    if (op == 1 and std.mem.eql(u8, p[24..28], &my_ip)) arpSend(2, sha, sha, spa);
}

pub fn resolve(ip: [4]u8) ?[6]u8 {
    if (arpLookup(ip)) |m| return m;
    arpSend(1, broadcast, @splat(0), ip);
    var n: usize = 0;
    while (n < 100) : (n += 1) {
        poll();
        if (arpLookup(ip)) |m| return m;
        sched.sleepMs(10);
    }
    return null;
}

const PROTO_ICMP: u8 = 1;

fn checksum(b: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) sum += rd16(b[i..]);
    if (i < b.len) sum += @as(u32, b[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}

var ip_id: u16 = 1;

fn ipSend(dst_mac: [6]u8, dst: [4]u8, proto: u8, payload: []const u8) void {
    var f: [14 + 20 + 128]u8 = undefined;
    if (payload.len > 128) return;
    ethHeader(&f, dst_mac, ETH_IPV4);
    const h = f[14..34];
    h[0] = 0x45;
    h[1] = 0;
    wr16(h[2..4], @intCast(20 + payload.len));
    wr16(h[4..6], ip_id);
    ip_id +%= 1;
    wr16(h[6..8], 0x4000);
    h[8] = 64;
    h[9] = proto;
    wr16(h[10..12], 0);
    @memcpy(h[12..16], &my_ip);
    @memcpy(h[16..20], &dst);
    wr16(h[10..12], checksum(h));
    @memcpy(f[34..][0..payload.len], payload);
    send(f[0 .. 34 + payload.len]);
}

var ping_seq: u16 = 0;
var ping_reply_tick: ?u64 = null;
var ping_ttl: u8 = 0;
const PING_ID: u16 = 0x4c5a;

fn ipIn(p: []const u8) void {
    if (p.len < 20 or p[0] >> 4 != 4) return;
    const ihl: usize = @as(usize, p[0] & 0xf) * 4;
    const total = rd16(p[2..4]);
    if (total > p.len or ihl > total) return;
    if (!std.mem.eql(u8, p[16..20], &my_ip)) return;
    if (p[9] == PROTO_ICMP) icmpIn(p[ihl..total], p[8]);
}

fn icmpIn(m: []const u8, ttl: u8) void {
    if (m.len < 8) return;
    if (m[0] == 0 and rd16(m[4..6]) == PING_ID and rd16(m[6..8]) == ping_seq) {
        ping_reply_tick = cpu.ticks();
        ping_ttl = ttl;
    }
}

pub fn ping(dst: [4]u8, seq: u16) !u64 {
    const dst_mac = resolve(dst) orelse return error.ArpTimeout;
    var m: [8 + 24]u8 = undefined;
    m[0] = 8; //Type 8 = echo request
    m[1] = 0;
    wr16(m[2..4], 0);
    wr16(m[4..6], PING_ID);
    wr16(m[6..8], seq);
    @memcpy(m[8..], "lenz: naka ga mieru OS!!"); // Contents can be anything (24 bytes)
    wr16(m[2..4], checksum(&m));
    ping_seq = seq;
    ping_reply_tick = null;
    const t0 = cpu.ticks();
    ipSend(dst_mac, dst, PROTO_ICMP, &m);
    const deadline = t0 + cpu.read("cntfrq_el0");
    while (cpu.ticks() < deadline) {
        poll();
        if (ping_reply_tick) |t1| return cpu.ticksToNs(t1 - t0) / 1000;
        sched.yield();
    }
    return error.NoReply;
}

pub fn lastTtl() u8 {
    return ping_ttl;
}

pub fn parseIp(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&out) |*b| b.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return out;
}

pub fn dump(w: *std.Io.Writer) void {
    w.print(" MAC {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2} IP {d}.{d}.{d}.{d} rx {d} tx {d}\n", .{
        mac[0],
        mac[1],
        mac[2],
        mac[3],
        mac[4],
        mac[5],
        my_ip[0],
        my_ip[1],
        my_ip[2],
        my_ip[3],
        rx_count,
        tx_count,
    }) catch {};
    for (arp_table[0..arp_count]) |e|
        w.print(" ARP {d}.{d}.{d}.{d} -> {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n", .{ e.ip[0], e.ip[1], e.ip[2], e.ip[3], e.mac[0], e.mac[1], e.mac[2], e.mac[3], e.mac[4], e.mac[5] }) catch {};
}

fn hexdump(what: []const u8, f: []const u8) void {
    uart.print(" [{s} {d} bytes]\n", .{ what, f.len });
    var i: usize = 0;
    while (i < @min(f.len, 64)) : (i += 16) {
        uart.print("    {x:0>4}: ", .{i});
        for (f[i..@min(i + 16, f.len)]) |b| uart.print("{x:0>2} ", .{b});
        uart.write("\n");
    }
}
