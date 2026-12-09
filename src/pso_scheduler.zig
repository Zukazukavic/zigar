//! Experimental bounded scheduler primitives, independent of DX12.
//!
//! The task state, queues and worker pool are not integrated with the PSO
//! runtime. Deferred work retry, GPU result publication and resource ownership
//! remain responsibilities of the caller. Accepted entries transfer one
//! opaque nonzero token; rejection leaves ownership with the caller. Producers
//! and consumers must be quiescent before pool memory is destroyed.
//!
//! The sequence counters disambiguate full/empty slots across wraparound.
//! A thread paused after reserving a slot can delay other threads at that
//! slot; this is not a wait-free queue and should not be advertised as a
//! formally lock-free scheduler without a stronger progress proof.
const std = @import("std");

pub const Entry = struct {
    token: usize,
    epoch: usize,
    managed: bool = false,
};

pub fn Ring(comptime capacity: usize) type {
    if (capacity < 2 or !std.math.isPowerOfTwo(capacity))
        @compileError("capacity must be a power of two and at least two");
    if (capacity > std.math.maxInt(isize) / 2)
        @compileError("capacity must be below half the sequence space");
    return struct {
        const Self = @This();
        const Atomic = std.atomic.Value(usize);
        const Slot = struct {
            sequence: Atomic,
            entry: Entry,
        };

        // One cache line per slot: no false sharing between token publishers.
        slots: [capacity]struct { value: Slot align(64) },
        enqueue_pos: Atomic align(64),
        dequeue_pos: Atomic align(64),

        pub fn init(self: *Self) void {
            for (&self.slots, 0..) |*slot, i| {
                slot.value.sequence = Atomic.init(i);
                slot.value.entry = .{ .token = 0, .epoch = 0 };
            }
            self.enqueue_pos = Atomic.init(0);
            self.dequeue_pos = Atomic.init(0);
        }

        /// Returns false on saturation. Zero is reserved as an invalid token.
        pub fn push(self: *Self, token: usize) bool {
            return self.pushEntry(.{ .token = token, .epoch = 0 });
        }

        pub fn pushEntry(self: *Self, entry: Entry) bool {
            if (entry.token == 0) return false;
            var pos = self.enqueue_pos.load(.monotonic);
            while (true) {
                const slot = &self.slots[pos & (capacity - 1)].value;
                const seq = slot.sequence.load(.acquire);
                const diff: isize = @bitCast(seq -% pos);
                if (diff == 0) {
                    if (@cmpxchgStrong(usize, &self.enqueue_pos.raw, pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        slot.entry = entry;
                        slot.sequence.store(pos +% 1, .release);
                        return true;
                    }
                } else if (diff < 0) {
                    return false;
                } else {
                    pos = self.enqueue_pos.load(.monotonic);
                }
            }
        }

        /// Returns null when the next slot is not published yet or the queue
        /// is empty; callers that park must use a separate wakeup protocol.
        pub fn pop(self: *Self) ?usize {
            return if (self.popEntry()) |entry| entry.token else null;
        }

        pub fn popEntry(self: *Self) ?Entry {
            var pos = self.dequeue_pos.load(.monotonic);
            while (true) {
                const slot = &self.slots[pos & (capacity - 1)].value;
                const seq = slot.sequence.load(.acquire);
                const diff: isize = @bitCast(seq -% (pos +% 1));
                if (diff == 0) {
                    if (@cmpxchgStrong(usize, &self.dequeue_pos.raw, pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        const entry = slot.entry;
                        slot.sequence.store(pos +% capacity, .release);
                        return entry;
                    }
                } else if (diff < 0) {
                    return null;
                } else {
                    pos = self.dequeue_pos.load(.monotonic);
                }
            }
        }

        /// Release all tokens still owned by the queue. Only safe after all
        /// producers and consumers have stopped; every token is released once.
        pub fn drain(self: *Self, context: *anyopaque, release: *const fn (*anyopaque, usize) void) void {
            while (self.pop()) |token| release(context, token);
        }
    };
}

test "bounded queue preserves FIFO, rejects full without taking ownership, and wraps" {
    const Q = Ring(4);
    var q: Q = undefined;
    q.init();
    try std.testing.expect(!q.push(0));
    for (1..5) |i| try std.testing.expect(q.push(i));
    try std.testing.expect(!q.push(5));
    try std.testing.expectEqual(@as(?usize, 1), q.pop());
    try std.testing.expect(q.push(5));
    for (2..6) |i| try std.testing.expectEqual(@as(?usize, i), q.pop());
    try std.testing.expectEqual(@as(?usize, null), q.pop());
    for (0..1000) |i| {
        try std.testing.expect(q.push(i + 1));
        try std.testing.expectEqual(@as(?usize, i + 1), q.pop());
    }
    try std.testing.expectEqual(@as(usize, 64), @alignOf(@TypeOf(q.slots[0])));
}

test "sequence counters cross usize wrap without confusing full and empty" {
    var q: Ring(4) = undefined;
    q.init();
    const base = std.math.maxInt(usize) - 1;
    q.enqueue_pos.store(base, .monotonic);
    q.dequeue_pos.store(base, .monotonic);
    for (0..4) |i| {
        const pos = base +% i;
        q.slots[pos & 3].value.sequence.store(pos, .monotonic);
    }
    for (1..5) |i| try std.testing.expect(q.push(i));
    try std.testing.expect(!q.push(5));
    for (1..5) |i| try std.testing.expectEqual(@as(?usize, i), q.pop());
    try std.testing.expect(q.pop() == null);
    try std.testing.expect(q.push(5));
    try std.testing.expectEqual(@as(?usize, 5), q.pop());
}

test "drain releases exactly the queued tokens" {
    const Release = struct {
        fn call(ctx: *anyopaque, token: usize) void {
            const sum: *usize = @ptrCast(@alignCast(ctx));
            sum.* += token;
        }
    };
    var q: Ring(4) = undefined;
    q.init();
    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expectEqual(@as(?usize, 1), q.pop());
    try std.testing.expect(q.push(4));
    var sum: usize = 0;
    q.drain(&sum, Release.call);
    try std.testing.expectEqual(@as(usize, 6), sum);
    try std.testing.expect(q.pop() == null);
}

test "MPMC producers and consumers transfer every token exactly once" {
    const Q = Ring(256);
    const producers = 4;
    const consumers = 4;
    const each = 5000;
    const total = producers * each;
    const State = struct {
        q: Q,
        seen: [total]std.atomic.Value(u8),
        consumed: std.atomic.Value(usize),
        duplicates: std.atomic.Value(usize),
    };
    const Jobs = struct {
        fn produce(s: *State, id: usize) void {
            for (0..each) |i| {
                const token = id * each + i + 1;
                while (!s.q.push(token)) std.atomic.spinLoopHint();
            }
        }
        fn consume(s: *State) void {
            while (s.consumed.load(.acquire) < total) {
                if (s.q.pop()) |token| {
                    if (s.seen[token - 1].fetchAdd(1, .monotonic) != 0)
                        _ = s.duplicates.fetchAdd(1, .monotonic);
                    _ = s.consumed.fetchAdd(1, .release);
                } else std.atomic.spinLoopHint();
            }
        }
    };
    const s = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(s);
    s.q.init();
    for (&s.seen) |*v| v.* = std.atomic.Value(u8).init(0);
    s.consumed = std.atomic.Value(usize).init(0);
    s.duplicates = std.atomic.Value(usize).init(0);
    var readers: [consumers]std.Thread = undefined;
    for (&readers) |*thread| thread.* = try std.Thread.spawn(.{}, Jobs.consume, .{s});
    var writers: [producers]std.Thread = undefined;
    for (&writers, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Jobs.produce, .{ s, i });
    for (writers) |thread| thread.join();
    for (readers) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, total), s.consumed.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), s.duplicates.load(.monotonic));
    for (&s.seen) |*v| try std.testing.expectEqual(@as(u8, 1), v.load(.monotonic));
    try std.testing.expect(s.q.pop() == null);
}

/// Atomic lifecycle for a single pipeline. The sequence is part of every
/// observation, so old queue entries cannot claim a later warmup generation.
/// The caller retains the object until every entry referring to it is drained.
/// Ready describes scheduler completion, not publication of a driver object:
/// production code must separately publish the result and signal waiters.
pub const TaskState = struct {
    const Atomic = std.atomic.Value(usize);
    const Tag = enum(u3) { idle, warm_queued, requested, compiling_warm, compiling_requested, ready, failed, publishing };
    const shift = 3;
    const max_epoch = std.math.maxInt(usize) >> shift;
    state: Atomic = Atomic.init(0),
    event: std.atomic.Value(u32) = .init(0),

    pub const WaitResult = enum { ready, failed, discarded_or_stale, timed_out };
    pub const RequestKind = enum { enqueue, promoted, compiling, already_requested, ready, failed, exhausted };
    pub const Request = struct { kind: RequestKind, epoch: usize };
    pub const Completion = enum { discard, retain, stale };

    fn pack(epoch: usize, tag: Tag) usize {
        return (epoch << shift) | @intFromEnum(tag);
    }
    fn epochOf(v: usize) usize {
        return v >> shift;
    }
    fn tagOf(v: usize) Tag {
        return @enumFromInt(v & 7);
    }

    /// Returns a generation owned by the caller, or null when already queued,
    /// in flight, completed, or when the generation counter is exhausted.
    pub fn warm(self: *TaskState) ?usize {
        var old = self.state.load(.acquire);
        while (tagOf(old) == .idle) {
            const epoch = epochOf(old);
            if (epoch == max_epoch) return null;
            const next = pack(epoch + 1, .warm_queued);
            if (@cmpxchgStrong(usize, &self.state.raw, old, next, .acq_rel, .acquire)) |seen| {
                old = seen;
            } else return epoch + 1;
        }
        return null;
    }

    /// Roll back a warm queue reservation after saturation. If a requester
    /// already promoted it, this must not undo that request.
    pub fn cancelWarmQueued(self: *TaskState, epoch: usize) bool {
        const cancelled = @cmpxchgStrong(usize, &self.state.raw, pack(epoch, .warm_queued), pack(epoch, .idle), .acq_rel, .acquire) == null;
        if (cancelled) self.notify();
        return cancelled;
    }

    fn notify(self: *TaskState) void {
        _ = self.event.fetchAdd(1, .seq_cst);
        std.Thread.Futex.wake(&self.event, std.math.maxInt(u32));
    }

    /// The object remains alive during the wait. The actual PSO must be
    /// published before finish() marks the state terminal.
    pub fn waitTerminal(self: *TaskState, epoch: usize, timeout_ns: u64) WaitResult {
        var timer = std.time.Timer.start() catch return .timed_out;
        while (true) {
            const observed = self.event.load(.seq_cst);
            const state = self.state.load(.acquire);
            if (epochOf(state) != epoch) return .discarded_or_stale;
            switch (tagOf(state)) {
                .ready => return .ready,
                .failed => return .failed,
                .idle => return .discarded_or_stale,
                else => {},
            }
            const elapsed = timer.read();
            if (elapsed >= timeout_ns) return .timed_out;
            std.Thread.Futex.timedWait(&self.event, observed, timeout_ns - elapsed) catch {};
        }
    }

    /// Publish a request even if a warmup compile is already running. If a
    /// warmup was discarded first, a fresh epoch is requested instead.
    pub fn request(self: *TaskState) Request {
        var old = self.state.load(.acquire);
        while (true) {
            const epoch = epochOf(old);
            const tag = tagOf(old);
            const next: usize, const kind: RequestKind = switch (tag) {
                .idle => if (epoch == max_epoch) return .{ .kind = .exhausted, .epoch = epoch } else .{ pack(epoch + 1, .requested), .enqueue },
                .warm_queued => .{ pack(epoch, .requested), .promoted },
                .compiling_warm => .{ pack(epoch, .compiling_requested), .compiling },
                .requested, .compiling_requested, .publishing => return .{ .kind = .already_requested, .epoch = epoch },
                .ready => return .{ .kind = .ready, .epoch = epoch },
                .failed => return .{ .kind = .failed, .epoch = epoch },
            };
            if (@cmpxchgStrong(usize, &self.state.raw, old, next, .acq_rel, .acquire)) |seen| {
                old = seen;
            } else return .{ .kind = kind, .epoch = epochOf(next) };
        }
    }

    /// Promote exactly this generation; stale callers cannot modify a reused
    /// embedded node. A warm compile remains in flight and must publish its
    /// result even if the request arrives during the callback.
    pub fn requestEpoch(self: *TaskState, epoch: usize) RequestKind {
        var old = self.state.load(.acquire);
        while (epochOf(old) == epoch) {
            const next: Tag, const kind: RequestKind = switch (tagOf(old)) {
                .warm_queued => .{ .requested, .promoted },
                .compiling_warm => .{ .compiling_requested, .compiling },
                .requested, .compiling_requested, .publishing => return .already_requested,
                .ready => return .ready,
                .failed => return .failed,
                .idle => return .exhausted,
            };
            if (@cmpxchgStrong(usize, &self.state.raw, old, pack(epoch, next), .acq_rel, .acquire)) |seen| {
                old = seen;
            } else return kind;
        }
        return .exhausted;
    }

    /// Claim an entry only for its original generation and priority.
    pub fn claim(self: *TaskState, epoch: usize, requested: bool) bool {
        const from: Tag = if (requested) .requested else .warm_queued;
        const to: Tag = if (requested) .compiling_requested else .compiling_warm;
        return @cmpxchgStrong(usize, &self.state.raw, pack(epoch, from), pack(epoch, to), .acq_rel, .acquire) == null;
    }

    /// Decide disposition before touching a staged result. Publishing is a
    /// nonterminal state so a waiter cannot observe Ready before the caller
    /// has made its result visible. A request racing this CAS either wins
    /// promotion or observes the discarded generation.
    pub fn beginCommit(self: *TaskState, epoch: usize, may_discard: bool, success: bool) Completion {
        var old = self.state.load(.acquire);
        while (epochOf(old) == epoch) {
            const tag = tagOf(old);
            if (tag != .compiling_warm and tag != .compiling_requested) return .stale;
            const discard = tag == .compiling_warm and may_discard and success;
            const next = pack(epoch, if (discard) .idle else .publishing);
            if (@cmpxchgStrong(usize, &self.state.raw, old, next, .acq_rel, .acquire)) |seen| {
                old = seen;
            } else {
                if (discard) self.notify();
                return if (discard) .discard else .retain;
            }
        }
        return .stale;
    }

    /// Caller must publish the success or failure result before this release
    /// transition; only then may waiting threads observe a terminal state.
    pub fn endCommit(self: *TaskState, epoch: usize, success: bool) bool {
        const done = @cmpxchgStrong(usize, &self.state.raw, pack(epoch, .publishing), pack(epoch, if (success) .ready else .failed), .release, .monotonic) == null;
        if (done) self.notify();
        return done;
    }

    /// A completed warmup can be discarded only if no requester won the CAS.
    /// Failure, compute work, or explicitly retained warmup must pass false.
    pub fn finish(self: *TaskState, epoch: usize, may_discard: bool, success: bool) Completion {
        var old = self.state.load(.acquire);
        while (epochOf(old) == epoch) {
            const tag = tagOf(old);
            const discard = tag == .compiling_warm and may_discard and success;
            if (tag != .compiling_warm and tag != .compiling_requested) return .stale;
            const next = pack(epoch, if (discard) .idle else if (success) .ready else .failed);
            if (@cmpxchgStrong(usize, &self.state.raw, old, next, .acq_rel, .acquire)) |seen| {
                old = seen;
            } else {
                self.notify();
                return if (discard) .discard else .retain;
            }
        }
        return .stale;
    }
};

/// Fixed bump-node pool. Bumps use a LIFO hazard-protected stack; FIFO
/// requested work uses a separate sequence-tagged MPMC ring. This structure
/// is still experimental and is not linked to the production scheduler.
pub fn BumpBuffer(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Stack = HazardStack(32);
        const words = (capacity + 63) / 64;
        slots: [capacity]Stack.Node,
        free_bits: [words]std.atomic.Value(u64),
        stack: Stack,

        pub fn init(self: *Self) void {
            self.stack = .{};
            for (&self.slots) |*node| node.* = .{};
            for (&self.free_bits, 0..) |*word, i| {
                const remaining = capacity - i * 64;
                const mask: u64 = if (remaining >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(remaining)) - 1;
                word.* = std.atomic.Value(u64).init(mask);
            }
        }

        /// Reserve one slot with CAS; no FIFO free-list can strand a returned
        /// slot behind a consumer preempted while freeing an earlier position.
        fn reserveSlot(self: *Self) ?usize {
            for (&self.free_bits, 0..) |*word, i| {
                var bits = word.load(.acquire);
                while (bits != 0) {
                    const bit = @as(u64, 1) << @intCast(@ctz(bits));
                    if (word.cmpxchgStrong(bits, bits & ~bit, .acq_rel, .acquire)) |observed| {
                        bits = observed;
                    } else return i * 64 + @as(usize, @ctz(bit));
                }
            }
            return null;
        }

        fn returnSlot(ptr: *anyopaque, node: *Stack.Node, _: Entry) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const offset = @intFromPtr(node) - @intFromPtr(&self.slots[0]);
            const index = offset / @sizeOf(Stack.Node);
            if (index >= capacity or offset % @sizeOf(Stack.Node) != 0) unreachable;
            const bit = @as(u64, 1) << @intCast(index % 64);
            const old = self.free_bits[index / 64].fetchOr(bit, .release);
            if (old & bit != 0) unreachable;
        }

        fn collect(self: *Self) void {
            _ = self.stack.collect(self, returnSlot);
        }

        pub fn push(self: *Self, entry: Entry) bool {
            if (entry.token == 0) return false;
            self.collect();
            const slot = self.reserveSlot() orelse return false;
            if (!self.stack.push(&self.slots[slot], entry)) unreachable;
            return true;
        }

        pub fn pop(self: *Self, consumer: usize) ?Entry {
            self.collect();
            const node = self.stack.pop(consumer) orelse {
                // Another consumer may just have cleared its hazard.
                self.collect();
                return null;
            };
            const entry = node.entry;
            if (!self.stack.retire(node)) unreachable;
            self.collect();
            return entry;
        }
    };
}

