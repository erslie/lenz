//Values and structures are the same as Linux v6.12
//https://github.com/torvalds/linux/blob/master/include/uapi/linux/virtio_pci.h

const std = @import("std");
const cpu = @import("arch/cpu.zig");
const pci = @import("pci.zig");

pub const S_ACKNOWLEDGE: u8 = 1;
pub const S_DRIVER: u8 = 2;
pub const S_DRIVER_OK: u8 = 4;
pub const S_FEATURES_OK: u8 = 8;
pub const F_VERSION_1: u64 = 1 << 32;

pub const Transport = struct {
    common: usize,
    notify: usize,
    notify_mul: u32,
    isr: usize,
    device: usize,

    // Offsets in virtio_pci_common_cfg
    const DEVICE_FEATURE_SELECT = 0x00;
    const DEVICE_FEATURE = 0x04;
    const DRIVER_FEATURE_SELECT = 0x08;
    const DRIVER_FEATURE = 0x0c;
    const NUM_QUEUES = 0x12;
    const DEVICE_STATUS = 0x14;
    const QUEUE_SELECT = 0x16;
    const QUEUE_SIZE = 0x18;
    const QUEUE_ENABLE = 0x1c;
    const QUEUE_NOTIFY_OFF = 0x1e;
    // 64-bit addresses are written as low and high 32 bits
    const QUEUE_DESC = 0x20;
    const QUEUE_DRIVER = 0x28;
    const QUEUE_DEVICE = 0x30;

    fn r8(t: *const Transport, off: usize) *volatile u8 {
        return @ptrFromInt(t.common + off);
    }
    fn r16(t: *const Transport, off: usize) *volatile u16 {
        return @ptrFromInt(t.common + off);
    }
    fn r32(t: *const Transport, off: usize) *volatile u32 {
        return @ptrFromInt(t.common + off);
    }
    fn w64(t: *const Transport, off: usize, v: u64) void {
        t.r32(off).* = @truncate(v);
        t.r32(off + 4).* = @truncate(v >> 32);
    }

    pub fn status(t: *const Transport) u8 {
        return t.r8(DEVICE_STATUS).*;
    }
    pub fn setStatus(t: *const Transport, s: u8) void {
        t.r8(DEVICE_STATUS).* = s;
    }

    // Features the device has (64 bits)
    pub fn deviceFeatures(t: *const Transport) u64 {
        t.r32(DEVICE_FEATURE_SELECT).* = 0;
        const lo = t.r32(DEVICE_FEATURE).*;
        t.r32(DEVICE_FEATURE_SELECT).* = 1;
        const hi = t.r32(DEVICE_FEATURE).*;
        return @as(u32, hi) << 32 | lo;
    }
    pub fn setDriverFeatures(t: *const Transport, f: u64) void {
        t.r32(DRIVER_FEATURE_SELECT).* = 0;
        t.r32(DRIVER_FEATURE).* = @truncate(f);
        t.r32(DRIVER_FEATURE_SELECT).* = 1;
        t.r32(DRIVER_FEATURE).* = @truncate(f >> 32);
    }
    pub fn numQueues(t: *const Transport) u16 {
        return t.r16(NUM_QUEUES).*;
    }
    // One byte of device-specific configuration
    pub fn deviceByte(t: *const Transport, off: usize) u8 {
        const p: *volatile u8 = @ptrFromInt(t.device + off);
        return p.*;
    }
};