/// Requested FIFO and priority bump stack share the same priority tier, with
/// bumps inspected first. Warmups have a separate MPMC ring. If either bounded
/// structure is full the caller retains its token and must arrange retry.
pub fn PriorityQueues(comptime high_capacity: usize, comptime warm_capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Admission = enum { accepted, queue_full, defer_requested };
        pub const Work = struct {
            token: usize,
            epoch: usize,
            generation: u64 = 0,
            requested: bool,
            // Overflow token remains owned until its separate release callback.
            borrowed: bool = false,
        };
        high: Ring(high_capacity),
        bumps: BumpBuffer(high_capacity),
        low: Ring(warm_capacity),

        pub fn init(self: *Self) void {
            self.high.init();
            self.bumps.init();
            self.low.init();
        }
        pub fn enqueueWarm(self: *Self, token: usize, epoch: usize) Admission {
            return if (self.low.pushEntry(.{ .token = token, .epoch = epoch })) .accepted else .queue_full;
        }
        pub fn enqueueRequested(self: *Self, token: usize, epoch: usize) Admission {
            return if (self.high.pushEntry(.{ .token = token, .epoch = epoch })) .accepted else .defer_requested;
        }
        pub fn bumpRequested(self: *Self, token: usize, epoch: usize) Admission {
            return if (self.bumps.push(.{ .token = token, .epoch = epoch })) .accepted else .defer_requested;
        }
        /// Slot 0 is reserved for single-threaded callers. Parallel workers
        /// must use popSlot with their unique slot indices.
        pub fn pop(self: *Self) ?Work {
            return self.popSlot(0);
        }
        pub fn popSlot(self: *Self, consumer: usize) ?Work {
            if (self.bumps.pop(consumer)) |entry| return .{ .token = entry.token, .epoch = entry.epoch, .requested = true };
            if (self.high.popEntry()) |entry| return .{ .token = entry.token, .epoch = entry.epoch, .requested = true };
            if (self.low.popEntry()) |entry| return .{ .token = entry.token, .epoch = entry.epoch, .requested = false };
            return null;
        }
        /// Requires quiescence: slot 0 is not in use by another consumer.
        pub fn drain(self: *Self, context: *anyopaque, release: *const fn (*anyopaque, usize) void) void {
            while (self.pop()) |entry| release(context, entry.token);
        }
    };
}

test "priority queue saturation leaves rejected tokens with caller" {
    const Q = PriorityQueues(2, 2);
    var q: Q = undefined;
    q.init();
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(1, 10));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(2, 10));
    try std.testing.expectEqual(Q.Admission.queue_full, q.enqueueWarm(3, 10));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(4, 20));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(5, 20));
    try std.testing.expectEqual(Q.Admission.defer_requested, q.enqueueRequested(6, 20));
    try std.testing.expectEqualDeep(Q.Work{ .token = 4, .epoch = 20, .requested = true }, q.pop().?);
    try std.testing.expectEqualDeep(Q.Work{ .token = 5, .epoch = 20, .requested = true }, q.pop().?);
    try std.testing.expectEqualDeep(Q.Work{ .token = 1, .epoch = 10, .requested = false }, q.pop().?);
    try std.testing.expectEqualDeep(Q.Work{ .token = 2, .epoch = 10, .requested = false }, q.pop().?);
    try std.testing.expect(q.pop() == null);
}

test "stale warm entries cannot claim a new generation" {
    var state: TaskState = .{};
    const first = state.warm().?;
    try std.testing.expect(state.cancelWarmQueued(first));
    const second = state.warm().?;
    try std.testing.expect(second > first);
    try std.testing.expect(!state.claim(first, false));
    const req = state.request();
    try std.testing.expectEqual(TaskState.RequestKind.promoted, req.kind);
    try std.testing.expect(!state.cancelWarmQueued(second));
    try std.testing.expect(!state.claim(second, false));
    try std.testing.expect(state.claim(second, true));
    try std.testing.expectEqual(TaskState.Completion.retain, state.finish(second, true, true));
    try std.testing.expectEqual(TaskState.RequestKind.ready, state.request().kind);
}

test "request during warm compilation prevents discard" {
    var state: TaskState = .{};
    const generation = state.warm().?;
    try std.testing.expect(state.claim(generation, false));
    try std.testing.expectEqual(TaskState.RequestKind.compiling, state.request().kind);
    try std.testing.expectEqual(TaskState.Completion.retain, state.finish(generation, true, true));
    try std.testing.expectEqual(TaskState.RequestKind.ready, state.request().kind);
}

test "racing warm completion and request either retains or queues a new generation" {
    const Race = struct {
        state: TaskState = .{},
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        completion: TaskState.Completion = .stale,
        request: TaskState.Request = .{ .kind = .exhausted, .epoch = 0 },
        fn complete(r: *@This(), epoch: usize) void {
            while (!r.start.load(.acquire)) std.atomic.spinLoopHint();
            r.completion = r.state.beginCommit(epoch, true, true);
            if (r.completion == .retain) {
                const published = r.state.endCommit(epoch, true);
                std.debug.assert(published);
            }
        }
        fn ask(r: *@This()) void {
            while (!r.start.load(.acquire)) std.atomic.spinLoopHint();
            r.request = r.state.request();
        }
    };
    for (0..500) |_| {
        var r: Race = .{};
        const generation = r.state.warm().?;
        try std.testing.expect(r.state.claim(generation, false));
        const worker = try std.Thread.spawn(.{}, Race.complete, .{ &r, generation });
        const requester = try std.Thread.spawn(.{}, Race.ask, .{&r});
        r.start.store(true, .release);
        worker.join();
        requester.join();
        if (r.completion == .discard) {
            try std.testing.expectEqual(TaskState.RequestKind.enqueue, r.request.kind);
            try std.testing.expect(r.request.epoch > generation);
            try std.testing.expect(r.state.claim(r.request.epoch, true));
        } else {
            try std.testing.expectEqual(TaskState.Completion.retain, r.completion);
            try std.testing.expect(r.request.kind == .compiling or r.request.kind == .already_requested or r.request.kind == .ready);
        }
    }
}

test "racing promotion and warm queue cancellation preserves the request" {
    const Race = struct {
        state: TaskState = .{},
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancelled: bool = false,
        requested: TaskState.Request = .{ .kind = .exhausted, .epoch = 0 },
        fn cancel(r: *@This(), generation: usize) void {
            while (!r.start.load(.acquire)) std.atomic.spinLoopHint();
            r.cancelled = r.state.cancelWarmQueued(generation);
        }
        fn ask(r: *@This()) void {
            while (!r.start.load(.acquire)) std.atomic.spinLoopHint();
            r.requested = r.state.request();
        }
    };
    for (0..500) |_| {
        var r: Race = .{};
        const generation = r.state.warm().?;
        const producer = try std.Thread.spawn(.{}, Race.cancel, .{ &r, generation });
        const requester = try std.Thread.spawn(.{}, Race.ask, .{&r});
        r.start.store(true, .release);
        producer.join();
        requester.join();
        if (r.cancelled) {
            try std.testing.expectEqual(TaskState.RequestKind.enqueue, r.requested.kind);
            try std.testing.expect(r.requested.epoch > generation);
        } else {
            try std.testing.expectEqual(TaskState.RequestKind.promoted, r.requested.kind);
            try std.testing.expectEqual(generation, r.requested.epoch);
        }
        try std.testing.expect(r.state.claim(r.requested.epoch, true));
    }
}

test "accepted, cancelled, stale, deferred, and drained tokens are each released once" {
    // These are fake ownership tokens; this test does not claim to exercise
    // Arc, COM, or GPU-resource lifetimes.
    const Counts = struct {
        acquired: usize = 0,
        released: usize = 0,
        seen: [9]bool = [_]bool{false} ** 9,
        fn acquire(c: *@This(), token: usize) usize {
            c.acquired += 1;
            return token;
        }
        fn release(ctx: *anyopaque, token: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(token < c.seen.len and !c.seen[token]);
            c.seen[token] = true;
            c.released += 1;
        }
    };
    const Q = PriorityQueues(2, 2);
    var q: Q = undefined;
    q.init();
    var state: TaskState = .{};
    var counts: Counts = .{};
    const epoch = state.warm().?;
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(counts.acquire(1), epoch));
    const request = state.request();
    try std.testing.expectEqual(TaskState.RequestKind.promoted, request.kind);
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(counts.acquire(2), epoch));
    const hi = q.pop().?;
    try std.testing.expect(state.claim(hi.epoch, hi.requested));
    try std.testing.expectEqual(TaskState.Completion.retain, state.finish(hi.epoch, true, true));
    Counts.release(&counts, hi.token);
    const stale = q.pop().?;
    try std.testing.expect(!state.claim(stale.epoch, stale.requested));
    Counts.release(&counts, stale.token);
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(counts.acquire(3), 2));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(counts.acquire(4), 2));
    const rejected = counts.acquire(5);
    try std.testing.expectEqual(Q.Admission.queue_full, q.enqueueWarm(rejected, 2));
    Counts.release(&counts, rejected);
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(counts.acquire(6), 3));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(counts.acquire(7), 3));
    const deferred_token = counts.acquire(8);
    try std.testing.expectEqual(Q.Admission.defer_requested, q.enqueueRequested(deferred_token, 3));
    Counts.release(&counts, deferred_token);
    q.drain(&counts, Counts.release);
    try std.testing.expectEqual(@as(usize, 8), counts.acquired);
    try std.testing.expectEqual(counts.acquired, counts.released);
    for (counts.seen[1..]) |released| try std.testing.expect(released);
}

test "requested enqueue is FIFO but bump goes to the front" {
    const Q = PriorityQueues(8, 4);
    var q: Q = undefined;
    q.init();
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueWarm(1, 1));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(2, 1));
    try std.testing.expectEqual(Q.Admission.accepted, q.enqueueRequested(3, 1));
    try std.testing.expectEqual(Q.Admission.accepted, q.bumpRequested(4, 1));
    try std.testing.expectEqual(Q.Admission.accepted, q.bumpRequested(5, 1));
    for ([_]usize{ 5, 4, 2, 3, 1 }) |token| {
        try std.testing.expectEqual(token, q.pop().?.token);
    }
    try std.testing.expect(q.pop() == null);
}

/// Experimental worker pool with futex-based parking. Legacy bounded-queue
/// submissions transfer tokens directly to the callback. Managed node
/// submissions borrow tokens during processing and transfer them to a release
/// callback after all links have retired. Rejected tokens remain caller-owned.
/// This is not yet connected to PSO result publication or Rust Arc lifetimes.
pub fn WorkerPool(comptime worker_count: usize, comptime requested_capacity: usize, comptime warm_capacity: usize) type {
    if (worker_count == 0) @compileError("at least one worker is required");
    return struct {
        const Self = @This();
        pub const Queues = PriorityQueues(requested_capacity, warm_capacity);
        pub const Work = Queues.Work;
        pub const Submit = enum { accepted, warm_full, defer_requested, stopped, not_started };
        pub const Priority = enum { warm, requested, bump };
        pub const Process = *const fn (*anyopaque, Work) void;
        pub const CompileResult = DualOverflow(worker_count).CompileResult;
        pub const ManagedProcess = *const fn (*anyopaque, Work) CompileResult;
        pub const ManagedFinalize = *const fn (*anyopaque, usize, u64, bool) void;
        pub const Overflow = DualOverflow(worker_count);
        pub const OverflowSubmit = union(enum) { ring: u64, overflow: u64, warm_full, exhausted, busy, stopped, not_started, invalid };
        pub const Release = *const fn (*anyopaque, usize) void;
        queues: Queues,
        overflow: Overflow = .{},
        overflow_release: ?Release = null,
        managed_process: ?ManagedProcess = null,
        managed_finalize: ?ManagedFinalize = null,
        // A futex epoch prevents missed wakeups without a pool-wide queue
        // mutex. Timed waits also bound the 32-bit epoch wraparound case.
        event: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        sleepers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        publishers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        started: usize = 0,
        threads: [worker_count]std.Thread = undefined,
        context: *anyopaque,
        process: Process,

        /// The pool must stay at a stable address until stop() returns.
        pub fn init(self: *Self, context: *anyopaque, process: Process) void {
            self.* = .{ .queues = undefined, .context = context, .process = process };
            self.queues.init();
        }

        /// Start exactly once. If any spawn fails, stop and join all workers
        /// already started, then report the failure.
        pub fn start(self: *Self) !void {
            return self.startCount(worker_count);
        }

        pub fn startCount(self: *Self, count: usize) !void {
            if (count == 0 or count > worker_count) return error.InvalidWorkerCount;
            std.debug.assert(self.started == 0 and !self.stopping.load(.seq_cst));
            while (self.started < count) {
                const thread = std.Thread.spawn(.{}, worker, .{ self, self.started }) catch |err| {
                    self.stop();
                    return err;
                };
                self.threads[self.started] = thread;
                self.started += 1;
            }
            self.running.store(true, .seq_cst);
        }

        fn notify(self: *Self, all: bool) void {
            _ = self.event.fetchAdd(1, .seq_cst);
            if (self.sleepers.load(.seq_cst) != 0) {
                std.Thread.Futex.wake(&self.event, if (all) std.math.maxInt(u32) else 1);
            }
        }

        /// The queue owns a token only after accepted. Publishers are tracked
        /// across shutdown so a worker cannot exit ahead of an in-flight push.
        pub fn submit(self: *Self, token: usize, epoch: usize, priority: Priority) Submit {
            if (self.stopping.load(.seq_cst)) return .stopped;
            if (!self.running.load(.seq_cst)) return .not_started;
            _ = self.publishers.fetchAdd(1, .seq_cst);
            defer {
                const previous = self.publishers.fetchSub(1, .seq_cst);
                if (previous == 1 and self.stopping.load(.seq_cst)) self.notify(true);
            }
            if (self.stopping.load(.seq_cst)) return .stopped;
            const result = switch (priority) {
                .warm => self.queues.enqueueWarm(token, epoch),
                .requested => self.queues.enqueueRequested(token, epoch),
                .bump => self.queues.bumpRequested(token, epoch),
            };
            return switch (result) {
                .accepted => accepted: {
                    self.notify(false);
                    break :accepted .accepted;
                },
                .queue_full => .warm_full,
                .defer_requested => .defer_requested,
            };
        }

        /// The caller supplies an embedded node and a release callback before
        /// starting workers. The overflow callback borrows its token; release
        /// transfers ownership only after both links pass their hazard scans.
        pub fn submitRequestedNode(self: *Self, node: *Overflow.Node, token: usize, epoch: usize) OverflowSubmit {
            if (token == 0 or self.overflow_release == null or self.managed_process == null or self.managed_finalize == null) return .invalid;
            if (self.stopping.load(.seq_cst)) return .stopped;
            if (!self.running.load(.seq_cst)) return .not_started;
            _ = self.publishers.fetchAdd(1, .seq_cst);
            defer {
                const old = self.publishers.fetchSub(1, .seq_cst);
                if (old == 1 and self.stopping.load(.seq_cst)) self.notify(true);
            }
            if (self.stopping.load(.seq_cst)) return .stopped;
            const result = self.overflow.admitToRing(node, token, epoch, &self.queues.high);
            switch (result) {
                .ring => |gen| { self.notify(false); return .{ .ring = gen }; },
                .overflow => |gen| { self.notify(false); return .{ .overflow = gen }; },
                .busy => return .busy,
                .exhausted => return .exhausted,
                .invalid => return .invalid,
                .warm_full => unreachable,
            }
        }
        pub fn submitWarmNode(self: *Self, node: *Overflow.Node, token: usize, epoch: usize) OverflowSubmit {
            if (token == 0 or self.overflow_release == null or self.managed_process == null or self.managed_finalize == null) return .invalid;
            if (self.stopping.load(.seq_cst)) return .stopped;
            if (!self.running.load(.seq_cst)) return .not_started;
            _ = self.publishers.fetchAdd(1, .seq_cst);
            defer {
                const old = self.publishers.fetchSub(1, .seq_cst);
                if (old == 1 and self.stopping.load(.seq_cst)) self.notify(true);
            }
            if (self.stopping.load(.seq_cst)) return .stopped;
            const result = self.overflow.admitWarm(node, token, epoch, &self.queues.low);
            switch (result) {
                .ring => |gen| { self.notify(false); return .{ .ring = gen }; },
                .warm_full => return .warm_full,
                .busy => return .busy,
                .exhausted => return .exhausted,
                .invalid => return .invalid,
                .overflow => unreachable,
            }
        }
        pub fn requestWarmNode(self: *Self, node: *Overflow.Node, gen: u64) TaskState.RequestKind {
            if (self.stopping.load(.seq_cst) or !self.running.load(.seq_cst)) return .exhausted;
            _ = self.publishers.fetchAdd(1, .seq_cst);
            defer {
                const old = self.publishers.fetchSub(1, .seq_cst);
                if (old == 1 and self.stopping.load(.seq_cst)) self.notify(true);
            }
            if (self.stopping.load(.seq_cst) or gen > std.math.maxInt(u48)) return .exhausted;
            const result = node.task.requestEpoch(@intCast(gen));
            if (result == .promoted) {
                // If already claimed, runClaim observes the promoted state.
                _ = self.overflow.bump(node, gen);
                self.notify(false);
            }
            return result;
        }
        pub fn bumpOverflow(self: *Self, node: *Overflow.Node, gen: u64) Overflow.Bump {
            if (self.stopping.load(.seq_cst) or !self.running.load(.seq_cst)) return .unavailable;
            _ = self.publishers.fetchAdd(1, .seq_cst);
            defer {
                const old = self.publishers.fetchSub(1, .seq_cst);
                if (old == 1 and self.stopping.load(.seq_cst)) self.notify(true);
            }
            if (self.stopping.load(.seq_cst)) return .unavailable;
            const result = self.overflow.bump(node, gen);
            if (result == .accepted) self.notify(false);
            return result;
        }
        fn processOverflow(ptr: *anyopaque, token: usize, epoch: usize, generation: u64, requested: bool) CompileResult {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.managed_process.?(self.context, .{ .token = token, .epoch = epoch, .generation = generation, .requested = requested, .borrowed = true });
        }
        fn finalizeOverflow(ptr: *anyopaque, token: usize, generation: u64, keep: bool) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.managed_finalize.?(self.context, token, generation, keep);
        }
        fn collectOverflow(self: *Self) void {
            if (self.overflow_release) |release| self.overflow.collect(self.context, release);
        }
        fn workOnce(self: *Self, slot: usize) bool {
            self.collectOverflow();
            if (self.overflow.runBump(slot, self, processOverflow, finalizeOverflow)) return true;
            if (self.queues.bumps.pop(slot)) |e| {
                self.process(self.context, .{ .token = e.token, .epoch = e.epoch, .requested = true });
                return true;
            }
            if (self.queues.high.popEntry()) |e| {
                if (e.managed) {
                    const node: *Overflow.Node = @ptrFromInt(e.token);
                    self.overflow.runRing(node, self, processOverflow, finalizeOverflow, self.context, self.overflow_release.?);
                } else {
                    self.process(self.context, .{ .token = e.token, .epoch = e.epoch, .requested = true });
                }
                return true;
            }
            if (self.overflow.runNormal(slot, self, processOverflow, finalizeOverflow)) return true;
            if (self.queues.low.popEntry()) |e| {
                if (e.managed) {
                    const node: *Overflow.Node = @ptrFromInt(e.token);
                    self.overflow.runRing(node, self, processOverflow, finalizeOverflow, self.context, self.overflow_release.?);
                } else {
                    self.process(self.context, .{ .token = e.token, .epoch = e.epoch, .requested = false });
                }
                return true;
            }
            return false;
        }

        fn worker(self: *Self, slot: usize) void {
            while (true) {
                const observed = self.event.load(.seq_cst);
                if (self.workOnce(slot)) continue;
                if (self.stopping.load(.seq_cst) and self.publishers.load(.seq_cst) == 0) {
                    // A publisher can finish between the earlier empty pop
                    // and our quiescence check. Recheck after that observation.
                    if (self.workOnce(slot)) continue;
                    return;
                }
                _ = self.sleepers.fetchAdd(1, .seq_cst);
                // Retry after registering as a waiter: a concurrent publisher
                // must either change the epoch or observe a registered waiter.
                if (self.workOnce(slot)) {
                    _ = self.sleepers.fetchSub(1, .seq_cst);
                    continue;
                }
                if (self.stopping.load(.seq_cst) and self.publishers.load(.seq_cst) == 0) {
                    _ = self.sleepers.fetchSub(1, .seq_cst);
                    if (self.workOnce(slot)) continue;
                    return;
                }
                std.Thread.Futex.timedWait(&self.event, observed, 50 * std.time.ns_per_ms) catch {};
                _ = self.sleepers.fetchSub(1, .seq_cst);
            }
        }

        /// Reject new submissions, drain accepted work, wake and join every
        /// worker. Must be called by an external thread, never from process().
        /// Submission callers must stop before the pool storage is destroyed.
        pub fn stop(self: *Self) void {
            self.stopping.store(true, .seq_cst);
            self.notify(true);
            for (self.threads[0..self.started]) |thread| thread.join();
            self.started = 0;
            // Quiescence clears all worker hazards; finish deferred releases.
            self.collectOverflow();
        }
    };
}

test "parked workers wake, process all accepted tokens, and stop" {
    const P = WorkerPool(4, 64, 64);
    const count = 4000;
    const Context = struct {
        seen: [count]std.atomic.Value(u8),
        completed: std.atomic.Value(usize),
        duplicates: std.atomic.Value(usize),
        fn process(ptr: *anyopaque, work: P.Work) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            if (c.seen[work.token - 1].fetchAdd(1, .monotonic) != 0)
                _ = c.duplicates.fetchAdd(1, .monotonic);
            _ = c.completed.fetchAdd(1, .release);
        }
    };
    const context = try std.testing.allocator.create(Context);
    defer std.testing.allocator.destroy(context);
    for (&context.seen) |*v| v.* = std.atomic.Value(u8).init(0);
    context.completed = std.atomic.Value(usize).init(0);
    context.duplicates = std.atomic.Value(usize).init(0);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.init(context, Context.process);
    try std.testing.expectEqual(P.Submit.not_started, pool.submit(1, 0, .requested));
    try pool.start();
    for (0..count) |i| {
        while (true) {
            const priority: P.Priority = switch (i % 3) {
                0 => .warm,
                1 => .requested,
                else => .bump,
            };
            switch (pool.submit(i + 1, i, priority)) {
                .accepted => break,
                .warm_full, .defer_requested => std.Thread.yield() catch {},
                .stopped, .not_started => return error.UnexpectedStop,
            }
        }
    }
    pool.stop();
    try std.testing.expectEqual(P.Submit.stopped, pool.submit(1, 0, .requested));
    try std.testing.expectEqual(@as(usize, count), context.completed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), context.duplicates.load(.monotonic));
    for (&context.seen) |*v| try std.testing.expectEqual(@as(u8, 1), v.load(.monotonic));
}

test "failed warmup is retained as failure even when discard was allowed" {
    var state: TaskState = .{};
    const epoch = state.warm().?;
    try std.testing.expect(state.claim(epoch, false));
    try std.testing.expectEqual(TaskState.Completion.retain, state.finish(epoch, true, false));
    try std.testing.expectEqual(TaskState.RequestKind.failed, state.request().kind);
}

// Experimental C ABI for testing ownership transfer independently of the
// runtime integration. Creating/destroying the pool must be serialized with
// all submitters, and destroy must not be called by a pool callback. Callbacks
// must not unwind across this C boundary. On Linux, build this Zig library
// with -lc so foreign-language callbacks run on pthread-compatible threads.
const NativePool = WorkerPool(32, 4096, 131072);
const NativeCallback = *const fn (?*anyopaque, usize, usize, u8) callconv(.C) void;
const NativeCallbackV2 = *const fn (?*anyopaque, usize, usize, u64, u8, u8) callconv(.C) u8;
const NativeRelease = *const fn (?*anyopaque, usize) callconv(.C) void;
const NativeFinalize = *const fn (?*anyopaque, usize, u64, u8) callconv(.C) void;
const NativeContext = struct {
    pool: NativePool,
    user: ?*anyopaque,
    callback: ?NativeCallback = null,
    callback_v2: ?NativeCallbackV2 = null,
    release: ?NativeRelease = null,
    finalize: ?NativeFinalize = null,

    fn releaseOverflow(ptr: *anyopaque, token: usize) void {
        const self: *NativeContext = @ptrCast(@alignCast(ptr));
        self.release.?(self.user, token);
    }
    fn processManaged(ptr: *anyopaque, work: NativePool.Work) NativePool.CompileResult {
        const self: *NativeContext = @ptrCast(@alignCast(ptr));
        return switch (self.callback_v2.?(self.user, work.token, work.epoch, work.generation, @intFromBool(work.requested), 1)) {
            1 => .retained,
            2 => .discardable,
            else => .failed,
        };
    }
    fn finalizeManaged(ptr: *anyopaque, token: usize, generation: u64, keep: bool) void {
        const self: *NativeContext = @ptrCast(@alignCast(ptr));
        self.finalize.?(self.user, token, generation, @intFromBool(keep));
    }
    fn process(ptr: *anyopaque, work: NativePool.Work) void {
        const self: *NativeContext = @ptrCast(@alignCast(ptr));
        if (self.callback_v2) |callback| {
            _ = callback(self.user, work.token, work.epoch, 0, @intFromBool(work.requested), @intFromBool(work.borrowed));
        } else {
            // The legacy API cannot submit overflow nodes.
            std.debug.assert(!work.borrowed);
            self.callback.?(self.user, work.token, work.epoch, @intFromBool(work.requested));
        }
    }
};

/// Creates a pool of 1..32 workers. Returns null on allocation/spawn failure.
export fn larp_pso_pool_create(user: ?*anyopaque, callback: NativeCallback, workers: usize) callconv(.C) ?*NativeContext {
    if (workers == 0 or workers > 32) return null;
    const ctx = std.heap.page_allocator.create(NativeContext) catch return null;
    ctx.* = .{ .pool = undefined, .user = user, .callback = callback };
    ctx.pool.init(ctx, NativeContext.process);
    ctx.pool.startCount(workers) catch {
        std.heap.page_allocator.destroy(ctx);
        return null;
    };
    return ctx;
}

/// Experimental generation-aware ABI distinguishes legacy callback-owned tokens from managed borrowed
/// tokens. The managed callback stages a result and returns 0 for failure, 1
/// for retained success or 2 for discardable warm success. The finalize
/// callback publishes (keep=1) or drops (keep=0) that staged result. Both
/// callbacks receive the pool-unique generation (zero for legacy entries). Ready and
/// Failed are published only after finalize returns. A managed token is
/// released after all links are safe; callbacks must not unwind.
export fn larp_pso_pool_create_v3(user: ?*anyopaque, callback: NativeCallbackV2, finalize: NativeFinalize, release: NativeRelease, workers: usize) callconv(.C) ?*NativeContext {
    if (workers == 0 or workers > 32) return null;
    const ctx = std.heap.page_allocator.create(NativeContext) catch return null;
    ctx.* = .{ .pool = undefined, .user = user, .callback_v2 = callback, .release = release, .finalize = finalize };
    ctx.pool.init(ctx, NativeContext.process);
    ctx.pool.overflow_release = NativeContext.releaseOverflow;
    ctx.pool.managed_process = NativeContext.processManaged;
    ctx.pool.managed_finalize = NativeContext.finalizeManaged;
    ctx.pool.startCount(workers) catch {
        std.heap.page_allocator.destroy(ctx);
        return null;
    };
    return ctx;
}

/// Allocate storage as part of the caller-owned Pending; initialize only when
/// no worker can access it. Never move it while either queue owns a link.
export fn larp_pso_node_size() callconv(.C) usize { return @sizeOf(NativePool.Overflow.Node); }
export fn larp_pso_node_align() callconv(.C) usize { return @alignOf(NativePool.Overflow.Node); }
export fn larp_pso_node_init(node: *NativePool.Overflow.Node) callconv(.C) void { node.* = .{}; }

/// Returns 1 ring, 2 overflow (generation written), 3 generation exhausted,
/// 4 node busy, 5 stopped, 6 not started, 0 invalid. Ownership transfers only
/// for 1 and 2. This does not implement the production Pending state machine.
export fn larp_pso_pool_submit_node(ctx: *NativeContext, node: *NativePool.Overflow.Node, token: usize, epoch: usize, generation: *u64) callconv(.C) u8 {
    if (ctx.callback_v2 == null) return 0;
    return switch (ctx.pool.submitRequestedNode(node, token, epoch)) {
        .ring => |gen| result: { generation.* = gen; break :result 1; },
        .overflow => |gen| result: { generation.* = gen; break :result 2; },
        .exhausted => 3,
        .busy => 4,
        .warm_full => 7,
        .stopped => 5,
        .not_started => 6,
        .invalid => 0,
    };
}
/// Managed warmup; 1 accepted, 7 queue full (caller keeps ownership),
/// 3 generation exhausted, 4 busy, 5 stopped, 6 not started, 0 invalid.
export fn larp_pso_pool_submit_warm_node(ctx: *NativeContext, node: *NativePool.Overflow.Node, token: usize, epoch: usize, generation: *u64) callconv(.C) u8 {
    if (ctx.callback_v2 == null) return 0;
    return switch (ctx.pool.submitWarmNode(node, token, epoch)) {
        .ring => |gen| result: { generation.* = gen; break :result 1; },
        .warm_full => 7,
        .exhausted => 3,
        .busy => 4,
        .stopped => 5,
        .not_started => 6,
        .invalid => 0,
        .overflow => unreachable,
    };
}
/// Promote or observe a managed warm generation. The caller holds its own Arc
/// throughout. 1 promoted while queued, 2 in-flight promotion, 3 already
/// requested, 4 ready, 5 failed, 0 stale, idle, stopped or invalid.
export fn larp_pso_pool_request_warm_node(ctx: *NativeContext, node: *NativePool.Overflow.Node, generation: u64) callconv(.C) u8 {
    if (ctx.callback_v2 == null) return 0;
    return switch (ctx.pool.requestWarmNode(node, generation)) {
        .promoted => 1,
        .compiling => 2,
        .already_requested => 3,
        .ready => 4,
        .failed => 5,
        else => 0,
    };
}

/// The caller must retain a reference protecting the node throughout the call.
/// Returns 1 accepted, 2 already bumped, 0 unavailable.
export fn larp_pso_pool_bump_node(ctx: *NativeContext, node: *NativePool.Overflow.Node, generation: u64) callconv(.C) u8 {
    if (ctx.callback_v2 == null) return 0;
    return switch (ctx.pool.bumpOverflow(node, generation)) {
        .accepted => 1,
        .already_bumped => 2,
        .unavailable => 0,
    };
}

/// Wait for a managed generation. The caller must hold an independent owner
/// of the containing Pending for the entire wait. 1 ready, 2 failed,
/// 3 stale/discarded, 4 timeout or invalid generation.
export fn larp_pso_node_wait(node: *NativePool.Overflow.Node, generation: u64, timeout_ns: u64) callconv(.C) u8 {
    if (generation > std.math.maxInt(u48)) return 4;
    return switch (node.task.waitTerminal(@intCast(generation), timeout_ns)) {
        .ready => 1,
        .failed => 2,
        .discarded_or_stale => 3,
        .timed_out => 4,
    };
}

/// `priority`: 0 warm, 1 requested FIFO, 2 requested bump. Return values:
/// 0 invalid, 1 accepted, 2 warm full, 3 requested deferred, 4 stopped,
/// 5 not started. The queue owns the nonzero token only for result 1.
export fn larp_pso_pool_submit(ctx: *NativeContext, token: usize, epoch: usize, priority: u8) callconv(.C) u8 {
    if (token == 0) return 0;
    const kind: NativePool.Priority = switch (priority) {
        0 => .warm,
        1 => .requested,
        2 => .bump,
        else => return 0,
    };
    return switch (ctx.pool.submit(token, epoch, kind)) {
        .accepted => 1,
        .warm_full => 2,
        .defer_requested => 3,
        .stopped => 4,
        .not_started => 5,
    };
}

/// Rejects submissions and waits for accepted callbacks to complete.
export fn larp_pso_pool_destroy(ctx: *NativeContext) callconv(.C) void {
    ctx.pool.stop();
    std.heap.page_allocator.destroy(ctx);
}

test "shutdown racing producers completes every accepted token" {
    const P = WorkerPool(4, 16, 16);
    const Shared = struct {
        pool: P,
        arrived: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        accepted: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        completed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn process(ptr: *anyopaque, _: P.Work) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.completed.fetchAdd(1, .seq_cst);
        }
        fn produce(self: *@This()) void {
            _ = self.arrived.fetchAdd(1, .seq_cst);
            while (true) {
                switch (self.pool.submit(1, 1, .requested)) {
                    .accepted => _ = self.accepted.fetchAdd(1, .seq_cst),
                    .defer_requested => std.Thread.yield() catch {},
                    .stopped => return,
                    .warm_full, .not_started => unreachable,
                }
            }
        }
    };
    for (0..20) |_| {
        const shared = try std.testing.allocator.create(Shared);
        defer std.testing.allocator.destroy(shared);
        shared.* = .{ .pool = undefined };
        shared.pool.init(shared, Shared.process);
        try shared.pool.start();
        var producers: [4]std.Thread = undefined;
        for (&producers) |*t| t.* = try std.Thread.spawn(.{}, Shared.produce, .{shared});
        while (shared.arrived.load(.seq_cst) != producers.len) std.Thread.yield() catch {};
        while (shared.accepted.load(.seq_cst) < 100) std.Thread.yield() catch {};
        shared.pool.stop();
        for (producers) |t| t.join();
        try std.testing.expectEqual(shared.accepted.load(.seq_cst), shared.completed.load(.seq_cst));
    }
}

/// Embedded, single-membership node for a multiple-producer, single-consumer
/// batch stack. The owner must keep the node alive while linked (normally by
/// transferring one strong reference in Entry.token). Duplicate push returns
/// false and does not transfer the new token. A node may only be reused after
/// the consumer clears linked; the consumer copies Entry and next first.
///
/// This primitive intentionally uses atomic *batch detach*, not a Treiber
/// single-node pop: producers never dereference the observed head, and only
/// the sole consumer reads nodes after detachment. It is not a complete PSO
/// spillover policy and is not connected to WorkerPool or Pending.
pub const IntrusiveNode = struct {
    next: std.atomic.Value(?*IntrusiveNode) = std.atomic.Value(?*IntrusiveNode).init(null),
    linked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    entry: Entry = .{ .token = 0, .epoch = 0 },
};