// Walk the PCI capability list to find the 4 virtio windows
pub fn findTransport(d: *const pci.Device) ?Transport {
    var t: Transport = .{ .common = 0, .notify = 0, .notify_mul = 0, .isr = 0, .deviec = 0 };
    var found: u8 = 0;
    var p: u12 = d.firstCap();
    while (p != 0) : (p = d.read8(p + 1) & 0xfc) {
        if (d.read8(p) != 0x09) continue; //PCI_CAP_ID_VNDR
        const typ = d.read8(p + 3);
        const bar = d.read8(p + 4);
        if (bar > 5 or d.bars[bar].kind == .none) continue;
        const base: usize = @intCast(d.bars[bar].addr + d.read32(p + 8)); //BAR start + offset
        switch (typ) {
            1 => t.common = base,
            2 => {
                t.notify = base;
                t.notify_mul = d.read32(p + 16); // notify_off_multiplier of struct virtio_pci_notify_vap
            },
            3 => t.isr = base,
            4 => t.device = base,
            else => continue,
        }
        found |= @as(u8, 1) << @intCast(typ);
    }
    if (found & 0b11110 != 0b11110) return null; // Not all four of 1-4 were found
    return t;
}

// split virtqueue
// One queue is made of 3 tables:
//  descriptor table (desc): buffer address and length. WRITE in flags if the device may write to it
//  available ring (avail): the driver lines up "please use this descriptor"
//  used ring (used):  the device returns "done with it, wrote this many bytes"
pub const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
pub const DESC_F_WRITE: u16 = 2; //The device writes to this buffer (for receive)
const UsedElem = extern struct { id: u32, len: u32 };

// Queue size (power of two; anything up to the device's maximum is fine)
pub const N = 16;
// Size of one buffer (fits one Ethernet frame )
pub const BUF = 2048;

pub const Queue = struct {
    index: u16,
    desc: *volatile [N]Desc,
    avail_idx: *volatile u16,
    avail_ring: *volatile [N]u16,
    used_idx: *volatile u16,
    used_ring: *volatile [N]UsedElem,
    last_used: u16 = 0,
    notify_at: *volatile u16,
    bufs: *[N][BUF]u8,

    pub fn put(q: *Queue, i: u16, len: u32, device_writes: bool) void {
        q.desc[i] = .{ .addr = @intFromPtr(&q.bufs[i]), .len = len, .flags = if (device_writes) DESC_F_WRITE else 0, .next = 0 };
        q.avail_ring[q.avail_idx.* % N] = i;
        cpu.dsbSy();
        q.avail_idx.* +%= 1;
    }
    pub fn kick(q: *Queue) void {
        cpu.dsbSy();
        q.notify_at.* = q.index;
    }
    pub fn take(q: *Queue) ?UsedElem {
        if (q.last_used == q.used_idx.*) return null;
        const e = q.used_ring[q.last_used % N];
        q.last_used +%= 1;
        return e;
    }
};

pub fn setupQueue(t: *const Transport, index: u16, a: std.mem.Allocator) !Queue {
    t.r16(Transport.QUEUE_SELECT).* = index;
    const max = t.r16(Transport.QUEUE_SIZE).*;
    if (max < N) return error.QueueTooSmall;
    t.r16(Transport.QUEUE_SIZE).* = N;
    const page = try a.alignedAlloc(u8, .fromByteUnits(4096), 4096);
    @memset(page, 0);
    const base = @intFromPtr(page.ptr);
    const avail = base + @sizeOf([N]Desc);
    const used = std.mem.alignForward(usize, avail + 4 + 2 * N + 2, 4);
    const bufs = try a.create([N][BUF]u8);
    t.w64(Transport.QUEUE_DESC, base);
    t.w64(Transport.QUEUE_DRIVER, avail);
    t.w64(Transport.QUEUE_DEVICE, used);
    t.r16(Transport.QUEUE_ENABLE).* = 1;
    const off = t.r16(Transport.QUEUE_NOTIFY_OFF).*;
    return .{
        .index = index,
        .desc = @ptrFromInt(base),
        .avail_idx = @ptrFromInt(avail + 2),
        .avail_ring = @ptrFromInt(avail + 4),
        .used_idx = @ptrFromInt(used + 2),
        .used_ring = @ptrFromInt(used + 4),
        .notify_at = @ptrFromInt(t.notify + @as(usize, off) * t.notify_mul),
        .bufs = bufs,
    };
}