pub const IntrusiveStack = struct {
    head: std.atomic.Value(?*IntrusiveNode) = std.atomic.Value(?*IntrusiveNode).init(null),
    consumer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// A successful push transfers one reference; failed push retains it.
    pub fn push(self: *IntrusiveStack, node: *IntrusiveNode, entry: Entry) bool {
        if (entry.token == 0) return false;
        if (node.linked.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
        node.entry = entry;
        var head = self.head.load(.acquire);
        while (true) {
            node.next.store(head, .monotonic);
            if (self.head.cmpxchgStrong(head, node, .acq_rel, .acquire)) |observed| {
                head = observed;
            } else return true;
        }
    }

    /// Detaches one batch; a simultaneous second consumer fails without
    /// touching it. Tokens pushed during the callback form a later batch.
    /// The callback owns each transferred token and must not unwind.
    pub fn drainBatch(self: *IntrusiveStack, context: *anyopaque, consume: *const fn (*anyopaque, Entry) void) ?usize {
        if (self.consumer.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return null;
        defer self.consumer.store(false, .release);
        var current = self.head.swap(null, .acq_rel);
        var count: usize = 0;
        while (current) |node| {
            const next = node.next.load(.monotonic);
            const entry = node.entry;
            node.linked.store(false, .release);
            consume(context, entry);
            count += 1;
            current = next;
        }
        return count;
    }
};

test "intrusive stack rejects duplicate membership and transfers each token" {
    const Values = struct {
        items: [3]Entry = undefined,
        len: usize = 0,
        fn consume(ptr: *anyopaque, entry: Entry) void {
            const v: *@This() = @ptrCast(@alignCast(ptr));
            v.items[v.len] = entry;
            v.len += 1;
        }
    };
    var stack: IntrusiveStack = .{};
    var nodes = [_]IntrusiveNode{.{}} ** 3;
    var result: Values = .{};
    for (&nodes, 1..) |*node, i| try std.testing.expect(stack.push(node, .{ .token = i, .epoch = i + 10 }));
    try std.testing.expect(!stack.push(&nodes[0], .{ .token = 9, .epoch = 0 }));
    try std.testing.expectEqual(@as(?usize, 3), stack.drainBatch(&result, Values.consume));
    try std.testing.expectEqual(@as(usize, 3), result.items[0].token);
    try std.testing.expectEqual(@as(usize, 2), result.items[1].token);
    try std.testing.expectEqual(@as(usize, 1), result.items[2].token);
    try std.testing.expect(stack.push(&nodes[0], .{ .token = 1, .epoch = 99 }));
    var later: Values = .{};
    try std.testing.expectEqual(@as(?usize, 1), stack.drainBatch(&later, Values.consume));
    try std.testing.expectEqual(@as(usize, 99), later.items[0].epoch);
}

test "intrusive stack concurrent producers retain single membership on reused nodes" {
    const producers = 4;
    const iterations = 4000;
    const Shared = struct {
        stack: IntrusiveStack = .{},
        nodes: [producers]IntrusiveNode = [_]IntrusiveNode{.{}} ** producers,
        done: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        seen: [producers]usize = [_]usize{0} ** producers,
        fn producer(s: *@This(), id: usize) void {
            for (0..iterations) |i| {
                while (!s.stack.push(&s.nodes[id], .{ .token = id + 1, .epoch = i })) std.atomic.spinLoopHint();
            }
            _ = s.done.fetchAdd(1, .release);
        }
        fn consume(ptr: *anyopaque, entry: Entry) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.seen[entry.token - 1] += 1;
        }
    };
    var s: Shared = .{};
    var threads: [producers]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.producer, .{ &s, i });
    while (s.done.load(.acquire) != producers) {
        _ = s.stack.drainBatch(&s, Shared.consume).?;
        std.atomic.spinLoopHint();
    }
    for (threads) |t| t.join();
    _ = s.stack.drainBatch(&s, Shared.consume).?;
    for (s.seen) |count| try std.testing.expectEqual(@as(usize, iterations), count);
}

test "retaining live nodes does not prevent Treiber head ABA" {
    // Deterministic interleaving of a naive pop. All three objects remain
    // alive for the entire test: no allocator reuse or reclamation is needed
    // for the ABA corruption to occur.
    const Node = struct { next: ?*@This() = null };
    var a: Node = .{};
    var b: Node = .{};
    var c: Node = .{};
    a.next = &b;
    b.next = &c;
    var head = std.atomic.Value(?*Node).init(&a);

    // Consumer 1 reads head and next, then is preempted.
    const old_head = head.load(.acquire);
    const old_next = old_head.?.next;
    try std.testing.expect(old_head.? == &a and old_next.? == &b);
    // Consumer 2 pops A and B, then reinserts still-live A before C.
    try std.testing.expect(head.cmpxchgStrong(&a, &b, .acq_rel, .acquire) == null);
    try std.testing.expect(head.cmpxchgStrong(&b, &c, .acq_rel, .acquire) == null);
    a.next = &c;
    try std.testing.expect(head.cmpxchgStrong(&c, &a, .acq_rel, .acquire) == null);
    // Consumer 1's stale CAS succeeds: B is resurrected despite being held
    // by consumer 2, and the current A -> C chain is lost from the head.
    try std.testing.expect(head.cmpxchgStrong(old_head, old_next, .acq_rel, .acquire) == null);
    try std.testing.expect(head.load(.acquire).? == &b);
    try std.testing.expect(a.next.? == &c);
}

/// Experimental MPMC Treiber stack with explicit hazard slots. Consumers must
/// have unique slot numbers and leave the returned node retired until a scan
/// confirms no hazard protects it. Its owner must retain the node and token
/// during retirement; this primitive does not implement that ownership list.
/// A caller may only release or reuse a retired node after recycle() succeeds.
pub fn HazardStack(comptime consumers: usize) type {
    if (consumers == 0) @compileError("hazard slot count must be nonzero");
    return struct {
        const Self = @This();
        pub const Node = struct {
            next: std.atomic.Value(?*Node) = std.atomic.Value(?*Node).init(null),
            retire_next: std.atomic.Value(?*Node) = std.atomic.Value(?*Node).init(null),
            retire_queued: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            // 0 free, 1 reserved for publication, 2 linked, 3 retired.
            phase: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
            // A mark records a request on this publication only. It does not
            // move the node or by itself guarantee front-of-queue priority.
            node_state: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
            entry: Entry = .{ .token = 0, .epoch = 0 },
        };
        const linked: u64 = 1;
        const bumped: u64 = 2;
        const claimed: u64 = 4;
        const generation_shift = 16;
        const max_generation = std.math.maxInt(u48);
        pub const Mark = enum { marked, already_marked, unavailable };

        /// The caller keeps the allocation alive, passes the publication's
        /// generation, and must never reuse a generation for this node. The
        /// primitive cannot enforce that rule for arbitrary caller epochs.
        /// CAS, rather than load-then-fetchOr, linearizes against claim.
        pub fn markBumped(node: *Node, generation: u64) Mark {
            if (generation > max_generation) return .unavailable;
            var state = node.node_state.load(.seq_cst);
            while (true) {
                if (state >> generation_shift != generation or state & linked == 0 or state & claimed != 0) return .unavailable;
                if (state & bumped != 0) return .already_marked;
                if (node.node_state.cmpxchgStrong(state, state | bumped, .seq_cst, .seq_cst)) |seen| {
                    state = seen;
                } else return .marked;
            }
        }

        head: std.atomic.Value(?*Node) = std.atomic.Value(?*Node).init(null),
        retired: std.atomic.Value(?*Node) = std.atomic.Value(?*Node).init(null),
        collecting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        hazards: [consumers]std.atomic.Value(?*Node) = [_]std.atomic.Value(?*Node){std.atomic.Value(?*Node).init(null)} ** consumers,

        pub fn push(self: *Self, node: *Node, entry: Entry) bool {
            if (entry.token == 0) return false;
            if (node.phase.cmpxchgStrong(0, 1, .seq_cst, .seq_cst) != null) return false;
            node.entry = entry;
            // Out-of-range epochs can still be used by the generic stack,
            // but cannot be marked through the 48-bit generation API. The
            // caller must not wrap or reuse generations for a node.
            const marked_state: u64 = if (entry.epoch <= max_generation)
                (@as(u64, @intCast(entry.epoch)) << generation_shift) | linked
            else
                0;
            node.node_state.store(marked_state, .seq_cst);
            node.phase.store(2, .seq_cst);
            var head = self.head.load(.seq_cst);
            while (true) {
                node.next.store(head, .seq_cst);
                if (self.head.cmpxchgStrong(head, node, .seq_cst, .seq_cst)) |observed| {
                    head = observed;
                } else return true;
            }
        }

        /// A successful pop transfers the node and its token to the caller.
        /// The caller owns retirement until recycle() succeeds. The slot must
        /// not be used by another operation before this call returns.
        pub fn pop(self: *Self, slot: usize) ?*Node {
            std.debug.assert(slot < consumers);
            while (true) {
                const node = self.head.load(.seq_cst) orelse {
                    self.hazards[slot].store(null, .seq_cst);
                    return null;
                };
                self.hazards[slot].store(node, .seq_cst);
                if (self.head.load(.seq_cst) != node) {
                    self.hazards[slot].store(null, .seq_cst);
                    continue;
                }
                const next = node.next.load(.seq_cst);
                if (self.head.cmpxchgStrong(node, next, .seq_cst, .seq_cst) == null) {
                    _ = node.node_state.fetchOr(claimed, .seq_cst);
                    node.phase.store(3, .seq_cst);
                    self.hazards[slot].store(null, .seq_cst);
                    return node;
                }
                self.hazards[slot].store(null, .seq_cst);
            }
        }

        /// The popped node's unique owner transfers its token to the retired
        /// list. Its node must remain alive until a collect callback consumes
        /// that token. False leaves ownership with the caller.
        pub fn retire(self: *Self, node: *Node) bool {
            if (node.phase.load(.seq_cst) != 3) return false;
            if (node.retire_queued.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
            self.linkRetired(node);
            return true;
        }

        fn linkRetired(self: *Self, node: *Node) void {
            var head = self.retired.load(.acquire);
            while (true) {
                node.retire_next.store(head, .monotonic);
                if (self.retired.cmpxchgStrong(head, node, .acq_rel, .acquire)) |observed| {
                    head = observed;
                } else return;
            }
        }

        /// Detach and scan one batch. Unsafe-to-reclaim nodes remain on the
        /// list with their ownership token for a later scan. A concurrent
        /// collector returns null. The caller must arrange later retries and
        /// quiescence on shutdown; this function is not a complete lifecycle.
        pub fn collect(self: *Self, context: *anyopaque, release: *const fn (*anyopaque, *Node, Entry) void) ?usize {
            if (self.collecting.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return null;
            defer self.collecting.store(false, .release);
            var current = self.retired.swap(null, .acq_rel);
            var released: usize = 0;
            while (current) |node| {
                const next = node.retire_next.load(.monotonic);
                // Copy before recycle marks the node available to a producer.
                const entry = node.entry;
                // The collector is the unique retirement owner for this node.
                // Clear the marker while phase remains retired, before recycle
                // permits a new generation to be pushed and retired.
                node.retire_queued.store(false, .release);
                if (self.recycle(node)) {
                    release(context, node, entry);
                    released += 1;
                } else {
                    const queued = self.retire(node);
                    std.debug.assert(queued);
                }
                current = next;
            }
            return released;
        }

        /// A false return means another consumer may still dereference this
        /// node. The owner must keep it alive and retry outside the hot path.
        pub fn recycle(self: *Self, node: *Node) bool {
            if (node.phase.load(.seq_cst) != 3) return false;
            for (&self.hazards) |*hazard| {
                if (hazard.load(.seq_cst) == node) return false;
            }
            return node.phase.cmpxchgStrong(3, 0, .seq_cst, .seq_cst) == null;
        }
    };
}

test "hazard prevents a popped node from being reused while observed" {
    const Stack = HazardStack(2);
    var stack: Stack = .{};
    var node: Stack.Node = .{};
    try std.testing.expect(stack.push(&node, .{ .token = 1, .epoch = 1 }));
    // Simulate a consumer suspended after publishing its hazard.
    stack.hazards[0].store(&node, .seq_cst);
    const popped = stack.pop(1).?;
    try std.testing.expect(popped == &node);
    try std.testing.expect(!stack.recycle(popped));
    try std.testing.expect(!stack.push(&node, .{ .token = 2, .epoch = 2 }));
    stack.hazards[0].store(null, .seq_cst);
    try std.testing.expect(stack.recycle(popped));
    try std.testing.expect(stack.push(&node, .{ .token = 2, .epoch = 2 }));
    const popped_again = stack.pop(1).?;
    try std.testing.expectEqual(@as(usize, 2), popped_again.entry.epoch);
    try std.testing.expect(stack.recycle(popped_again));
}

test "MPMC hazard stack transfers distinct nodes exactly once" {
    const producers = 4;
    const readers = 4;
    const each = 1000;
    const total = producers * each;
    const Stack = HazardStack(readers);
    const Shared = struct {
        stack: Stack = .{},
        nodes: [total]Stack.Node = [_]Stack.Node{.{}} ** total,
        seen: [total]std.atomic.Value(u8) = [_]std.atomic.Value(u8){std.atomic.Value(u8).init(0)} ** total,
        complete: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        duplicates: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn produce(s: *@This(), id: usize) void {
            for (0..each) |i| {
                const at = id * each + i;
                std.debug.assert(s.stack.push(&s.nodes[at], .{ .token = at + 1, .epoch = at }));
            }
        }
        fn consume(s: *@This(), slot: usize) void {
            while (s.complete.load(.acquire) < total) {
                if (s.stack.pop(slot)) |node| {
                    const entry = node.entry;
                    if (s.seen[entry.token - 1].fetchAdd(1, .monotonic) != 0)
                        _ = s.duplicates.fetchAdd(1, .monotonic);
                    // No node is ever freed or pushed again in this test, but
                    // exercise the retirement gate before counting it done.
                    while (!s.stack.recycle(node)) std.atomic.spinLoopHint();
                    _ = s.complete.fetchAdd(1, .release);
                } else std.atomic.spinLoopHint();
            }
        }
    };
    const s = try std.testing.allocator.create(Shared);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    var reader_threads: [readers]std.Thread = undefined;
    for (&reader_threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.consume, .{ s, i });
    var producer_threads: [producers]std.Thread = undefined;
    for (&producer_threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.produce, .{ s, i });
    for (producer_threads) |t| t.join();
    for (reader_threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, total), s.complete.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), s.duplicates.load(.monotonic));
    for (&s.seen) |*v| try std.testing.expectEqual(@as(u8, 1), v.load(.monotonic));
}

test "MPMC hazard stack permits node reuse after hazards retire" {
    const readers = 4;
    const count = 16;
    const iterations = 3000;
    const Stack = HazardStack(readers);
    const Shared = struct {
        stack: Stack = .{},
        nodes: [count]Stack.Node = [_]Stack.Node{.{}} ** count,
        claimed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn cycle(s: *@This(), slot: usize) void {
            for (0..iterations) |_| {
                var node: ?*Stack.Node = null;
                while (node == null) {
                    node = s.stack.pop(slot);
                    if (node == null) std.atomic.spinLoopHint();
                }
                const entry = node.?.entry;
                while (!s.stack.recycle(node.?)) std.atomic.spinLoopHint();
                std.debug.assert(s.stack.push(node.?, entry));
                _ = s.claimed.fetchAdd(1, .monotonic);
            }
        }
    };
    const s = try std.testing.allocator.create(Shared);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    for (&s.nodes, 1..) |*node, i| try std.testing.expect(s.stack.push(node, .{ .token = i, .epoch = i }));
    var threads: [readers]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.cycle, .{ s, i });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, readers * iterations), s.claimed.load(.monotonic));
    var seen = [_]bool{false} ** count;
    var remaining: usize = 0;
    while (s.stack.pop(0)) |node| {
        const id = node.entry.token - 1;
        try std.testing.expect(id < count and !seen[id]);
        seen[id] = true;
        try std.testing.expect(s.stack.recycle(node));
        remaining += 1;
    }
    try std.testing.expectEqual(@as(usize, count), remaining);
}

test "retired ownership is retained until every hazard clears" {
    const Stack = HazardStack(2);
    const Tracker = struct {
        released: usize = 0,
        token: usize = 0,
        fn release(ptr: *anyopaque, _: *Stack.Node, entry: Entry) void {
            const tracker: *@This() = @ptrCast(@alignCast(ptr));
            tracker.released += 1;
            tracker.token = entry.token;
        }
    };
    var stack: Stack = .{};
    var node: Stack.Node = .{};
    var tracker: Tracker = .{};
    try std.testing.expect(stack.push(&node, .{ .token = 91, .epoch = 7 }));
    stack.hazards[0].store(&node, .seq_cst);
    const popped = stack.pop(1).?;
    try std.testing.expect(stack.retire(popped));
    try std.testing.expect(!stack.retire(popped));
    try std.testing.expectEqual(@as(?usize, 0), stack.collect(&tracker, Tracker.release));
    try std.testing.expectEqual(@as(usize, 0), tracker.released);
    try std.testing.expect(!stack.push(&node, .{ .token = 92, .epoch = 8 }));
    stack.hazards[0].store(null, .seq_cst);
    try std.testing.expectEqual(@as(?usize, 1), stack.collect(&tracker, Tracker.release));
    try std.testing.expectEqual(@as(usize, 1), tracker.released);
    try std.testing.expectEqual(@as(usize, 91), tracker.token);
    try std.testing.expectEqual(@as(?usize, 0), stack.collect(&tracker, Tracker.release));
    try std.testing.expect(stack.push(&node, .{ .token = 92, .epoch = 8 }));
    try std.testing.expect(stack.pop(1) != null);
    try std.testing.expect(stack.recycle(&node));
}

test "bump capacity is recovered after hazard-safe retirement" {
    const Q = PriorityQueues(2, 2);
    var q: Q = undefined;
    q.init();
    try std.testing.expectEqual(Q.Admission.accepted, q.bumpRequested(1, 11));
    try std.testing.expectEqual(Q.Admission.accepted, q.bumpRequested(2, 12));
    try std.testing.expectEqual(Q.Admission.defer_requested, q.bumpRequested(3, 13));
    try std.testing.expectEqual(@as(usize, 2), q.pop().?.token);
    try std.testing.expectEqual(Q.Admission.accepted, q.bumpRequested(3, 13));
    try std.testing.expectEqual(@as(usize, 3), q.pop().?.token);
    try std.testing.expectEqual(@as(usize, 1), q.pop().?.token);
    try std.testing.expect(q.pop() == null);
}

/// Experimental intrusive overflow primitive. Each published node and its
/// token remain owned by the list until the reclamation callback runs. A node
/// may represent only one outstanding entry, including during retirement.
/// This is not yet connected to PriorityQueues, the pool, or Rust Pending;
/// in particular it does not implement promotion of an already linked node.
pub fn IntrusiveOverflow(comptime consumers: usize) type {
    return struct {
        const Self = @This();
        const Stack = HazardStack(consumers);
        pub const Node = Stack.Node;
        stack: Stack = .{},

        /// False means the caller retains the token (including if node is
        /// already linked/retired); it is not safe to drop work on false.
        pub fn push(self: *Self, node: *Node, entry: Entry) bool {
            return self.stack.push(node, entry);
        }

        /// Transfers a popped entry to retirement, not to the worker: another
        /// consumer could still hold a hazard on the embedded node. Callers
        /// must keep collecting until all retired entries have been delivered.
        pub fn retireOne(self: *Self, slot: usize) bool {
            const node = self.stack.pop(slot) orelse return false;
            if (!self.stack.retire(node)) unreachable;
            return true;
        }

        /// Callback owns the entry only after a successful hazard scan. A
        /// callback may release the token and embedded node; it must not read
        /// the node after releasing the last owning reference. Re-enqueue must
        /// independently hold a reference to the same node throughout push.
        pub fn collect(self: *Self, context: *anyopaque, deliver: *const fn (*anyopaque, *Node, Entry) void) ?usize {
            return self.stack.collect(context, deliver);
        }
    };
}

test "intrusive overflow retains saturated entries until hazard-safe delivery" {
    const Overflow = IntrusiveOverflow(2);
    const Tracker = struct {
        seen: [5]bool = [_]bool{false} ** 5,
        count: usize = 0,
        fn deliver(ptr: *anyopaque, _: *Overflow.Node, entry: Entry) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            std.debug.assert(entry.token > 0 and entry.token <= self.seen.len);
            const index = entry.token - 1;
            std.debug.assert(!self.seen[index]);
            self.seen[index] = true;
            self.count += 1;
        }
    };
    var fifo: Ring(2) = undefined;
    fifo.init();
    var overflow: Overflow = .{};
    var nodes = [_]Overflow.Node{.{}} ** 3;
    var tracker: Tracker = .{};
    for (1..6) |token| {
        const entry = Entry{ .token = token, .epoch = 1 };
        if (!fifo.pushEntry(entry)) try std.testing.expect(overflow.push(&nodes[token - 3], entry));
    }
    // Simulate a consumer that observed the top before another popped it.
    overflow.stack.hazards[0].store(&nodes[2], .seq_cst);
    try std.testing.expect(overflow.retireOne(1));
    try std.testing.expectEqual(@as(?usize, 0), overflow.collect(&tracker, Tracker.deliver));
    try std.testing.expect(!overflow.push(&nodes[2], .{ .token = 5, .epoch = 2 }));
    overflow.stack.hazards[0].store(null, .seq_cst);
    try std.testing.expectEqual(@as(?usize, 1), overflow.collect(&tracker, Tracker.deliver));
    while (overflow.retireOne(1)) {}
    try std.testing.expectEqual(@as(?usize, 2), overflow.collect(&tracker, Tracker.deliver));
    while (fifo.popEntry()) |entry| Tracker.deliver(&tracker, &nodes[0], entry);
    try std.testing.expectEqual(@as(usize, 5), tracker.count);
    for (tracker.seen) |seen| try std.testing.expect(seen);
}

test "in-place bump is serialized against claim and cannot mark retired nodes" {
    const Stack = HazardStack(1);
    var stack: Stack = .{};
    var node: Stack.Node = .{};
    try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 1));
    try std.testing.expect(stack.push(&node, .{ .token = 7, .epoch = 1 }));
    try std.testing.expectEqual(Stack.Mark.marked, Stack.markBumped(&node, 1));
    try std.testing.expectEqual(Stack.Mark.already_marked, Stack.markBumped(&node, 1));
    try std.testing.expect(stack.pop(0).? == &node);
    try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 1));
    try std.testing.expect(stack.recycle(&node));
    try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 1));
    try std.testing.expect(stack.push(&node, .{ .token = 7, .epoch = 2 }));
    try std.testing.expectEqual(Stack.Mark.marked, Stack.markBumped(&node, 2));
    try std.testing.expect(stack.pop(0).? == &node);
    try std.testing.expect(stack.recycle(&node));
}

test "racing bump and claim preserve the winning mark" {
    const Stack = HazardStack(1);
    const Race = struct {
        stack: Stack = .{},
        node: Stack.Node = .{},
        go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        result: Stack.Mark = .unavailable,
        fn marker(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            self.result = Stack.markBumped(&self.node, 1);
        }
    };
    for (0..256) |_| {
        var race: Race = .{};
        try std.testing.expect(race.stack.push(&race.node, .{ .token = 1, .epoch = 1 }));
        const thread = try std.Thread.spawn(.{}, Race.marker, .{&race});
        race.go.store(true, .release);
        try std.testing.expect(race.stack.pop(0).? == &race.node);
        thread.join();
        const state = race.node.node_state.load(.seq_cst);
        try std.testing.expect(state & 4 != 0);
        if (race.result == .marked) {
            try std.testing.expect(state & 2 != 0);
        } else {
            try std.testing.expectEqual(Stack.Mark.unavailable, race.result);
            try std.testing.expect(state & 2 == 0);
        }
        try std.testing.expect(race.stack.recycle(&race.node));
    }
}

test "stale bump generation cannot mark a reused node" {
    const Stack = HazardStack(1);
    var stack: Stack = .{};
    var node: Stack.Node = .{};
    try std.testing.expect(stack.push(&node, .{ .token = 1, .epoch = 40 }));
    try std.testing.expect(stack.pop(0).? == &node);
    try std.testing.expect(stack.recycle(&node));
    try std.testing.expect(stack.push(&node, .{ .token = 1, .epoch = 41 }));
    try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 40));
    try std.testing.expectEqual(Stack.Mark.marked, Stack.markBumped(&node, 41));
    try std.testing.expect(stack.pop(0).? == &node);
    try std.testing.expect(stack.recycle(&node));
    if (@sizeOf(usize) > 4) {
        try std.testing.expect(stack.push(&node, .{ .token = 1, .epoch = @as(usize, std.math.maxInt(u48)) + 1 }));
        try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 0));
        try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, @as(u64, std.math.maxInt(u48)) + 1));
        try std.testing.expect(stack.pop(0).? == &node);
        try std.testing.expect(stack.recycle(&node));
        try std.testing.expect(stack.push(&node, .{ .token = 1, .epoch = std.math.maxInt(u48) }));
        try std.testing.expectEqual(Stack.Mark.unavailable, Stack.markBumped(&node, 0));
        try std.testing.expectEqual(Stack.Mark.marked, Stack.markBumped(&node, std.math.maxInt(u48)));
        try std.testing.expect(stack.pop(0).? == &node);
        try std.testing.expect(stack.recycle(&node));
    }
}

/// Managed two-link core. Each intrusive link holds one count until its own
/// hazard scan and, if it won the claim, its callback have both completed.
/// The ring owns its link through callback completion; both paths share claim
/// and retirement ownership. This is not connected to production Pending.
pub fn DualOverflow(comptime consumers: usize) type {
    return struct {
        const Self = @This();
        const Stack = HazardStack(consumers);
        const linked: u64 = 1;
        const bumped: u64 = 2;
        const claimed: u64 = 4;
        const preparing: u64 = 8;
        const link_unit: u64 = 1 << 8;
        const link_mask: u64 = 0xff << 8;
        const gen_shift = 16;
        const max_gen: u64 = std.math.maxInt(u48);

        pub const Node = struct {
            normal: Stack.Node = .{},
            bump: Stack.Node = .{},
            state: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
            token: usize = 0,
            work_epoch: usize = 0,
            task: TaskState = .{},
            // Optional shared lifecycle belongs to the token's independently
            // owned object; it must outlive every link, claim and callback.
            shared_task: ?*TaskState = null,
            task_epoch: usize = 0,
            fn taskRef(self: *Node) *TaskState { return self.shared_task orelse &self.task; }
        };
        pub const Admit = union(enum) { accepted: u64, busy, exhausted, invalid };
        pub const PairAdmit = union(enum) {
            accepted: struct { slot: u1, generation: u64 },
            // This includes active callbacks as well as hazard retirement; it
            // does not assert that either slot has reached a hazard scan.
            slots_unavailable,
            exhausted,
            invalid,
        };
        pub const PairQueueAdmit = union(enum) {
            accepted: struct { slot: u1, generation: u64, ring: bool },
            slots_unavailable,
            exhausted,
            invalid,
        };
        pub const QueueAdmit = union(enum) { ring: u64, overflow: u64, warm_full, busy, exhausted, invalid };
        pub const Bump = enum { accepted, already_bumped, unavailable };
        pub const CompileResult = enum { failed, retained, discardable };
        pub const Process = *const fn (*anyopaque, usize, usize, u64, bool) CompileResult;
        pub const Finalize = *const fn (*anyopaque, usize, u64, bool) void;
        pub const Release = *const fn (*anyopaque, usize) void;
        normal: Stack = .{},
        bumps: Stack = .{},
        generations: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn nextGeneration(self: *Self) ?u64 {
            var value = self.generations.load(.seq_cst);
            while (value < max_gen) {
                if (self.generations.cmpxchgStrong(value, value + 1, .seq_cst, .seq_cst)) |actual| {
                    value = actual;
                } else return value + 1;
            }
            return null;
        }
        /// On accepted, transfers exactly one token. All other results leave
        /// ownership with the caller. The node stays at a stable address.
        fn prepare(self: *Self, node: *Node, token: usize, work_epoch: usize, warm: bool) Admit {
            return self.prepareTask(node, token, work_epoch, warm, null, 0);
        }
        // For a shared task, the caller must reserve the task epoch before
        // admission and retain its owner through retirement. On rejection it
        // retains the token AND must arrange retry/rollback of the reservation.
        fn prepareTask(self: *Self, node: *Node, token: usize, work_epoch: usize, warm: bool, shared: ?*TaskState, task_epoch: usize) Admit {
            if (token == 0) return .invalid;
            if (shared) |task| {
                const current = task.state.load(.acquire);
                if (TaskState.epochOf(current) != task_epoch) return .invalid;
                const tag = TaskState.tagOf(current);
                if (if (warm) tag != .warm_queued and tag != .requested else tag != .requested) return .invalid;
            }
            var old = node.state.load(.seq_cst);
            while (true) {
                if (old & (link_mask | preparing) != 0) return .busy;
                // Reserve the slot before consuming a generation. Busy retry
                // probes must not exhaust the pool's finite u48 counter.
                // Clearing linked also prevents an old bump from claiming the
                // reservation while it is being initialized.
                const reserved = (old & ~@as(u64, 0xffff)) | link_unit | preparing;
                if (node.state.cmpxchgStrong(old, reserved, .seq_cst, .seq_cst)) |actual| {
                    old = actual;
                } else break;
            }
            const gen = self.nextGeneration() orelse {
                // No other publisher can touch the reserved slot. Rejection
                // leaves its prior state and token ownership unchanged.
                node.state.store(old, .seq_cst);
                return .exhausted;
            };
            node.token = token;
            node.work_epoch = work_epoch;
            node.shared_task = shared;
            node.task_epoch = if (shared == null) @intCast(gen) else task_epoch;
            // Legacy nodes own their task. A shared task was reserved by the
            // caller and must never be reset by descriptor reuse.
            if (shared == null) {
                node.task.state.store(TaskState.pack(@intCast(gen), if (warm) .warm_queued else .requested), .release);
                node.task.notify();
            }
            node.state.store((gen << gen_shift) | link_unit | linked, .seq_cst);
            return .{ .accepted = gen };
        }
        pub fn admit(self: *Self, node: *Node, token: usize, work_epoch: usize) Admit {
            const result = self.prepare(node, token, work_epoch, false);
            if (result == .accepted) {
                const gen = result.accepted;
                if (!self.normal.push(&node.normal, .{ .token = @intFromPtr(node), .epoch = gen })) unreachable;
            }
            return result;
        }
        /// Experimental shared-lifecycle admission on the normal overflow
        /// contour. This does not provide the production allocator or C ABI.
        pub fn admitShared(self: *Self, node: *Node, token: usize, work_epoch: usize, task: *TaskState, task_epoch: usize, warm: bool) Admit {
            const result = self.prepareTask(node, token, work_epoch, warm, task, task_epoch);
            if (result == .accepted) {
                const gen = result.accepted;
                if (!self.normal.push(&node.normal, .{ .token = @intFromPtr(node), .epoch = gen })) unreachable;
            }
            return result;
        }
        /// Experimental two-slot admission. The caller serializes admission
        /// for each shared task epoch, and independently retains the task and
        /// both embedded slots until the last retire callback has finished.
        /// A rejection transfers neither token nor task reservation: the caller
        /// must retain them and arrange a race-free retry. This currently uses
        /// normal overflow only; it is not a production enqueue interface.
        pub fn admitSharedPair(self: *Self, nodes: *[2]Node, token: usize, work_epoch: usize, task: *TaskState, task_epoch: usize, warm: bool) PairAdmit {
            const first: u1 = @intCast(task_epoch & 1);
            for (0..2) |attempt| {
                const slot: u1 = first ^ @as(u1, @intCast(attempt));
                switch (self.admitShared(&nodes[slot], token, work_epoch, task, task_epoch, warm)) {
                    .accepted => |gen| return .{ .accepted = .{ .slot = slot, .generation = gen } },
                    .busy => {},
                    .exhausted => return .exhausted,
                    .invalid => return .invalid,
                }
            }
            return .slots_unavailable;
        }
        /// Requested FIFO admission for a shared task. Caller must serialize
        /// task admission and keep its owner alive until all links retire.
        /// The ring owns one link; on saturation the same link goes to normal
        /// overflow. Rejection retains the token and task reservation.
        pub fn admitSharedPairToRing(self: *Self, nodes: *[2]Node, token: usize, work_epoch: usize, task: *TaskState, task_epoch: usize, ring: anytype) PairQueueAdmit {
            const first: u1 = @intCast(task_epoch & 1);
            for (0..2) |attempt| {
                const slot: u1 = first ^ @as(u1, @intCast(attempt));
                const node = &nodes[slot];
                switch (self.prepareTask(node, token, work_epoch, false, task, task_epoch)) {
                    .accepted => |gen| {
                        const entry: Entry = .{ .token = @intFromPtr(node), .epoch = gen, .managed = true };
                        if (ring.pushEntry(entry)) return .{ .accepted = .{ .slot = slot, .generation = gen, .ring = true } };
                        if (!self.normal.push(&node.normal, .{ .token = @intFromPtr(node), .epoch = gen })) unreachable;
                        return .{ .accepted = .{ .slot = slot, .generation = gen, .ring = false } };
                    },
                    .busy => {},
                    .exhausted => return .exhausted,
                    .invalid => return .invalid,
                }
            }
            return .slots_unavailable;
        }
        pub fn admitToRing(self: *Self, node: *Node, token: usize, work_epoch: usize, ring: anytype) QueueAdmit {
            const result = self.prepare(node, token, work_epoch, false);
            const gen = switch (result) {
                .accepted => |value| value,
                .busy => return .busy,
                .exhausted => return .exhausted,
                .invalid => return .invalid,
            };
            if (ring.pushEntry(.{ .token = @intFromPtr(node), .epoch = gen, .managed = true })) return .{ .ring = gen };
            if (!self.normal.push(&node.normal, .{ .token = @intFromPtr(node), .epoch = gen })) unreachable;
            return .{ .overflow = gen };
        }
        pub fn admitWarm(self: *Self, node: *Node, token: usize, work_epoch: usize, ring: anytype) QueueAdmit {
            const gen = switch (self.prepare(node, token, work_epoch, true)) {
                .accepted => |value| value,
                .busy => return .busy,
                .exhausted => return .exhausted,
                .invalid => return .invalid,
            };
            if (ring.pushEntry(.{ .token = @intFromPtr(node), .epoch = gen, .managed = true })) return .{ .ring = gen };
            // Generation is not exposed before admission returns, so no
            // promoter can have acquired this freshly reserved generation.
            if (!node.task.cancelWarmQueued(@intCast(gen))) unreachable;
            node.state.store(gen << gen_shift, .seq_cst);
            return .warm_full;
        }
        /// Caller must retain its own reference to node during this operation.
        pub fn bump(self: *Self, node: *Node, gen: u64) Bump {
            var old = node.state.load(.seq_cst);
            while (true) {
                if (gen > max_gen or old >> gen_shift != gen or old & linked == 0 or old & claimed != 0) return .unavailable;
                if (old & bumped != 0) return .already_bumped;
                // Reserve before publishing, so the normal branch cannot
                // release the token while this publisher is paused.
                const next = (old + link_unit) | bumped;
                if (node.state.cmpxchgStrong(old, next, .seq_cst, .seq_cst)) |actual| {
                    old = actual;
                } else break;
            }
            if (!self.bumps.push(&node.bump, .{ .token = @intFromPtr(node), .epoch = gen })) unreachable;
            return .accepted;
        }
        /// Consume at most one link. The winning callback runs with its link
        /// still owned; no callback may unwind through a foreign ABI.
        pub fn runBump(self: *Self, slot: usize, context: *anyopaque, process: Process, finalize: Finalize) bool {
            const link = self.bumps.pop(slot) orelse return false;
            self.runLink(&self.bumps, link, context, process, finalize);
            return true;
        }
        pub fn runNormal(self: *Self, slot: usize, context: *anyopaque, process: Process, finalize: Finalize) bool {
            const link = self.normal.pop(slot) orelse return false;
            self.runLink(&self.normal, link, context, process, finalize);
            return true;
        }
        pub fn runOne(self: *Self, slot: usize, context: *anyopaque, process: Process, finalize: Finalize) bool {
            return self.runBump(slot, context, process, finalize) or self.runNormal(slot, context, process, finalize);
        }
        fn runClaim(node: *Node, context: *anyopaque, process: Process, finalize: Finalize) void {
            var state = node.state.load(.seq_cst);
            while (state & claimed == 0) {
                if (node.state.cmpxchgStrong(state, state | claimed, .seq_cst, .seq_cst)) |actual| {
                    state = actual;
                } else {
                    const gen = node.task_epoch;
                    const lifecycle = node.taskRef();
                    var requested: bool = undefined;
                    while (true) {
                        const task = lifecycle.state.load(.acquire);
                        if (TaskState.epochOf(task) != gen) unreachable;
                        requested = switch (TaskState.tagOf(task)) {
                            .requested => true,
                            .warm_queued => false,
                            else => unreachable,
                        };
                        if (lifecycle.claim(gen, requested)) break;
                    }
                    const result = process(context, node.token, node.work_epoch, @intCast(gen), requested);
                    const disposition = lifecycle.beginCommit(gen, result == .discardable, result != .failed);
                    if (disposition == .stale) unreachable;
                    finalize(context, node.token, @intCast(gen), disposition == .retain);
                    if (disposition == .retain and !lifecycle.endCommit(gen, result != .failed)) unreachable;
                    break;
                }
            }
        }
        fn releaseLink(node: *Node, context: *anyopaque, release: Release) void {
            const token = node.token;
            const old = node.state.fetchSub(link_unit, .seq_cst);
            std.debug.assert(old & link_mask != 0);
            if (old & link_mask == link_unit) release(context, token);
        }
        fn runLink(_: *Self, stack: *Stack, link: *Stack.Node, context: *anyopaque, process: Process, finalize: Finalize) void {
            const node: *Node = @ptrFromInt(link.entry.token);
            runClaim(node, context, process, finalize);
            if (!stack.retire(link)) unreachable;
        }
        pub fn runRing(_: *Self, node: *Node, process_context: *anyopaque, process: Process, finalize: Finalize, release_context: *anyopaque, release: Release) void {
            runClaim(node, process_context, process, finalize);
            // The ring slot owns the link until callback completion. Unlike a
            // Treiber node it has no outstanding hazard readers after pop.
            releaseLink(node, release_context, release);
        }
        const Collector = struct {
            context: *anyopaque,
            release: Release,
            fn complete(ptr: *anyopaque, _: *Stack.Node, entry: Entry) void {
                const c: *@This() = @ptrCast(@alignCast(ptr));
                const node: *Node = @ptrFromInt(entry.token);
                releaseLink(node, c.context, c.release);
            }
        };
        pub fn collect(self: *Self, context: *anyopaque, release: Release) void {
            var c = Collector{ .context = context, .release = release };
            _ = self.bumps.collect(&c, Collector.complete);
            _ = self.normal.collect(&c, Collector.complete);
        }
    };
}

test "dual overflow prioritizes bumps and waits for both hazard scans" {
    const Q = DualOverflow(2);
    const T = struct {
        processed: [4]usize = .{0, 0, 0, 0},
        n: usize = 0,
        releases: [4]usize = .{0, 0, 0, 0},
        fn process(ptr: *anyopaque, token: usize, _: usize, _: u64, _: bool) Q.CompileResult {
            const t: *@This() = @ptrCast(@alignCast(ptr));
            t.processed[t.n] = token;
            t.n += 1;
            return .retained;
        }
        fn finalize(_: *anyopaque, _: usize, _: u64, _: bool) void {}
        fn release(ptr: *anyopaque, token: usize) void {
            const t: *@This() = @ptrCast(@alignCast(ptr));
            t.releases[token] += 1;
        }
    };
    var q: Q = .{};
    var nodes = [_]Q.Node{.{}} ** 3;
    var t: T = .{};
    const one = q.admit(&nodes[0], 1, 0).accepted;
    const two = q.admit(&nodes[1], 2, 0).accepted;
    _ = q.admit(&nodes[2], 3, 0).accepted;
    try std.testing.expectEqual(Q.Bump.accepted, q.bump(&nodes[1], two));
    try std.testing.expectEqual(Q.Bump.already_bumped, q.bump(&nodes[1], two));
    try std.testing.expect(q.runOne(1, &t, T.process, T.finalize));
    try std.testing.expectEqual(@as(usize, 2), t.processed[0]);
    // Another consumer is still observing the bump link after it was popped.
    q.bumps.hazards[0].store(&nodes[1].bump, .seq_cst);
    while (q.runOne(1, &t, T.process, T.finalize)) {}
    q.collect(&t, T.release);
    try std.testing.expectEqual(@as(usize, 0), t.releases[2]);
    try std.testing.expectEqual(@as(usize, 1), t.releases[1]);
    try std.testing.expectEqual(@as(usize, 1), t.releases[3]);
    q.bumps.hazards[0].store(null, .seq_cst);
    q.collect(&t, T.release);
    try std.testing.expectEqual(@as(usize, 1), t.releases[2]);
    try std.testing.expectEqual(@as(usize, 3), t.n);
    const next = q.admit(&nodes[0], 1, 0).accepted;
    try std.testing.expect(next > one);
    try std.testing.expectEqual(Q.Bump.unavailable, q.bump(&nodes[0], one));
    try std.testing.expect(q.runOne(1, &t, T.process, T.finalize));
    q.collect(&t, T.release);
    try std.testing.expectEqual(@as(usize, 2), t.releases[1]);
}

test "dual overflow generation exhausts instead of wrapping" {
    const Q = DualOverflow(1);
    var q: Q = .{};
    var node: Q.Node = .{};
    _ = q.admit(&node, 1, 0).accepted;
    q.generations.store(std.math.maxInt(u48) - 1, .seq_cst);
    for (0..100) |_| try std.testing.expect(q.admit(&node, 2, 0) == .busy);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u48) - 1), q.generations.load(.seq_cst));
    var other: Q.Node = .{};
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u48)), q.admit(&other, 2, 0).accepted);
    var rejected: Q.Node = .{};
    const before = rejected.state.load(.seq_cst);
    try std.testing.expect(q.admit(&rejected, 3, 0) == .exhausted);
    try std.testing.expectEqual(before, rejected.state.load(.seq_cst));
}

test "worker pool handles requested overflow and drains retirement on stop" {
    const P = WorkerPool(1, 2, 2);
    const C = struct {
        started: std.atomic.Value(bool) = .init(false),
        proceed: std.atomic.Value(bool) = .init(false),
        count: std.atomic.Value(usize) = .init(0),
        releases: std.atomic.Value(usize) = .init(0),
        order: [4]usize = .{ 0, 0, 0, 0 },
        fn process(ctx: *anyopaque, work: P.Work) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(work.borrowed == (work.token == 4));
            if (work.token == 1) {
                c.started.store(true, .release);
                while (!c.proceed.load(.acquire)) std.atomic.spinLoopHint();
            }
            const i = c.count.fetchAdd(1, .seq_cst);
            c.order[i] = work.token;
        }
        fn processManaged(ctx: *anyopaque, work: P.Work) P.CompileResult {
            process(ctx, work);
            return .retained;
        }
        fn finalize(_: *anyopaque, _: usize, _: u64, _: bool) void {}
        fn release(ctx: *anyopaque, token: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(token == 4);
            _ = c.releases.fetchAdd(1, .seq_cst);
        }
    };
    var context: C = .{};
    var pool: P = undefined;
    pool.init(&context, C.process);
    pool.overflow_release = C.release;
    pool.managed_process = C.processManaged;
    pool.managed_finalize = C.finalize;
    try pool.start();
    var nodes = [_]P.Overflow.Node{.{}} ** 4;
    try std.testing.expect(pool.submit(1, 10, .requested) == .accepted);
    while (!context.started.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expect(pool.submit(2, 20, .requested) == .accepted);
    try std.testing.expect(pool.submit(3, 30, .requested) == .accepted);
    const gen = pool.submitRequestedNode(&nodes[3], 4, 40).overflow;
    try std.testing.expectEqual(P.Overflow.Bump.accepted, pool.bumpOverflow(&nodes[3], gen));
    context.proceed.store(true, .release);
    pool.stop();
    try std.testing.expectEqual(@as(usize, 4), context.count.load(.seq_cst));
    try std.testing.expectEqualSlices(usize, &.{ 1, 4, 2, 3 }, &context.order);
    try std.testing.expectEqual(@as(usize, 1), context.releases.load(.seq_cst));
}

test "C ABI overflow separates borrowed process from ownership release" {
    const C = struct {
        entered: std.atomic.Value(bool) = .init(false),
        proceed: std.atomic.Value(bool) = .init(false),
        borrowed: std.atomic.Value(usize) = .init(0),
        released: std.atomic.Value(usize) = .init(0),
        processed: std.atomic.Value(usize) = .init(0),
        discard_warm: bool = false,
        kept: std.atomic.Value(usize) = .init(0),
        discarded: std.atomic.Value(usize) = .init(0),
        fn process(user: ?*anyopaque, token: usize, _: usize, _: u64, requested: u8, borrowed: u8) callconv(.C) u8 {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            if (token == 1) {
                c.entered.store(true, .release);
                while (!c.proceed.load(.acquire)) std.atomic.spinLoopHint();
            }
            if (borrowed != 0) _ = c.borrowed.fetchAdd(1, .seq_cst);
            _ = c.processed.fetchAdd(1, .seq_cst);
            return if (c.discard_warm and requested == 0) 2 else 1;
        }
        fn finalize(user: ?*anyopaque, _: usize, _: u64, keep: u8) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            if (keep == 0) { _ = c.discarded.fetchAdd(1, .seq_cst); }
            else { _ = c.kept.fetchAdd(1, .seq_cst); }
        }
        fn release(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.released.fetchAdd(1, .seq_cst);
        }
    };
    var context: C = .{};
    const pool = larp_pso_pool_create_v3(&context, C.process, C.finalize, C.release, 1).?;
    var node: NativePool.Overflow.Node = undefined;
    larp_pso_node_init(&node);
    var gen: u64 = 0;
    try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_submit(pool, 1, 0, 1));
    while (!context.entered.load(.acquire)) std.atomic.spinLoopHint();
    for (0..4096) |i| try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_submit(pool, i + 2, 0, 1));
    try std.testing.expectEqual(@as(u8, 2), larp_pso_pool_submit_node(pool, &node, 4098, 0, &gen));
    try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_bump_node(pool, &node, gen));
    context.proceed.store(true, .release);
    larp_pso_pool_destroy(pool);
    try std.testing.expectEqual(@as(usize, 4098), context.processed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), context.borrowed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), context.released.load(.seq_cst));

    // In-flight warmup promotion uses the same embedded node and token.
    var warm_context: C = .{ .discard_warm = true };
    const warm_pool = larp_pso_pool_create_v3(&warm_context, C.process, C.finalize, C.release, 1).?;
    larp_pso_node_init(&node);
    var warm_gen: u64 = 0;
    try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_submit_warm_node(warm_pool, &node, 1, 0, &warm_gen));
    while (!warm_context.entered.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expectEqual(@as(u8, 2), larp_pso_pool_request_warm_node(warm_pool, &node, warm_gen));
    warm_context.proceed.store(true, .release);
    try std.testing.expectEqual(@as(u8, 1), larp_pso_node_wait(&node, warm_gen, 5 * std.time.ns_per_s));
    larp_pso_pool_destroy(warm_pool);
    try std.testing.expectEqual(@as(usize, 1), warm_context.processed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), warm_context.released.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), warm_context.kept.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), warm_context.discarded.load(.seq_cst));

    // No request wins the CAS, so the staged warm result is discarded.
    var unused_context: C = .{ .discard_warm = true };
    const unused_pool = larp_pso_pool_create_v3(&unused_context, C.process, C.finalize, C.release, 1).?;
    larp_pso_node_init(&node);
    var unused_gen: u64 = 0;
    try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_submit_warm_node(unused_pool, &node, 1, 0, &unused_gen));
    while (!unused_context.entered.load(.acquire)) std.atomic.spinLoopHint();
    unused_context.proceed.store(true, .release);
    try std.testing.expectEqual(@as(u8, 3), larp_pso_node_wait(&node, unused_gen, 5 * std.time.ns_per_s));
    larp_pso_pool_destroy(unused_pool);
    try std.testing.expectEqual(@as(usize, 1), unused_context.discarded.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), unused_context.released.load(.seq_cst));
}

test "intrusive bump of ring entry precedes FIFO and reclaims once" {
    const P = WorkerPool(1, 4, 2);
    const C = struct {
        started: std.atomic.Value(bool) = .init(false),
        go: std.atomic.Value(bool) = .init(false),
        order: [4]usize = .{ 0, 0, 0, 0 },
        n: usize = 0,
        released: [5]usize = .{ 0, 0, 0, 0, 0 },
        fn process(ptr: *anyopaque, w: P.Work) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            if (w.token == 1) {
                c.started.store(true, .release);
                while (!c.go.load(.acquire)) std.atomic.spinLoopHint();
            } else std.debug.assert(w.borrowed);
            c.order[c.n] = w.token;
            c.n += 1;
        }
        fn processManaged(ptr: *anyopaque, work: P.Work) P.CompileResult {
            process(ptr, work);
            return .retained;
        }
        fn finalize(_: *anyopaque, _: usize, _: u64, _: bool) void {}
        fn release(ptr: *anyopaque, token: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.released[token] += 1;
        }
    };
    var c: C = .{};
    var p: P = undefined;
    p.init(&c, C.process);
    p.overflow_release = C.release;
    p.managed_process = C.processManaged;
    p.managed_finalize = C.finalize;
    try p.start();
    var nodes = [_]P.Overflow.Node{.{}} ** 3;
    try std.testing.expect(p.submit(1, 0, .requested) == .accepted);
    while (!c.started.load(.acquire)) std.atomic.spinLoopHint();
    _ = p.submitRequestedNode(&nodes[0], 2, 0).ring;
    const gen = p.submitRequestedNode(&nodes[1], 3, 0).ring;
    _ = p.submitRequestedNode(&nodes[2], 4, 0).ring;
    try std.testing.expectEqual(P.Overflow.Bump.accepted, p.bumpOverflow(&nodes[1], gen));
    try std.testing.expectEqual(P.Overflow.Bump.already_bumped, p.bumpOverflow(&nodes[1], gen));
    c.go.store(true, .release);
    p.stop();
    try std.testing.expectEqualSlices(usize, &.{ 1, 3, 2, 4 }, &c.order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 1, 1, 1 }, &c.released);
}

test "task wait wakes for published completion and cancellation" {
    const T = struct {
        task: TaskState = .{},
        result: TaskState.WaitResult = .timed_out,
        epoch: usize = 0,
        fn wait(self: *@This()) void {
            self.result = self.task.waitTerminal(self.epoch, 5 * std.time.ns_per_s);
        }
    };
    var t: T = .{};
    t.epoch = t.task.warm().?;
    try std.testing.expect(t.task.claim(t.epoch, false));
    const thread = try std.Thread.spawn(.{}, T.wait, .{&t});
    try std.testing.expectEqual(TaskState.RequestKind.compiling, t.task.request().kind);
    try std.testing.expectEqual(TaskState.Completion.retain, t.task.finish(t.epoch, true, true));
    thread.join();
    try std.testing.expectEqual(TaskState.WaitResult.ready, t.result);
    var cancelled: TaskState = .{};
    const epoch = cancelled.warm().?;
    try std.testing.expect(cancelled.cancelWarmQueued(epoch));
    try std.testing.expectEqual(TaskState.WaitResult.discarded_or_stale, cancelled.waitTerminal(epoch, std.time.ns_per_ms));
}

test "repeated bump coalesces and preserves insertion order" {
    const Q = DualOverflow(1);
    const C = struct {
        order: [3]usize = .{ 0, 0, 0 },
        count: usize = 0,
        released: [4]usize = .{ 0, 0, 0, 0 },
        fn process(ptr: *anyopaque, token: usize, _: usize, _: u64, _: bool) Q.CompileResult {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.order[c.count] = token;
            c.count += 1;
            return .retained;
        }
        fn finalize(_: *anyopaque, _: usize, _: u64, _: bool) void {}
        fn release(ptr: *anyopaque, token: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.released[token] += 1;
        }
    };
    var q: Q = .{};
    var n = [_]Q.Node{.{}} ** 3;
    var c: C = .{};
    const a = q.admit(&n[0], 1, 0).accepted;
    const b = q.admit(&n[1], 2, 0).accepted;
    const d = q.admit(&n[2], 3, 0).accepted;
    try std.testing.expectEqual(Q.Bump.accepted, q.bump(&n[0], a));
    try std.testing.expectEqual(Q.Bump.accepted, q.bump(&n[1], b));
    try std.testing.expectEqual(Q.Bump.accepted, q.bump(&n[2], d));
    try std.testing.expectEqual(Q.Bump.already_bumped, q.bump(&n[0], a));
    while (q.runOne(0, &c, C.process, C.finalize)) {}
    q.collect(&c, C.release);
    try std.testing.expectEqualSlices(usize, &.{ 3, 2, 1 }, &c.order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 1, 1 }, &c.released);
}

test "shared task can start a new generation while discarded finalizer is still running" {
    // This exercises only TaskState, not the current managed node ABI. Each
    // generation's staged result must be separately owned: the old finalizer
    // may still be running after the task becomes available for a retry.
    const Fixture = struct {
        task: TaskState = .{},
        discarded: std.atomic.Value(bool) = .init(false),
        finish_old: std.atomic.Value(bool) = .init(false),
        old_freed: std.atomic.Value(bool) = .init(false),
        published: std.atomic.Value(bool) = .init(false),
        old_epoch: usize = 0,
        fn warm(self: *@This()) void {
            const claimed = self.task.claim(self.old_epoch, false);
            std.debug.assert(claimed);
            const decision = self.task.beginCommit(self.old_epoch, true, true);
            std.debug.assert(decision == .discard);
            self.discarded.store(true, .release);
            while (!self.finish_old.load(.acquire)) std.atomic.spinLoopHint();
            // Represents dropping the old generation's staged result. It
            // must not mutate the task state or the new generation's result.
            self.old_freed.store(true, .release);
        }
    };
    var f: Fixture = .{};
    f.old_epoch = f.task.warm().?;
    const worker = try std.Thread.spawn(.{}, Fixture.warm, .{&f});
    defer worker.join();
    defer f.finish_old.store(true, .release);
    while (!f.discarded.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expectEqual(TaskState.WaitResult.discarded_or_stale, f.task.waitTerminal(f.old_epoch, std.time.ns_per_ms));
    const next = f.task.request();
    try std.testing.expectEqual(TaskState.RequestKind.enqueue, next.kind);
    try std.testing.expect(next.epoch > f.old_epoch);
    try std.testing.expect(f.task.claim(next.epoch, true));
    try std.testing.expectEqual(TaskState.Completion.retain, f.task.beginCommit(next.epoch, false, true));
    try std.testing.expectEqual(TaskState.WaitResult.timed_out, f.task.waitTerminal(next.epoch, std.time.ns_per_ms));
    f.published.store(true, .release);
    try std.testing.expect(f.task.endCommit(next.epoch, true));
    try std.testing.expectEqual(TaskState.WaitResult.ready, f.task.waitTerminal(next.epoch, std.time.ns_per_ms));
    try std.testing.expect(f.published.load(.acquire));
    try std.testing.expect(!f.old_freed.load(.acquire));
}

test "generation-aware callbacks distinguish concurrent work for one token" {
    const Context = struct {
        old_gen: std.atomic.Value(u64) = .init(0),
        new_gen: std.atomic.Value(u64) = .init(0),
        old_finalizing: std.atomic.Value(bool) = .init(false),
        unblock_old: std.atomic.Value(bool) = .init(false),
        finalized_new: std.atomic.Value(u64) = .init(0),
        released: std.atomic.Value(u32) = .init(0),
        fn compile(user: ?*anyopaque, token: usize, _: usize, generation: u64, requested: u8, borrowed: u8) callconv(.C) u8 {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            std.debug.assert(token == 17 and borrowed == 1 and generation != 0);
            if (requested == 0) {
                c.old_gen.store(generation, .release);
                return 2;
            }
            c.new_gen.store(generation, .release);
            return 1;
        }
        fn finalize(user: ?*anyopaque, token: usize, generation: u64, keep: u8) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            std.debug.assert(token == 17);
            if (keep == 0) {
                std.debug.assert(c.old_gen.load(.acquire) == generation);
                c.old_finalizing.store(true, .release);
                while (!c.unblock_old.load(.acquire)) std.atomic.spinLoopHint();
            } else c.finalized_new.store(generation, .release);
        }
        fn release(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.released.fetchAdd(1, .seq_cst);
        }
    };
    var c: Context = .{};
    const pool = larp_pso_pool_create_v3(&c, Context.compile, Context.finalize, Context.release, 2).?;
    defer larp_pso_pool_destroy(pool);
    defer c.unblock_old.store(true, .release);
    var old_node: NativePool.Overflow.Node = .{};
    var new_node: NativePool.Overflow.Node = .{};
    var old_gen: u64 = 0;
    var new_gen: u64 = 0;
    try std.testing.expectEqual(@as(u8, 1), larp_pso_pool_submit_warm_node(pool, &old_node, 17, 10, &old_gen));
    while (!c.old_finalizing.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expectEqual(@as(u8, 3), larp_pso_node_wait(&old_node, old_gen, std.time.ns_per_s));
    const status = larp_pso_pool_submit_node(pool, &new_node, 17, 11, &new_gen);
    try std.testing.expect(status == 1 or status == 2);
    try std.testing.expectEqual(@as(u8, 1), larp_pso_node_wait(&new_node, new_gen, std.time.ns_per_s * 5));
    try std.testing.expect(old_gen != new_gen);
    try std.testing.expectEqual(old_gen, c.old_gen.load(.acquire));
    try std.testing.expectEqual(new_gen, c.new_gen.load(.acquire));
    try std.testing.expectEqual(new_gen, c.finalized_new.load(.acquire));
}

test "separate dispatch links share task across discard and hazard retirement" {
    const Q = DualOverflow(3);
    const Context = struct {
        old_finalizing: std.atomic.Value(bool) = .init(false),
        unblock_old: std.atomic.Value(bool) = .init(false),
        new_published: std.atomic.Value(bool) = .init(false),
        releases: std.atomic.Value(u32) = .init(0),
        fn process(_: *anyopaque, _: usize, _: usize, _: u64, requested: bool) Q.CompileResult {
            return if (requested) .retained else .discardable;
        }
        fn finalize(ptr: *anyopaque, _: usize, _: u64, keep: bool) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            if (keep) {
                c.new_published.store(true, .release);
            } else {
                c.old_finalizing.store(true, .release);
                while (!c.unblock_old.load(.acquire)) std.atomic.spinLoopHint();
            }
        }
        fn release(ptr: *anyopaque, _: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            _ = c.releases.fetchAdd(1, .seq_cst);
        }
        fn runOld(q: *Q, c: *@This()) void {
            const processed = q.runNormal(1, c, process, finalize);
            std.debug.assert(processed);
        }
    };
    var q: Q = .{};
    var ring: Ring(2) = undefined;
    ring.init();
    var task: TaskState = .{};
    var nodes = [_]Q.Node{.{}} ** 2;
    var c: Context = .{};
    const old_epoch = task.warm().?;
    const old_slot = q.admitSharedPair(&nodes, 1, 0, &task, old_epoch, true).accepted.slot;
    // Simulate another consumer still observing the old intrusive link.
    q.normal.hazards[0].store(&nodes[old_slot].normal, .seq_cst);
    const worker = try std.Thread.spawn(.{}, Context.runOld, .{ &q, &c });
    var joined = false;
    defer if (!joined) {
        c.unblock_old.store(true, .release);
        worker.join();
    };
    while (!c.old_finalizing.load(.acquire)) std.atomic.spinLoopHint();
    const request = task.request();
    try std.testing.expectEqual(TaskState.RequestKind.enqueue, request.kind);
    const admission = q.admitSharedPairToRing(&nodes, 1, 0, &task, request.epoch, &ring).accepted;
    const new_slot = admission.slot;
    try std.testing.expect(admission.ring);
    try std.testing.expect(old_slot != new_slot);
    // Probe before claiming the new work: rejection leaves ownership with the
    // caller. A real caller coalesces requests rather than duplicating them.
    try std.testing.expect(q.admitSharedPair(&nodes, 1, 0, &task, request.epoch, false) == .slots_unavailable);
    const ring_entry = ring.popEntry().?;
    const from_ring: *Q.Node = @ptrFromInt(ring_entry.token);
    try std.testing.expect(from_ring == &nodes[new_slot]);
    q.runRing(from_ring, &c, Context.process, Context.finalize, &c, Context.release);
    try std.testing.expectEqual(TaskState.WaitResult.ready, task.waitTerminal(request.epoch, std.time.ns_per_s));
    try std.testing.expect(c.new_published.load(.acquire));
    c.unblock_old.store(true, .release);
    worker.join();
    joined = true;
    q.collect(&c, Context.release);
    try std.testing.expectEqual(@as(u32, 1), c.releases.load(.seq_cst));
    try std.testing.expectEqual(TaskState.WaitResult.ready, task.waitTerminal(request.epoch, std.time.ns_per_s));
    q.normal.hazards[0].store(null, .seq_cst);
    q.collect(&c, Context.release);
    try std.testing.expectEqual(@as(u32, 2), c.releases.load(.seq_cst));
}

test "shared requested admission spills when its FIFO ring is full" {
    const Q = DualOverflow(1);
    const Context = struct {
        processed: usize = 0,
        finalized: usize = 0,
        released: usize = 0,
        fn process(ptr: *anyopaque, token: usize, _: usize, _: u64, requested: bool) Q.CompileResult {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            std.debug.assert(token == 7 and requested);
            c.processed += 1;
            return .retained;
        }
        fn finalize(ptr: *anyopaque, _: usize, _: u64, keep: bool) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            std.debug.assert(keep);
            c.finalized += 1;
        }
        fn release(ptr: *anyopaque, _: usize) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.released += 1;
        }
    };
    var q: Q = .{};
    var ring: Ring(2) = undefined;
    ring.init();
    try std.testing.expect(ring.push(11));
    try std.testing.expect(ring.push(12));
    var task: TaskState = .{};
    var nodes = [_]Q.Node{.{}} ** 2;
    var c: Context = .{};
    const request = task.request();
    try std.testing.expectEqual(TaskState.RequestKind.enqueue, request.kind);
    const admitted = q.admitSharedPairToRing(&nodes, 7, 0, &task, request.epoch, &ring).accepted;
    try std.testing.expect(!admitted.ring);
    try std.testing.expectEqual(@as(?usize, 11), ring.pop());
    try std.testing.expectEqual(@as(?usize, 12), ring.pop());
    try std.testing.expect(q.runNormal(0, &c, Context.process, Context.finalize));
    try std.testing.expectEqual(TaskState.WaitResult.ready, task.waitTerminal(request.epoch, std.time.ns_per_s));
    q.collect(&c, Context.release);
    try std.testing.expectEqual(@as(usize, 1), c.processed);
    try std.testing.expectEqual(@as(usize, 1), c.finalized);
    try std.testing.expectEqual(@as(usize, 1), c.released);
}

/// Experimental serialized intrusive queues. The lock protects only link and
/// membership changes; callers execute compile/finalize after `take` returns.
/// Nodes and their token owners must stay alive through completion. This is
/// not yet wired to WorkerPool, its C ABI, or production Pending.
pub const SerializedDispatchQueue = struct {
    const Self = @This();
    pub const Priority = enum { warm, normal, bump, retry };
    const Phase = enum { free, warm, normal, bump, retry, running };
    pub const Node = struct {
        prev: ?*Node = null,
        next: ?*Node = null,
        phase: Phase = .free,
        token: usize = 0,
        generation: u64 = 0,
        order: u64 = 0,
    };
    const List = struct { head: ?*Node = null, tail: ?*Node = null };
    pub const Taken = struct { node: *Node, token: usize, generation: u64, order: u64 };
    mutex: std.Thread.Mutex = .{},
    available: std.Thread.Condition = .{},
    stopping: bool = false,
    warm: List = .{},
    normal: List = .{},
    bump: List = .{},
    retry: List = .{},
    next_order: u64 = 0,

    fn list(self: *Self, phase: Phase) *List {
        return switch (phase) {
            .warm => &self.warm, .normal => &self.normal,
            .bump => &self.bump, .retry => &self.retry,
            else => unreachable,
        };
    }
    fn append(l: *List, n: *Node) void {
        n.prev = l.tail;
        n.next = null;
        if (l.tail) |tail| tail.next = n else l.head = n;
        l.tail = n;
    }
    fn prepend(l: *List, n: *Node) void {
        n.prev = null;
        n.next = l.head;
        if (l.head) |head| head.prev = n else l.tail = n;
        l.head = n;
    }
    fn remove(l: *List, n: *Node) void {
        if (n.prev) |prev| prev.next = n.next else l.head = n.next;
        if (n.next) |next| next.prev = n.prev else l.tail = n.prev;
        n.prev = null;
        n.next = null;
    }
    /// Transfers no ownership on false. `order` cannot wrap.
    pub fn enqueue(self: *Self, n: *Node, token: usize, generation: u64, priority: Priority) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.enqueueLocked(n, token, generation, priority);
    }
    fn enqueueLocked(self: *Self, n: *Node, token: usize, generation: u64, priority: Priority) bool {
        if (token == 0 or self.stopping or n.phase != .free or self.next_order == std.math.maxInt(u64)) return false;
        self.next_order += 1;
        n.* = .{ .token = token, .generation = generation, .order = self.next_order, .phase = switch (priority) {
            .warm => .warm, .normal => .normal, .bump => .bump, .retry => .retry,
        } };
        const l = self.list(n.phase);
        if (priority == .bump) prepend(l, n) else append(l, n);
        self.available.signal();
        return true;
    }
    /// Physically moves a queued item to the bump head, including a repeated
    /// bump. The caller independently protects the node's lifetime.
    pub fn bumpNode(self: *Self, n: *Node, generation: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (n.generation != generation or (n.phase != .warm and n.phase != .normal and n.phase != .bump)) return false;
        remove(self.list(n.phase), n);
        n.phase = .bump;
        prepend(&self.bump, n);
        return true;
    }
    fn takeLocked(self: *Self) ?Taken {
        const n = self.bump.head orelse self.normal.head orelse self.retry.head orelse self.warm.head orelse return null;
        remove(self.list(n.phase), n);
        n.phase = .running;
        return .{ .node = n, .token = n.token, .generation = n.generation, .order = n.order };
    }
    pub fn take(self: *Self) ?Taken {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.takeLocked();
    }
    /// Wait and remove under the same mutex as enqueue/close. On shutdown,
    /// already accepted nodes are drained before null is returned.
    pub fn waitTake(self: *Self) ?Taken {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.takeLocked()) |item| return item;
            if (self.stopping) return null;
            self.available.wait(&self.mutex);
        }
    }
    pub fn close(self: *Self) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopping = true;
        self.available.broadcast();
    }
    /// May be called only after the callback completes; caller retains a
    /// separate lifetime reference through this call and any subsequent use.
    pub fn complete(self: *Self, n: *Node, generation: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (n.phase != .running or n.generation != generation) return false;
        n.phase = .free;
        return true;
    }
};

test "serialized dispatch FIFO and physical repeated bump" {
    const Q = SerializedDispatchQueue;
    var q: Q = .{};
    var nodes = [_]Q.Node{.{}} ** 5;
    for (&nodes, 0..) |*n, i| try std.testing.expect(q.enqueue(n, i + 1, 1, .normal));
    try std.testing.expect(q.bumpNode(&nodes[1], 1));
    try std.testing.expect(q.bumpNode(&nodes[3], 1));
    try std.testing.expect(q.bumpNode(&nodes[1], 1));
    for ([_]usize{ 2, 4, 1, 3, 5 }) |expected| {
        const item = q.take().?;
        try std.testing.expectEqual(expected, item.token);
        try std.testing.expect(q.complete(item.node, item.generation));
    }
    try std.testing.expect(q.take() == null);
}

test "serialized dispatch FIFO under concurrent producers and consumers" {
    const Q = SerializedDispatchQueue;
    const count = 1024;
    const writers = 4;
    const readers = 4;
    const Test = struct {
        q: Q = .{},
        nodes: [count]Q.Node = [_]Q.Node{.{}} ** count,
        by_dequeue: [count]std.atomic.Value(u64) = [_]std.atomic.Value(u64){.init(0)} ** count,
        dequeue: std.atomic.Value(usize) = .init(0),
        fn write(self: *@This(), writer: usize) void {
            for (writer * (count / writers)..(writer + 1) * (count / writers)) |i| {
                const ok = self.q.enqueue(&self.nodes[i], i + 1, 1, .normal);
                std.debug.assert(ok);
            }
        }
        fn read(self: *@This()) void {
            while (self.dequeue.load(.acquire) < count) {
                // Record under the queue lock so the observation order is the
                // dequeue linearization order, not thread scheduling order.
                self.q.mutex.lock();
                if (self.q.takeLocked()) |item| {
                    const index = self.dequeue.fetchAdd(1, .seq_cst);
                    self.by_dequeue[index].store(item.order, .release);
                    self.q.mutex.unlock();
                    const ok = self.q.complete(item.node, item.generation);
                    std.debug.assert(ok);
                } else {
                    self.q.mutex.unlock();
                    std.atomic.spinLoopHint();
                }
            }
        }
    };
    const t = try std.testing.allocator.create(Test);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    var consumer: [readers]std.Thread = undefined;
    var producer: [writers]std.Thread = undefined;
    for (&consumer) |*thread| thread.* = try std.Thread.spawn(.{}, Test.read, .{t});
    for (&producer, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Test.write, .{ t, i });
    for (producer) |thread| thread.join();
    for (consumer) |thread| thread.join();
    for (&t.by_dequeue, 0..) |*order, i| try std.testing.expectEqual(@as(u64, @intCast(i + 1)), order.load(.acquire));
}

/// Experimental serialized worker pool. Managed result publication, shared
/// task state and retry semantics remain the caller's responsibility.
/// A successful submit transfers one token; the worker borrows it for compile
/// and calls release exactly once after compile and slot completion. Callbacks
/// may not unwind. External submitters must quiesce before destroy.
const SerializedPool = struct {
    const Compile = *const fn (?*anyopaque, usize, u64) callconv(.C) void;
    const Release = *const fn (?*anyopaque, usize) callconv(.C) void;
    queue: SerializedDispatchQueue = .{},
    user: ?*anyopaque,
    compile: Compile,
    release: Release,
    threads: [32]std.Thread = undefined,
    started: usize = 0,
    fn run(self: *SerializedPool) void {
        while (self.queue.waitTake()) |item| {
            self.compile(self.user, item.token, item.generation);
            // Capture token before clearing the slot: after release the
            // callback may free its containing object. Never touch it again.
            const completed = self.queue.complete(item.node, item.generation);
            if (!completed) unreachable;
            self.release(self.user, item.token);
        }
    }
    fn stop(self: *SerializedPool) void {
        self.queue.close();
        for (self.threads[0..self.started]) |thread| thread.join();
        self.started = 0;
    }
};

export fn larp_pso_serialized_create(user: ?*anyopaque, compile: SerializedPool.Compile, release: SerializedPool.Release, workers: usize) callconv(.C) ?*SerializedPool {
    if (workers == 0 or workers > 32) return null;
    const pool = std.heap.page_allocator.create(SerializedPool) catch return null;
    pool.* = .{ .user = user, .compile = compile, .release = release };
    while (pool.started < workers) {
        const thread = std.Thread.spawn(.{}, SerializedPool.run, .{pool}) catch {
            pool.stop();
            std.heap.page_allocator.destroy(pool);
            return null;
        };
        pool.threads[pool.started] = thread;
        pool.started += 1;
    }
    return pool;
}
export fn larp_pso_serialized_node_size() callconv(.C) usize { return @sizeOf(SerializedDispatchQueue.Node); }
export fn larp_pso_serialized_node_align() callconv(.C) usize { return @alignOf(SerializedDispatchQueue.Node); }
export fn larp_pso_serialized_node_init(node: *SerializedDispatchQueue.Node) callconv(.C) void { node.* = .{}; }
/// priority: 0 warm, 1 normal, 2 bump, 3 retry. Accepted=1; on 0 the
/// caller retains its token. The node must be stable and independently alive.
export fn larp_pso_serialized_submit(pool: *SerializedPool, node: *SerializedDispatchQueue.Node, token: usize, generation: u64, priority: u8) callconv(.C) u8 {
    const p: SerializedDispatchQueue.Priority = switch (priority) {
        0 => .warm, 1 => .normal, 2 => .bump, 3 => .retry,
        else => return 0,
    };
    return @intFromBool(pool.queue.enqueue(node, token, generation, p));
}
export fn larp_pso_serialized_bump(pool: *SerializedPool, node: *SerializedDispatchQueue.Node, generation: u64) callconv(.C) u8 {
    return @intFromBool(pool.queue.bumpNode(node, generation));
}
export fn larp_pso_serialized_destroy(pool: *SerializedPool) callconv(.C) void {
    pool.stop();
    std.heap.page_allocator.destroy(pool);
}

test "serialized pool wakes, bumps, compiles outside mutex and drains on shutdown" {
    const C = struct {
        entered: std.atomic.Value(bool) = .init(false),
        proceed: std.atomic.Value(bool) = .init(false),
        count: std.atomic.Value(u32) = .init(0),
        releases: std.atomic.Value(u32) = .init(0),
        order: [4]usize = .{0} ** 4,
        fn compile(user: ?*anyopaque, token: usize, _: u64) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            if (token == 1) {
                c.entered.store(true, .release);
                while (!c.proceed.load(.acquire)) std.atomic.spinLoopHint();
            }
            const index = c.count.fetchAdd(1, .seq_cst);
            c.order[index] = token;
        }
        fn release(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.releases.fetchAdd(1, .seq_cst);
        }
    };
    var c: C = .{};
    var nodes = [_]SerializedDispatchQueue.Node{.{}} ** 4;
    const pool = larp_pso_serialized_create(&c, C.compile, C.release, 1).?;
    var destroyed = false;
    defer if (!destroyed) {
        c.proceed.store(true, .release);
        larp_pso_serialized_destroy(pool);
    };
    try std.testing.expectEqual(@as(u8, 1), larp_pso_serialized_submit(pool, &nodes[0], 1, 1, 1));
    while (!c.entered.load(.acquire)) std.atomic.spinLoopHint();
    // These calls complete while the sole worker is inside compile, proving
    // the queue mutex is not held by that callback.
    for (1..4) |i| try std.testing.expectEqual(@as(u8, 1), larp_pso_serialized_submit(pool, &nodes[i], i + 1, 1, 1));
    try std.testing.expectEqual(@as(u8, 1), larp_pso_serialized_bump(pool, &nodes[3], 1));
    c.proceed.store(true, .release);
    larp_pso_serialized_destroy(pool);
    destroyed = true;
    try std.testing.expectEqual(@as(u32, 4), c.count.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 4), c.releases.load(.seq_cst));
    try std.testing.expectEqualSlices(usize, &.{1, 4, 2, 3}, &c.order);
}

/// Experimental managed lifecycle for one stable owner. All fields (including
/// result and embedded node) are protected by its pool's queue mutex. Each
/// accepted generation retains one independent owner token through callback.
const SerializedTask = struct {
    const State = enum { empty, warm_queued, requested_queued, warm_compiling, requested_compiling, ready, failed, discarded };
    node: SerializedDispatchQueue.Node = .{},
    state: State = .empty,
    generation: u64 = 0,
    result: usize = 0,
};
const SerializedManagedPool = struct {
    // compile returns: 0 failure, 1 retained, 2 discardable, 3 warm blob
    // shortcut (no result). The out result is owned by this generation.
    const Compile = *const fn (?*anyopaque, usize, u64, u8, *usize) callconv(.C) u8;
    const Dispose = *const fn (?*anyopaque, usize) callconv(.C) void;
    const Release = *const fn (?*anyopaque, usize) callconv(.C) void;
    // Called under the queue mutex; must be non-blocking, must not re-enter
    // this pool and must not unwind. Return 1 only after taking ownership of
    // a successful result or publishing the failed result.
    const Publish = *const fn (?*anyopaque, usize, u64, usize, u8) callconv(.C) u8;
    queue: SerializedDispatchQueue = .{},
    changed: std.Thread.Condition = .{},
    user: ?*anyopaque,
    compile: Compile,
    dispose: Dispose,
    release: Release,
    publish: ?Publish = null,
    threads: [32]std.Thread = undefined,
    started: usize = 0,

    fn submitWarm(self: *SerializedManagedPool, task: *SerializedTask, token: usize) bool {
        const q = &self.queue;
        q.mutex.lock();
        defer q.mutex.unlock();
        if (task.state != .empty or task.generation == std.math.maxInt(u64)) return false;
        const next = task.generation + 1;
        if (!q.enqueueLocked(&task.node, token, next, .warm)) return false;
        task.generation = next;
        task.state = .warm_queued;
        return true;
    }
    // 1 = accepted ownership, 2 = promoted/already running (caller keeps
    // token), 3 = ready, 4 = failed, 0 = stopped/exhausted/invalid.
    fn request(self: *SerializedManagedPool, task: *SerializedTask, token: usize) u8 {
        const q = &self.queue;
        q.mutex.lock();
        defer q.mutex.unlock();
        if (q.stopping or token == 0) return 0;
        switch (task.state) {
            .empty, .discarded => {
                if (task.generation == std.math.maxInt(u64)) return 0;
                const next = task.generation + 1;
                if (!q.enqueueLocked(&task.node, token, next, .normal)) return 0;
                task.generation = next;
                task.state = .requested_queued;
                return 1;
            },
            .warm_queued => {
                SerializedDispatchQueue.remove(&q.warm, &task.node);
                task.node.phase = .bump;
                SerializedDispatchQueue.prepend(&q.bump, &task.node);
                task.state = .requested_queued;
                q.available.signal();
                return 2;
            },
            .warm_compiling => { task.state = .requested_compiling; return 2; },
            .requested_queued, .requested_compiling => return 2,
            .ready => return 3,
            .failed => return 4,
        }
    }
    const Wait = struct { state: SerializedTask.State, result: usize };
    fn wait(self: *SerializedManagedPool, task: *SerializedTask, timeout_ns: u64) ?Wait {
        var timer = std.time.Timer.start() catch return null;
        const q = &self.queue;
        q.mutex.lock();
        defer q.mutex.unlock();
        while (true) {
            switch (task.state) {
                .ready, .failed, .discarded => return .{ .state = task.state, .result = task.result },
                else => {},
            }
            const elapsed = timer.read();
            if (elapsed >= timeout_ns) return null;
            self.changed.timedWait(&q.mutex, timeout_ns - elapsed) catch return null;
        }
    }
    fn run(self: *SerializedManagedPool) void {
        const q = &self.queue;
        while (true) {
            q.mutex.lock();
            var item: SerializedDispatchQueue.Taken = undefined;
            while (true) {
                if (q.takeLocked()) |taken| { item = taken; break; }
                if (q.stopping) { q.mutex.unlock(); return; }
                q.available.wait(&q.mutex);
            }
            const task: *SerializedTask = @fieldParentPtr("node", item.node);
            const requested = task.state == .requested_queued;
            if (task.state != .warm_queued and !requested) unreachable;
            task.state = if (requested) .requested_compiling else .warm_compiling;
            q.mutex.unlock();
            var result: usize = 0;
            var kind = self.compile(self.user, item.token, item.generation, @intFromBool(requested), &result);
            var retried_shortcut = requested;
            while (true) {
                q.mutex.lock();
                if (task.generation != item.generation or (task.state != .warm_compiling and task.state != .requested_compiling)) unreachable;
                // A disk shortcut is not a failed compilation: if a request
                // won while it ran, compile again outside the lock.
                if (kind == 3 and task.state == .requested_compiling and !retried_shortcut) {
                    retried_shortcut = true;
                    q.mutex.unlock();
                    if (result != 0) self.dispose(self.user, result);
                    result = 0;
                    kind = self.compile(self.user, item.token, item.generation, 1, &result);
                    continue;
                }
                const discard = task.state == .warm_compiling and (kind == 2 or kind == 3);
                var success = kind == 1 or kind == 2;
                var published = false;
                if (!discard) {
                    if (self.publish) |publish| {
                        published = publish(self.user, item.token, item.generation, if (success) result else 0, @intFromBool(success)) == 1;
                        if (!published) success = false;
                    }
                }
                if (discard) {
                    task.state = .discarded;
                } else {
                    task.result = if (success and !published) result else 0;
                    task.state = if (success) .ready else .failed;
                }
                task.node.phase = .free;
                self.changed.broadcast();
                q.mutex.unlock();
                // From here the node may already be used by a new generation.
                // Use only saved values and the separately owned token.
                if ((discard or !success) and result != 0) self.dispose(self.user, result);
                self.release(self.user, item.token);
                break;
            }
        }
    }
    fn stop(self: *SerializedManagedPool) void {
        self.queue.close();
        for (self.threads[0..self.started]) |thread| thread.join();
        self.started = 0;
    }
};

test "serialized managed task discards and retries while old result is released" {
    const C = struct {
        discard_started: std.atomic.Value(bool) = .init(false),
        discard_continue: std.atomic.Value(bool) = .init(false),
        releases: std.atomic.Value(u32) = .init(0),
        disposed: std.atomic.Value(u32) = .init(0),
        fn compile(_: ?*anyopaque, _: usize, generation: u64, requested: u8, result: *usize) callconv(.C) u8 {
            result.* = @intCast(generation);
            return if (requested == 0) 2 else 1;
        }
        fn dispose(user: ?*anyopaque, result: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            if (result == 1) {
                c.discard_started.store(true, .release);
                while (!c.discard_continue.load(.acquire)) std.atomic.spinLoopHint();
            }
            _ = c.disposed.fetchAdd(1, .seq_cst);
        }
        fn release(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.releases.fetchAdd(1, .seq_cst);
        }
    };
    var c: C = .{};
    var task: SerializedTask = .{};
    var pool: SerializedManagedPool = .{ .user = &c, .compile = C.compile, .dispose = C.dispose, .release = C.release };
    pool.threads[0] = try std.Thread.spawn(.{}, SerializedManagedPool.run, .{&pool});
    pool.started = 1;
    pool.threads[1] = std.Thread.spawn(.{}, SerializedManagedPool.run, .{&pool}) catch |err| {
        pool.stop();
        return err;
    };
    pool.started = 2;
    var stopped = false;
    defer if (!stopped) {
        c.discard_continue.store(true, .release);
        pool.stop();
    };
    try std.testing.expect(pool.submitWarm(&task, 1));
    while (!c.discard_started.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expectEqual(SerializedTask.State.discarded, pool.wait(&task, std.time.ns_per_s).?.state);
    try std.testing.expectEqual(@as(u8, 1), pool.request(&task, 2));
    const ready = pool.wait(&task, std.time.ns_per_s * 5).?;
    try std.testing.expectEqual(SerializedTask.State.ready, ready.state);
    try std.testing.expectEqual(@as(usize, 2), ready.result);
    try std.testing.expectEqual(@as(u32, 0), c.disposed.load(.acquire));
    c.discard_continue.store(true, .release);
    pool.stop();
    stopped = true;
    try std.testing.expectEqual(@as(u32, 1), c.disposed.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), c.releases.load(.seq_cst));
}

/// Experimental managed ABI; result handles are host-owned opaque values.
/// The caller must keep the pool and task alive while accessing them, retain
/// its own owner while calling, and never unwind from a callback. compile
/// returns 0 failure, 1 retained, 2 discardable, 3 skipped warm blob; on
/// success out_result is owned by the task until taken on destruction.
export fn larp_pso_managed_create(user: ?*anyopaque, compile: SerializedManagedPool.Compile, dispose: SerializedManagedPool.Dispose, release: SerializedManagedPool.Release, workers: usize) callconv(.C) ?*SerializedManagedPool {
    if (workers == 0 or workers > 32) return null;
    const pool = std.heap.page_allocator.create(SerializedManagedPool) catch return null;
    pool.* = .{ .user = user, .compile = compile, .dispose = dispose, .release = release };
    while (pool.started < workers) {
        const thread = std.Thread.spawn(.{}, SerializedManagedPool.run, .{pool}) catch {
            pool.stop();
            std.heap.page_allocator.destroy(pool);
            return null;
        };
        pool.threads[pool.started] = thread;
        pool.started += 1;
    }
    return pool;
}
/// Variant publishing directly into host write-once storage before Ready.
/// `publish` runs under the queue mutex; it must not block, re-enter, unwind,
/// or release the supplied result. On success it takes that result; on
/// rejection the pool disposes the original handle outside the mutex.
export fn larp_pso_managed_create_published(user: ?*anyopaque, compile: SerializedManagedPool.Compile, dispose: SerializedManagedPool.Dispose, release: SerializedManagedPool.Release, publish: SerializedManagedPool.Publish, workers: usize) callconv(.C) ?*SerializedManagedPool {
    if (workers == 0 or workers > 32) return null;
    const pool = std.heap.page_allocator.create(SerializedManagedPool) catch return null;
    pool.* = .{ .user = user, .compile = compile, .dispose = dispose, .release = release, .publish = publish };
    while (pool.started < workers) {
        const thread = std.Thread.spawn(.{}, SerializedManagedPool.run, .{pool}) catch {
            pool.stop();
            std.heap.page_allocator.destroy(pool);
            return null;
        };
        pool.threads[pool.started] = thread;
        pool.started += 1;
    }
    return pool;
}
/// Production variant with explicitly configured worker stack size. A zero
/// size uses Zig's default. Callbacks have the same contract as above.
export fn larp_pso_managed_create_configured(user: ?*anyopaque, compile: SerializedManagedPool.Compile, dispose: SerializedManagedPool.Dispose, release: SerializedManagedPool.Release, publish: SerializedManagedPool.Publish, workers: usize, stack_size: usize) callconv(.C) ?*SerializedManagedPool {
    if (workers == 0 or workers > 32) return null;
    const pool = std.heap.page_allocator.create(SerializedManagedPool) catch return null;
    pool.* = .{ .user = user, .compile = compile, .dispose = dispose, .release = release, .publish = publish };
    const config: std.Thread.SpawnConfig = if (stack_size == 0) .{} else .{ .stack_size = stack_size };
    while (pool.started < workers) {
        const thread = std.Thread.spawn(config, SerializedManagedPool.run, .{pool}) catch {
            pool.stop();
            std.heap.page_allocator.destroy(pool);
            return null;
        };
        pool.threads[pool.started] = thread;
        pool.started += 1;
    }
    return pool;
}
export fn larp_pso_managed_task_size() callconv(.C) usize { return @sizeOf(SerializedTask); }
export fn larp_pso_managed_task_align() callconv(.C) usize { return @alignOf(SerializedTask); }
export fn larp_pso_managed_task_init(task: *SerializedTask) callconv(.C) void { task.* = .{}; }
/// warm success transfers one token, failure retains it.
export fn larp_pso_managed_warm(pool: *SerializedManagedPool, task: *SerializedTask, token: usize) callconv(.C) u8 {
    return @intFromBool(pool.submitWarm(task, token));
}
/// request returns 1 accepted (transfers token), 2 promoted/already requested,
/// 3 ready, 4 failed, 0 rejected; in every case except 1 caller retains token.
export fn larp_pso_managed_request(pool: *SerializedManagedPool, task: *SerializedTask, token: usize) callconv(.C) u8 {
    return pool.request(task, token);
}
/// Returns 1 ready, 2 failed, 3 discarded, 4 timeout. Ready's result handle
/// is borrowed: the caller must protect the task's owner for its entire use.
export fn larp_pso_managed_wait(pool: *SerializedManagedPool, task: *SerializedTask, timeout_ns: u64, result: *usize) callconv(.C) u8 {
    const completed = pool.wait(task, timeout_ns) orelse return 4;
    result.* = completed.result;
    return switch (completed.state) { .ready => 1, .failed => 2, .discarded => 3, else => unreachable };
}
/// Only after no worker, waiter or borrower can access this task: transfers
/// the retained handle back to its owner, which must dispose it exactly once.
export fn larp_pso_managed_take_result(pool: *SerializedManagedPool, task: *SerializedTask) callconv(.C) usize {
    pool.queue.mutex.lock();
    defer pool.queue.mutex.unlock();
    const result = task.result;
    task.result = 0;
    return result;
}
/// Submitters/waiters must be quiescent before destroying the pool.
export fn larp_pso_managed_destroy(pool: *SerializedManagedPool) callconv(.C) void {
    pool.stop();
    std.heap.page_allocator.destroy(pool);
}

/// Move a queued requested task (including an existing bump) to the front.
/// The caller retains an independent owner during the call.
export fn larp_pso_managed_bump(pool: *SerializedManagedPool, task: *SerializedTask) callconv(.C) u8 {
    const q = &pool.queue;
    q.mutex.lock();
    defer q.mutex.unlock();
    if (task.state != .requested_queued or (task.node.phase != .normal and task.node.phase != .bump)) return 0;
    SerializedDispatchQueue.remove(q.list(task.node.phase), &task.node);
    task.node.phase = .bump;
    SerializedDispatchQueue.prepend(&q.bump, &task.node);
    q.available.signal();
    return 1;
}

test "managed ABI retries blob shortcut after in-flight request" {
    const C = struct {
        entered: std.atomic.Value(bool) = .init(false),
        proceed: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(u32) = .init(0),
        releases: std.atomic.Value(u32) = .init(0),
        discarded: std.atomic.Value(u32) = .init(0),
        fn compile(user: ?*anyopaque, _: usize, _: u64, requested: u8, result: *usize) callconv(.C) u8 {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.calls.fetchAdd(1, .seq_cst);
            if (requested == 0) {
                c.entered.store(true, .release);
                while (!c.proceed.load(.acquire)) std.atomic.spinLoopHint();
                result.* = 1;
                return 3;
            }
            result.* = 2;
            return 1;
        }
        fn dispose(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.discarded.fetchAdd(1, .seq_cst);
        }
        fn release(user: ?*anyopaque, _: usize) callconv(.C) void {
            const c: *@This() = @ptrCast(@alignCast(user.?));
            _ = c.releases.fetchAdd(1, .seq_cst);
        }
    };
    var c: C = .{};
    var task: SerializedTask = .{};
    const pool = larp_pso_managed_create(&c, C.compile, C.dispose, C.release, 1).?;
    var destroyed = false;
    defer if (!destroyed) {
        c.proceed.store(true, .release);
        larp_pso_managed_destroy(pool);
    };
    try std.testing.expectEqual(@as(u8, 1), larp_pso_managed_warm(pool, &task, 1));
    while (!c.entered.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expectEqual(@as(u8, 2), larp_pso_managed_request(pool, &task, 2));
    c.proceed.store(true, .release);
    var result: usize = 0;
    try std.testing.expectEqual(@as(u8, 1), larp_pso_managed_wait(pool, &task, std.time.ns_per_s * 5, &result));
    try std.testing.expectEqual(@as(usize, 2), result);
    pool.stop();
    try std.testing.expectEqual(@as(usize, 2), larp_pso_managed_take_result(pool, &task));
    larp_pso_managed_destroy(pool);
    destroyed = true;
    try std.testing.expectEqual(@as(u32, 2), c.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), c.releases.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), c.discarded.load(.seq_cst));
}
