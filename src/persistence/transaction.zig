const std = @import("std");
const Engine = @import("../prolog/engine.zig").Engine;
const PersistenceManager = @import("manager.zig").PersistenceManager;
const PersistenceStatus = @import("manager.zig").PersistenceStatus;
const JournalEntry = @import("wal.zig").JournalEntry;

pub const CoordinatorGeneration = u64;

pub const TransactionState = enum {
    prepared,
    committed,
    aborted,
    recovered,
};

pub const TransactionParticipant = struct {
    memory: []const u8,
    before_image: []const JournalEntry,
    after_image: []const JournalEntry,
};

pub const TransactionRuntime = struct {
    memory: []const u8,
    engine: *Engine,
    manager: *PersistenceManager,
};

pub const AtomicMemoryTransaction = struct {
    transaction_id: []const u8,
    participants: []TransactionParticipant,

    pub fn init(
        allocator: std.mem.Allocator,
        transaction_id: []const u8,
        participants: []const TransactionParticipant,
    ) error{OutOfMemory}!AtomicMemoryTransaction {
        const owned_id = try allocator.dupe(u8, transaction_id);
        errdefer allocator.free(owned_id);

        const owned_participants = try allocator.alloc(TransactionParticipant, participants.len);
        var initialized: usize = 0;
        errdefer {
            for (owned_participants[0..initialized]) |participant| freeParticipant(allocator, participant);
            allocator.free(owned_participants);
        }

        for (participants, 0..) |participant, index| {
            owned_participants[index] = try cloneParticipant(allocator, participant);
            initialized += 1;
        }
        std.mem.sort(TransactionParticipant, owned_participants, {}, struct {
            fn lessThan(_: void, left: TransactionParticipant, right: TransactionParticipant) bool {
                return std.mem.order(u8, left.memory, right.memory) == .lt;
            }
        }.lessThan);
        return .{ .transaction_id = owned_id, .participants = owned_participants };
    }

    pub fn deinit(self: *AtomicMemoryTransaction, allocator: std.mem.Allocator) void {
        for (self.participants) |participant| freeParticipant(allocator, participant);
        allocator.free(self.participants);
        allocator.free(self.transaction_id);
        self.* = undefined;
    }
};

fn cloneEntries(allocator: std.mem.Allocator, entries: []const JournalEntry) error{OutOfMemory}![]const JournalEntry {
    const owned = try allocator.alloc(JournalEntry, entries.len);
    var initialized: usize = 0;
    errdefer {
        for (owned[0..initialized]) |entry| allocator.free(entry.clause);
        allocator.free(owned);
    }
    for (entries, 0..) |entry, index| {
        owned[index] = .{
            .timestamp = entry.timestamp,
            .op = entry.op,
            .clause = try allocator.dupe(u8, entry.clause),
        };
        initialized += 1;
    }
    return owned;
}

fn cloneParticipant(allocator: std.mem.Allocator, participant: TransactionParticipant) error{OutOfMemory}!TransactionParticipant {
    const memory = try allocator.dupe(u8, participant.memory);
    errdefer allocator.free(memory);
    const before = try cloneEntries(allocator, participant.before_image);
    errdefer freeEntries(allocator, before);
    const after = try cloneEntries(allocator, participant.after_image);
    return .{ .memory = memory, .before_image = before, .after_image = after };
}

fn freeEntries(allocator: std.mem.Allocator, entries: []const JournalEntry) void {
    for (entries) |entry| allocator.free(entry.clause);
    allocator.free(entries);
}

fn freeParticipant(allocator: std.mem.Allocator, participant: TransactionParticipant) void {
    allocator.free(participant.memory);
    freeEntries(allocator, participant.before_image);
    freeEntries(allocator, participant.after_image);
}

pub const PendingRecovery = struct {
    memory: []const u8,
    state: TransactionState,

    pub fn deinit(self: *PendingRecovery, allocator: std.mem.Allocator) void {
        allocator.free(self.memory);
        self.* = undefined;
    }
};

pub const RecoveryResult = union(enum) {
    complete: CoordinatorGeneration,
    pending_unavailable: PendingRecovery,

    pub fn deinit(self: *RecoveryResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .complete => {},
            .pending_unavailable => |*pending| pending.deinit(allocator),
        }
        self.* = undefined;
    }
};

pub const TransactionPlanResult = union(enum) {
    apply: AtomicMemoryTransaction,
    no_apply,

    pub fn deinit(self: *TransactionPlanResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .apply => |*transaction| transaction.deinit(allocator),
            .no_apply => {},
        }
        self.* = undefined;
    }
};

pub const TransactionRunResult = struct {
    generation: CoordinatorGeneration,
    applied: bool,
};

pub const TransactionInspectionResult = struct {
    generation: CoordinatorGeneration,
};

pub const TransactionError = error{
    OutOfMemory,
    LockFailed,
    CorruptRecord,
    RefreshFailed,
    PlanningFailed,
    PrepareFailed,
    MutationFailed,
    ParticipantFlushFailed,
    CommitFailed,
    TransactionAborted,
    CompensationFailed,
    RecoveryFailed,
    RecoveryPending,
};

pub const RecoveryCallbacks = struct {
    context: *anyopaque,
    resolve_participant: *const fn (*anyopaque, []const u8) ?TransactionRuntime,
};

pub const TransactionInspectionCallbacks = struct {
    context: *anyopaque,
    resolve_participant: *const fn (*anyopaque, []const u8) ?TransactionRuntime,
    on_pending: *const fn (*anyopaque, *const PendingRecovery) error{OutOfMemory}!void,
    refresh: *const fn (*anyopaque) anyerror!void,
    inspect: *const fn (*anyopaque, std.mem.Allocator) anyerror!void,
};

pub const TransactionCallbacks = struct {
    context: *anyopaque,
    resolve_participant: *const fn (*anyopaque, []const u8) ?TransactionRuntime,
    on_pending: *const fn (*anyopaque, *const PendingRecovery) error{OutOfMemory}!void,
    refresh: *const fn (*anyopaque) anyerror!void,
    plan: *const fn (*anyopaque, std.mem.Allocator) anyerror!TransactionPlanResult,
};

pub const TransactionCoordinator = struct {
    const journal_name = "memory-transaction.json";
    const journal_temp_name = "memory-transaction.json.tmp";
    const generation_name = "memory-transaction.generation";
    const generation_temp_name = "memory-transaction.generation.tmp";
    const lock_name = "memory-transaction.lock";
    const file_mode: std.posix.mode_t = 0o600;

    allocator: std.mem.Allocator,
    data_dir: []const u8,
    dir: std.Io.Dir,
    lock_file: std.Io.File,
    io: std.Io,
    process_mutex: std.Io.Mutex = .init,
    faults: Faults = .{},

    const Faults = struct {
        fail_lock: bool = false,
        fail_prepare: bool = false,
        fail_mutation_at: ?usize = null,
        fail_flush_at: ?usize = null,
        fail_commit: bool = false,
        fail_generation_write: bool = false,
        fail_compensation_after: ?usize = null,
        fail_recovery_materialization: bool = false,
        fail_recovery_record_sync: bool = false,
        lock_attempt_signal: ?*std.Io.Semaphore = null,
    };

    const DurableRecord = struct {
        version: u8,
        transaction_id: []const u8,
        state: TransactionState,
        generation: CoordinatorGeneration,
        participants: []const TransactionParticipant,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        data_dir: []const u8,
        io: std.Io,
    ) TransactionError!*TransactionCoordinator {
        const owned_dir = allocator.dupe(u8, data_dir) catch return error.OutOfMemory;
        errdefer allocator.free(owned_dir);
        var dir = std.Io.Dir.openDirAbsolute(io, owned_dir, .{}) catch return error.LockFailed;
        errdefer dir.close(io);
        const flags: std.posix.O = .{ .ACCMODE = .RDWR, .CREAT = true };
        const fd = std.posix.openat(dir.handle, lock_name, flags, file_mode) catch return error.LockFailed;
        const self = allocator.create(TransactionCoordinator) catch {
            _ = std.c.close(fd);
            return error.OutOfMemory;
        };
        self.* = .{
            .allocator = allocator,
            .data_dir = owned_dir,
            .dir = dir,
            .lock_file = .{ .handle = fd, .flags = .{ .nonblocking = false } },
            .io = io,
        };
        return self;
    }

    pub fn deinit(self: *TransactionCoordinator) void {
        const allocator = self.allocator;
        self.lock_file.close(self.io);
        self.dir.close(self.io);
        allocator.free(self.data_dir);
        allocator.destroy(self);
    }

    pub fn inspect(
        self: *TransactionCoordinator,
        observed_generation: *CoordinatorGeneration,
        callbacks: TransactionInspectionCallbacks,
    ) TransactionError!TransactionInspectionResult {
        try self.acquireLock();
        defer self.releaseLock();

        var recovered = try self.recoverLocked(.{
            .context = callbacks.context,
            .resolve_participant = callbacks.resolve_participant,
        });
        defer recovered.deinit(self.allocator);
        const generation = switch (recovered) {
            .complete => |value| value,
            .pending_unavailable => |*pending| {
                callbacks.on_pending(callbacks.context, pending) catch return error.OutOfMemory;
                return error.RecoveryPending;
            },
        };
        if (observed_generation.* != generation) {
            callbacks.refresh(callbacks.context) catch |err| return mapCallbackError(err, error.RefreshFailed);
        }
        callbacks.inspect(callbacks.context, self.allocator) catch |err| return mapCallbackError(err, error.PlanningFailed);
        observed_generation.* = generation;
        return .{ .generation = generation };
    }

    pub fn run(
        self: *TransactionCoordinator,
        observed_generation: *CoordinatorGeneration,
        callbacks: TransactionCallbacks,
    ) TransactionError!TransactionRunResult {
        try self.acquireLock();
        defer self.releaseLock();

        var recovered = try self.recoverLocked(.{
            .context = callbacks.context,
            .resolve_participant = callbacks.resolve_participant,
        });
        defer recovered.deinit(self.allocator);
        const generation = switch (recovered) {
            .complete => |value| value,
            .pending_unavailable => |*pending| {
                callbacks.on_pending(callbacks.context, pending) catch return error.OutOfMemory;
                return error.RecoveryPending;
            },
        };
        if (observed_generation.* != generation) {
            callbacks.refresh(callbacks.context) catch |err| return mapCallbackError(err, error.RefreshFailed);
        }

        var plan = callbacks.plan(callbacks.context, self.allocator) catch |err| return mapCallbackError(err, error.PlanningFailed);
        defer plan.deinit(self.allocator);
        switch (plan) {
            .no_apply => {
                observed_generation.* = generation;
                return .{ .generation = generation, .applied = false };
            },
            .apply => |*transaction| {
                const next_generation = std.math.add(CoordinatorGeneration, generation, 1) catch return error.CommitFailed;
                if (self.faults.fail_prepare) return error.PrepareFailed;
                self.writeRecord(transaction, .prepared, next_generation) catch return error.PrepareFailed;

                var applied: usize = 0;
                for (transaction.participants, 0..) |participant, index| {
                    const runtime = callbacks.resolve_participant(callbacks.context, participant.memory) orelse {
                        return self.notifyPending(callbacks, participant.memory, .prepared);
                    };
                    self.applyImage(runtime, participant.after_image, index, false) catch {
                        return self.abortApplied(transaction, applied + 1, callbacks, generation);
                    };
                    applied += 1;
                }

                if (self.faults.fail_commit) return self.abortApplied(transaction, applied, callbacks, generation);
                self.writeRecord(transaction, .committed, next_generation) catch {
                    return self.abortApplied(transaction, applied, callbacks, generation);
                };
                // The synced committed record is the durable generation decision.
                // Recovery repairs the separate generation-file projection.
                self.writeGeneration(next_generation) catch {};
                observed_generation.* = next_generation;
                return .{ .generation = next_generation, .applied = true };
            },
        }
    }

    pub fn recoverPending(
        self: *TransactionCoordinator,
        callbacks: RecoveryCallbacks,
    ) TransactionError!RecoveryResult {
        var ignored_generation: CoordinatorGeneration = undefined;
        return self.recoverPendingAndObserve(&ignored_generation, callbacks);
    }

    /// Recover durable transaction state and atomically capture the generation
    /// represented by the materialized participants before releasing the lock.
    pub fn recoverPendingAndObserve(
        self: *TransactionCoordinator,
        observed_generation: *CoordinatorGeneration,
        callbacks: RecoveryCallbacks,
    ) TransactionError!RecoveryResult {
        try self.acquireLock();
        defer self.releaseLock();
        var recovery = try self.recoverLocked(callbacks);
        errdefer recovery.deinit(self.allocator);
        observed_generation.* = try self.currentGeneration();
        return recovery;
    }

    pub fn currentGeneration(self: *TransactionCoordinator) TransactionError!CoordinatorGeneration {
        const durable_generation = try self.readGenerationForRecovery();
        const bytes = self.dir.readFileAlloc(self.io, journal_name, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return durable_generation,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.RecoveryFailed,
        };
        defer self.allocator.free(bytes);
        const parsed = std.json.parseFromSlice(DurableRecord, self.allocator, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptRecord,
        };
        defer parsed.deinit();
        const record = parsed.value;
        if (record.version != 1) return error.CorruptRecord;
        try validateRecordGeneration(record.state, record.generation, durable_generation);
        return if (record.state == .committed) record.generation else durable_generation;
    }

    fn acquireLock(self: *TransactionCoordinator) TransactionError!void {
        if (self.faults.lock_attempt_signal) |signal| signal.post(self.io);
        self.process_mutex.lockUncancelable(self.io);
        errdefer self.process_mutex.unlock(self.io);
        if (self.faults.fail_lock) return error.LockFailed;
        while (true) {
            if (std.c.flock(self.lock_file.handle, std.posix.LOCK.EX) == 0) return;
            if (std.c._errno().* == @backingInt(std.posix.E.INTR)) continue;
            return error.LockFailed;
        }
    }

    fn releaseLock(self: *TransactionCoordinator) void {
        while (std.c.flock(self.lock_file.handle, std.posix.LOCK.UN) != 0) {
            if (std.c._errno().* != @backingInt(std.posix.E.INTR)) break;
        }
        self.process_mutex.unlock(self.io);
    }

    fn readGeneration(self: *TransactionCoordinator) !CoordinatorGeneration {
        const bytes = self.dir.readFileAlloc(self.io, generation_name, self.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer self.allocator.free(bytes);
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidCharacter;
        return std.fmt.parseInt(CoordinatorGeneration, trimmed, 10);
    }

    fn writeGeneration(self: *TransactionCoordinator, generation: CoordinatorGeneration) !void {
        if (self.faults.fail_generation_write) return error.InjectedGenerationWriteFailure;
        var buffer: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}\n", .{generation});
        try self.atomicWrite(generation_temp_name, generation_name, text);
    }

    fn writeRecord(
        self: *TransactionCoordinator,
        transaction: *const AtomicMemoryTransaction,
        state: TransactionState,
        generation: CoordinatorGeneration,
    ) !void {
        const record = DurableRecord{
            .version = 1,
            .transaction_id = transaction.transaction_id,
            .state = state,
            .generation = generation,
            .participants = transaction.participants,
        };
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try std.json.Stringify.value(record, .{}, &writer.writer);
        try writer.writer.writeByte('\n');
        const bytes = try writer.toOwnedSlice();
        defer self.allocator.free(bytes);
        try self.atomicWrite(journal_temp_name, journal_name, bytes);
    }

    fn atomicWrite(self: *TransactionCoordinator, temp_name: []const u8, final_name: []const u8, bytes: []const u8) !void {
        var file = try self.dir.createFile(self.io, temp_name, .{ .truncate = true });
        errdefer self.dir.deleteFile(self.io, temp_name) catch {};
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, bytes);
        try file.sync(self.io);
        try std.Io.Dir.rename(self.dir, temp_name, self.dir, final_name, self.io);
        const sync_flags: std.posix.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true };
        const sync_fd = try std.posix.openat(std.posix.AT.FDCWD, self.data_dir, sync_flags, 0);
        defer _ = std.c.close(sync_fd);
        while (std.c.fsync(sync_fd) != 0) {
            if (std.c._errno().* == @backingInt(std.posix.E.INTR)) continue;
            return error.DirectorySyncFailed;
        }
    }

    fn recoverLocked(self: *TransactionCoordinator, callbacks: RecoveryCallbacks) TransactionError!RecoveryResult {
        const bytes = self.dir.readFileAlloc(self.io, journal_name, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{ .complete = try self.readGenerationForRecovery() },
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.RecoveryFailed,
        };
        defer self.allocator.free(bytes);
        const parsed = std.json.parseFromSlice(DurableRecord, self.allocator, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptRecord,
        };
        defer parsed.deinit();
        const record = parsed.value;
        if (record.version != 1) return error.CorruptRecord;
        const durable_generation = try self.readGenerationForRecovery();
        try validateRecordGeneration(record.state, record.generation, durable_generation);
        if (record.state == .recovered) return .{ .complete = durable_generation };

        const image_before = record.state == .prepared or record.state == .aborted;
        var pending_unavailable: ?PendingRecovery = null;
        errdefer if (pending_unavailable) |*pending| pending.deinit(self.allocator);
        for (record.participants, 0..) |participant, index| {
            const runtime = callbacks.resolve_participant(callbacks.context, participant.memory) orelse {
                if (pending_unavailable == null) {
                    const owned_memory = self.allocator.dupe(u8, participant.memory) catch return error.OutOfMemory;
                    pending_unavailable = .{ .memory = owned_memory, .state = record.state };
                }
                continue;
            };
            if (!std.mem.eql(u8, runtime.memory, participant.memory) or
                runtime.manager.status != PersistenceStatus.active or runtime.manager.wal == null)
            {
                if (pending_unavailable == null) {
                    const owned_memory = self.allocator.dupe(u8, participant.memory) catch return error.OutOfMemory;
                    pending_unavailable = .{ .memory = owned_memory, .state = record.state };
                }
                continue;
            }
            if (self.faults.fail_recovery_materialization) return error.RecoveryFailed;
            const image = if (image_before) participant.before_image else participant.after_image;
            self.applyImage(runtime, image, index, true) catch return error.RecoveryFailed;
        }
        if (pending_unavailable) |pending| return .{ .pending_unavailable = pending };

        const completed_generation = if (record.state == .committed) record.generation else durable_generation;
        if (record.state == .committed and record.generation != durable_generation) {
            self.writeGeneration(record.generation) catch return error.RecoveryFailed;
        }
        if (self.faults.fail_recovery_record_sync) return error.RecoveryFailed;
        var recovered_transaction = AtomicMemoryTransaction.init(
            self.allocator,
            record.transaction_id,
            record.participants,
        ) catch return error.OutOfMemory;
        defer recovered_transaction.deinit(self.allocator);
        self.writeRecord(&recovered_transaction, .recovered, completed_generation) catch return error.RecoveryFailed;
        return .{ .complete = completed_generation };
    }

    fn readGenerationForRecovery(self: *TransactionCoordinator) TransactionError!CoordinatorGeneration {
        return self.readGeneration() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidCharacter, error.Overflow => error.CorruptRecord,
            else => error.RecoveryFailed,
        };
    }

    fn applyImage(
        self: *TransactionCoordinator,
        runtime: TransactionRuntime,
        entries: []const JournalEntry,
        participant_index: usize,
        recovery: bool,
    ) !void {
        if (runtime.manager.status != PersistenceStatus.active or runtime.manager.wal == null) return error.ParticipantUnavailable;
        if (!recovery and self.faults.fail_mutation_at == participant_index) return error.InjectedMutationFailure;
        for (entries) |entry| switch (entry.op) {
            .assert => try runtime.engine.assertFact(entry.clause),
            .retract => try runtime.engine.retractFact(entry.clause),
            .retractall => try runtime.engine.retractAll(entry.clause),
        };
        try self.verifyInstalledImage(runtime.engine, entries);
        if (!recovery and self.faults.fail_flush_at == participant_index) return error.InjectedFlushFailure;
        if (recovery) {
            try runtime.manager.journalMutationsRepairingTail(entries);
        } else {
            try runtime.manager.journalMutations(entries);
        }
    }

    fn verifyInstalledImage(self: *TransactionCoordinator, engine: *Engine, entries: []const JournalEntry) !void {
        var head_pattern: ?[]const u8 = null;
        var assertions_start: usize = 0;
        for (entries, 0..) |entry, index| switch (entry.op) {
            .retractall => {
                if (head_pattern) |pattern| {
                    try self.verifyInstalledGroup(engine, pattern, entries[assertions_start..index]);
                }
                head_pattern = entry.clause;
                assertions_start = index + 1;
            },
            .assert => if (head_pattern == null) return error.InvalidReplacementImage,
            .retract => return error.InvalidReplacementImage,
        };
        if (head_pattern) |pattern| {
            try self.verifyInstalledGroup(engine, pattern, entries[assertions_start..]);
        } else if (entries.len != 0) {
            return error.InvalidReplacementImage;
        }
    }

    fn verifyInstalledGroup(
        self: *TransactionCoordinator,
        engine: *Engine,
        raw_pattern: []const u8,
        assertions: []const JournalEntry,
    ) !void {
        var query_writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer query_writer.deinit();
        const writer = &query_writer.writer;
        const pattern = stripTrailingDot(raw_pattern);
        try writer.print(
            "findall((ZpmHead:-ZpmBody),(ZpmHead={s},'$clause'(ZpmHead,ZpmBody)),ZpmActual)," ++
                "findall((ZpmExpectedHead:-ZpmExpectedBody),(member(ZpmAtom,[",
            .{pattern},
        );
        for (assertions, 0..) |entry, index| {
            if (entry.op != .assert) return error.InvalidReplacementImage;
            if (index != 0) try writer.writeByte(',');
            try writeQuotedPrologAtom(writer, stripTrailingDot(entry.clause));
        }
        try writer.writeAll(
            "]),atom_concat(ZpmAtom,'.',ZpmSource),read_term_from_atom(ZpmSource,ZpmClause,[])," ++
                "(ZpmClause=(ZpmExpectedHead:-ZpmExpectedBody)->true;" ++
                "(ZpmExpectedHead=ZpmClause,ZpmExpectedBody=true))),ZpmExpected)," ++
                "copy_term(ZpmActual,ZpmActualCopy),copy_term(ZpmExpected,ZpmExpectedCopy)," ++
                "numbervars(ZpmActualCopy,0,ZpmVarCount)," ++
                "numbervars(ZpmExpectedCopy,0,ZpmVarCount),ZpmActualCopy==ZpmExpectedCopy",
        );
        const query = try query_writer.toOwnedSlice();
        defer self.allocator.free(query);
        var result = try engine.query(query);
        defer result.deinit();
        if (result.solutions.len != 1) return error.MaterializationMismatch;
    }

    fn abortApplied(
        self: *TransactionCoordinator,
        transaction: *AtomicMemoryTransaction,
        applied_count: usize,
        callbacks: TransactionCallbacks,
        generation: CoordinatorGeneration,
    ) TransactionError {
        var compensated: usize = 0;
        var compensation_failed = false;
        var index = @min(applied_count, transaction.participants.len);
        while (index > 0) {
            if (self.faults.fail_compensation_after == compensated) return error.CompensationFailed;
            index -= 1;
            const participant = transaction.participants[index];
            const runtime = callbacks.resolve_participant(callbacks.context, participant.memory) orelse return error.CompensationFailed;
            self.applyImage(runtime, participant.before_image, index, true) catch {
                compensation_failed = true;
                continue;
            };
            compensated += 1;
        }
        if (compensation_failed) return error.CompensationFailed;
        self.writeRecord(transaction, .aborted, generation) catch return error.CompensationFailed;
        return error.TransactionAborted;
    }

    fn notifyPending(
        self: *TransactionCoordinator,
        callbacks: TransactionCallbacks,
        memory: []const u8,
        state: TransactionState,
    ) TransactionError {
        var pending = PendingRecovery{
            .memory = self.allocator.dupe(u8, memory) catch return error.OutOfMemory,
            .state = state,
        };
        defer pending.deinit(self.allocator);
        callbacks.on_pending(callbacks.context, &pending) catch return error.OutOfMemory;
        return error.RecoveryPending;
    }
};

fn mapCallbackError(err: anyerror, mapped: TransactionError) TransactionError {
    return if (err == error.OutOfMemory) error.OutOfMemory else mapped;
}

fn validateRecordGeneration(
    state: TransactionState,
    record_generation: CoordinatorGeneration,
    durable_generation: CoordinatorGeneration,
) TransactionError!void {
    switch (state) {
        .prepared => {
            const next = std.math.add(CoordinatorGeneration, durable_generation, 1) catch return error.CorruptRecord;
            if (record_generation != next) return error.CorruptRecord;
        },
        .committed => {
            if (record_generation == durable_generation) return;
            const next = std.math.add(CoordinatorGeneration, durable_generation, 1) catch return error.CorruptRecord;
            if (record_generation != next) return error.CorruptRecord;
        },
        .aborted, .recovered => if (record_generation != durable_generation) return error.CorruptRecord,
    }
}

fn stripTrailingDot(clause: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, clause, " \t\r\n");
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '.') return trimmed[0 .. trimmed.len - 1];
    return trimmed;
}

fn writeQuotedPrologAtom(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('\'');
    for (value) |byte| switch (byte) {
        '\\', '\'' => {
            try writer.writeByte('\\');
            try writer.writeByte(byte);
        },
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('\'');
}

const TestCallbackProbe = struct {
    events: [8]u8 = undefined,
    event_count: usize = 0,
    resolve_calls: usize = 0,
    pending_calls: usize = 0,
    refresh_calls: usize = 0,
    inspect_calls: usize = 0,
    plan_calls: usize = 0,
    fail_refresh: bool = false,
    fail_inspect: bool = false,
    fail_plan: bool = false,
    partial_state_cleaned: bool = false,

    fn fromContext(context: *anyopaque) *TestCallbackProbe {
        return @ptrCast(@alignCast(context));
    }

    fn record(self: *TestCallbackProbe, event: u8) void {
        self.events[self.event_count] = event;
        self.event_count += 1;
    }

    fn resolve(context: *anyopaque, _: []const u8) ?TransactionRuntime {
        const self = fromContext(context);
        self.resolve_calls += 1;
        return null;
    }

    fn onPending(context: *anyopaque, _: *const PendingRecovery) error{OutOfMemory}!void {
        const self = fromContext(context);
        self.pending_calls += 1;
    }

    fn refresh(context: *anyopaque) anyerror!void {
        const self = fromContext(context);
        self.refresh_calls += 1;
        self.record('r');
        if (self.fail_refresh) return error.TestRefreshFailure;
    }

    fn inspect(context: *anyopaque, allocator: std.mem.Allocator) anyerror!void {
        const self = fromContext(context);
        self.inspect_calls += 1;
        self.record('i');
        if (self.fail_inspect) {
            const partial = try allocator.dupe(u8, "partial-inspection");
            allocator.free(partial);
            self.partial_state_cleaned = true;
            return error.TestInspectionFailure;
        }
    }

    fn plan(context: *anyopaque, allocator: std.mem.Allocator) anyerror!TransactionPlanResult {
        const self = fromContext(context);
        self.plan_calls += 1;
        self.record('p');
        if (self.fail_plan) {
            const partial = try allocator.dupe(u8, "partial-plan");
            allocator.free(partial);
            self.partial_state_cleaned = true;
            return error.TestPlanningFailure;
        }
        return .no_apply;
    }

    fn inspectionCallbacks(self: *TestCallbackProbe) TransactionInspectionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .inspect = inspect,
        };
    }

    fn transactionCallbacks(self: *TestCallbackProbe) TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = plan,
        };
    }

    fn recoveryCallbacks(self: *TestCallbackProbe) RecoveryCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
        };
    }
};

const TestApplyContext = struct {
    allocator: std.mem.Allocator,
    runtimes: [2]?TransactionRuntime = .{ null, null },
    runtime_count: usize = 0,
    transaction: ?AtomicMemoryTransaction = null,
    resolve_order: [8][32]u8 = undefined,
    resolve_lengths: [8]usize = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    resolve_count: usize = 0,
    pending_count: usize = 0,
    refresh_count: usize = 0,
    inspect_count: usize = 0,
    plan_count: usize = 0,
    pending_memory: ?[]const u8 = null,
    pending_state: ?TransactionState = null,
    lock_probe_fd: ?std.posix.fd_t = null,
    observed_lock_held: bool = false,

    fn deinit(self: *TestApplyContext) void {
        if (self.transaction) |*transaction| transaction.deinit(self.allocator);
        if (self.pending_memory) |memory| self.allocator.free(memory);
    }

    fn fromContext(context: *anyopaque) *TestApplyContext {
        return @ptrCast(@alignCast(context));
    }

    fn resolve(context: *anyopaque, memory: []const u8) ?TransactionRuntime {
        const self = fromContext(context);
        const copied_len = @min(memory.len, self.resolve_order[self.resolve_count].len);
        @memcpy(self.resolve_order[self.resolve_count][0..copied_len], memory[0..copied_len]);
        self.resolve_lengths[self.resolve_count] = copied_len;
        self.resolve_count += 1;
        for (self.runtimes[0..self.runtime_count]) |runtime_or_null| {
            const runtime = runtime_or_null orelse continue;
            if (std.mem.eql(u8, runtime.memory, memory)) return runtime;
        }
        return null;
    }

    fn onPending(context: *anyopaque, pending: *const PendingRecovery) error{OutOfMemory}!void {
        const self = fromContext(context);
        self.pending_count += 1;
        if (self.pending_memory) |memory| self.allocator.free(memory);
        self.pending_memory = try self.allocator.dupe(u8, pending.memory);
        self.pending_state = pending.state;
    }

    fn refresh(context: *anyopaque) anyerror!void {
        const self = fromContext(context);
        self.refresh_count += 1;
        self.probeLock();
    }

    fn inspect(context: *anyopaque, _: std.mem.Allocator) anyerror!void {
        const self = fromContext(context);
        self.inspect_count += 1;
        self.probeLock();
    }

    fn plan(context: *anyopaque, _: std.mem.Allocator) anyerror!TransactionPlanResult {
        const self = fromContext(context);
        self.plan_count += 1;
        self.probeLock();
        const transaction = self.transaction orelse return .no_apply;
        self.transaction = null;
        return .{ .apply = transaction };
    }

    fn probeLock(self: *TestApplyContext) void {
        const fd = self.lock_probe_fd orelse return;
        if (std.c.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB) != 0) {
            self.observed_lock_held = true;
            return;
        }
        _ = std.c.flock(fd, std.posix.LOCK.UN);
    }

    fn recoveryCallbacks(self: *TestApplyContext) RecoveryCallbacks {
        return .{ .context = self, .resolve_participant = resolve };
    }

    fn inspectionCallbacks(self: *TestApplyContext) TransactionInspectionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .inspect = inspect,
        };
    }

    fn transactionCallbacks(self: *TestApplyContext) TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = plan,
        };
    }
};

const TestOverlapShared = struct {
    first_plan_entered: std.Io.Semaphore = .{},
    release_first_plan: std.Io.Semaphore = .{},
    plan_calls: std.atomic.Value(usize) = .init(0),
};

const TestOverlapContext = struct {
    shared: *TestOverlapShared,
    block_in_plan: bool,

    fn fromContext(context: *anyopaque) *TestOverlapContext {
        return @ptrCast(@alignCast(context));
    }

    fn resolve(_: *anyopaque, _: []const u8) ?TransactionRuntime {
        return null;
    }

    fn onPending(_: *anyopaque, _: *const PendingRecovery) error{OutOfMemory}!void {}

    fn refresh(_: *anyopaque) anyerror!void {}

    fn plan(context: *anyopaque, _: std.mem.Allocator) anyerror!TransactionPlanResult {
        const self = fromContext(context);
        _ = self.shared.plan_calls.fetchAdd(1, .monotonic);
        if (self.block_in_plan) {
            self.shared.first_plan_entered.post(std.testing.io);
            self.shared.release_first_plan.waitUncancelable(std.testing.io);
        }
        return .no_apply;
    }

    fn callbacks(self: *TestOverlapContext) TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = plan,
        };
    }
};

const TestConcurrentRun = struct {
    coordinator: *TransactionCoordinator,
    callback_context: *TestOverlapContext,
    observed: CoordinatorGeneration = 0,
    result: ?TransactionRunResult = null,
    run_error: ?TransactionError = null,

    fn execute(self: *TestConcurrentRun) void {
        self.result = self.coordinator.run(&self.observed, self.callback_context.callbacks()) catch |err| {
            self.run_error = err;
            return;
        };
    }
};

fn testTransaction(
    allocator: std.mem.Allocator,
    id: []const u8,
    participants: []const TransactionParticipant,
) !AtomicMemoryTransaction {
    return AtomicMemoryTransaction.init(allocator, id, participants);
}

fn expectQueryCount(engine: *Engine, goal: []const u8, expected: usize) !void {
    var result = try engine.query(goal);
    defer result.deinit();
    try std.testing.expectEqual(expected, result.solutions.len);
}

const TestRollbackBoundary = enum {
    before_first_flush,
    after_participant_flush,
    before_commit_sync,
    during_compensation,
};

fn exerciseRollbackBoundary(boundary: TestRollbackBoundary) !void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "alpha", .default_dir);
    try tmp.dir.createDir(std.testing.io, "beta", .default_dir);
    var coordinator_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var alpha_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var beta_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &coordinator_path_buffer);
    const alpha_dir_len = try tmp.dir.realPathFile(std.testing.io, "alpha", &alpha_path_buffer);
    const alpha_dir = alpha_path_buffer[0..alpha_dir_len];
    const beta_dir_len = try tmp.dir.realPathFile(std.testing.io, "beta", &beta_path_buffer);
    const beta_dir = beta_path_buffer[0..beta_dir_len];

    const alpha_engine = try Engine.init(.{}, std.testing.io);
    defer alpha_engine.deinit();
    const beta_engine = try Engine.init(.{}, std.testing.io);
    defer beta_engine.deinit();
    try alpha_engine.assertFact("alpha(old).");
    try beta_engine.assertFact("beta(old).");
    var alpha_manager = try PersistenceManager.init(std.testing.allocator, alpha_dir, alpha_dir, std.testing.io);
    defer alpha_manager.deinit();
    var beta_manager = try PersistenceManager.init(std.testing.allocator, beta_dir, beta_dir, std.testing.io);
    defer beta_manager.deinit();
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const alpha_before = [_]JournalEntry{
        .{ .timestamp = 10, .op = .retractall, .clause = "alpha(_)" },
        .{ .timestamp = 10, .op = .assert, .clause = "alpha(old)." },
    };
    const alpha_after = [_]JournalEntry{
        .{ .timestamp = 11, .op = .retractall, .clause = "alpha(_)" },
        .{ .timestamp = 11, .op = .assert, .clause = "alpha(new)." },
    };
    const beta_before = [_]JournalEntry{
        .{ .timestamp = 12, .op = .retractall, .clause = "beta(_)" },
        .{ .timestamp = 12, .op = .assert, .clause = "beta(old)." },
    };
    const beta_after = [_]JournalEntry{
        .{ .timestamp = 13, .op = .retractall, .clause = "beta(_)" },
        .{ .timestamp = 13, .op = .assert, .clause = "beta(new)." },
    };
    const participants = [_]TransactionParticipant{
        .{ .memory = "alpha", .before_image = &alpha_before, .after_image = &alpha_after },
        .{ .memory = "beta", .before_image = &beta_before, .after_image = &beta_after },
    };
    const participant_count: usize = if (boundary == .after_participant_flush or boundary == .during_compensation) 2 else 1;
    var context = TestApplyContext{
        .allocator = std.testing.allocator,
        .transaction = try testTransaction(std.testing.allocator, "rollback-boundary", participants[0..participant_count]),
    };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "alpha", .engine = alpha_engine, .manager = &alpha_manager };
    context.runtimes[1] = .{ .memory = "beta", .engine = beta_engine, .manager = &beta_manager };
    context.runtime_count = participant_count;
    switch (boundary) {
        .before_first_flush => coordinator.faults.fail_flush_at = 0,
        .after_participant_flush => coordinator.faults.fail_flush_at = 1,
        .before_commit_sync => coordinator.faults.fail_commit = true,
        .during_compensation => {
            coordinator.faults.fail_commit = true;
            coordinator.faults.fail_compensation_after = 1;
        },
    }
    var observed: CoordinatorGeneration = 0;
    if (boundary == .during_compensation) {
        try std.testing.expectError(error.CompensationFailed, coordinator.run(&observed, context.transactionCallbacks()));
        try expectQueryCount(alpha_engine, "alpha(new).", 1);
        try expectQueryCount(beta_engine, "beta(old).", 1);
        coordinator.faults.fail_commit = false;
        coordinator.faults.fail_compensation_after = null;
        var recovered = try coordinator.recoverPending(context.recoveryCallbacks());
        defer recovered.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), recovered.complete);
    } else {
        try std.testing.expectError(error.TransactionAborted, coordinator.run(&observed, context.transactionCallbacks()));
    }

    try expectQueryCount(alpha_engine, "alpha(old).", 1);
    try expectQueryCount(alpha_engine, "alpha(new).", 0);
    if (participant_count == 2) {
        try expectQueryCount(beta_engine, "beta(old).", 1);
        try expectQueryCount(beta_engine, "beta(new).", 0);
    }
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());

    const restarted_alpha = try Engine.init(.{}, std.testing.io);
    defer restarted_alpha.deinit();
    var reopened_alpha = try PersistenceManager.init(std.testing.allocator, alpha_dir, alpha_dir, std.testing.io);
    defer reopened_alpha.deinit();
    try reopened_alpha.restore(restarted_alpha);
    try expectQueryCount(restarted_alpha, "alpha(old).", 1);
    try expectQueryCount(restarted_alpha, "alpha(new).", 0);
    if (participant_count == 2) {
        const restarted_beta = try Engine.init(.{}, std.testing.io);
        defer restarted_beta.deinit();
        var reopened_beta = try PersistenceManager.init(std.testing.allocator, beta_dir, beta_dir, std.testing.io);
        defer reopened_beta.deinit();
        try reopened_beta.restore(restarted_beta);
        try expectQueryCount(restarted_beta, "beta(old).", 1);
        try expectQueryCount(restarted_beta, "beta(new).", 0);
    }
}

fn exercisePrepareOrMutationFailure(fail_prepare: bool) !void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("state(before).");
    var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer manager.deinit();
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    const before_image = [_]JournalEntry{
        .{ .timestamp = 14, .op = .retractall, .clause = "state(_)" },
        .{ .timestamp = 14, .op = .assert, .clause = "state(before)." },
    };
    const after_image = [_]JournalEntry{
        .{ .timestamp = 15, .op = .retractall, .clause = "state(_)" },
        .{ .timestamp = 15, .op = .assert, .clause = "state(after)." },
    };
    const participants = [_]TransactionParticipant{.{
        .memory = "default",
        .before_image = &before_image,
        .after_image = &after_image,
    }};
    var context = TestApplyContext{
        .allocator = std.testing.allocator,
        .transaction = try testTransaction(std.testing.allocator, "mapped-failure", &participants),
    };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "default", .engine = engine, .manager = &manager };
    context.runtime_count = 1;
    if (fail_prepare) {
        coordinator.faults.fail_prepare = true;
    } else {
        coordinator.faults.fail_mutation_at = 0;
    }

    var observed: CoordinatorGeneration = 0;
    if (fail_prepare) {
        try std.testing.expectError(error.PrepareFailed, coordinator.run(&observed, context.transactionCallbacks()));
    } else {
        try std.testing.expectError(error.TransactionAborted, coordinator.run(&observed, context.transactionCallbacks()));
    }
    try std.testing.expect(context.transaction == null);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), observed);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());
    try expectQueryCount(engine, "state(before).", 1);
    try expectQueryCount(engine, "state(after).", 0);
}

const TestDirectoryFootprint = struct {
    file_count: usize,
    byte_count: u64,
    content_hash: u64,
};

const TestBytesFingerprint = struct {
    byte_count: usize,
    content_hash: u64,

    fn init(bytes: []const u8) TestBytesFingerprint {
        return .{ .byte_count = bytes.len, .content_hash = std.hash.Wyhash.hash(0, bytes) };
    }
};

const TestLogCapture = struct {
    saved_stderr: c_int,
    file: std.Io.File,
    active: bool = true,

    fn begin(dir: std.Io.Dir) !TestLogCapture {
        var file = try dir.createFile(std.testing.io, "coordinator.log", .{ .truncate = true });
        errdefer file.close(std.testing.io);
        const saved = std.c.dup(std.posix.STDERR_FILENO);
        if (saved == -1) return error.Unexpected;
        errdefer _ = std.c.close(saved);
        if (std.c.dup2(file.handle, std.posix.STDERR_FILENO) == -1) return error.Unexpected;
        return .{ .saved_stderr = saved, .file = file };
    }

    fn finish(self: *TestLogCapture) !usize {
        if (self.active) {
            if (std.c.dup2(self.saved_stderr, std.posix.STDERR_FILENO) == -1) return error.Unexpected;
            _ = std.c.close(self.saved_stderr);
            self.active = false;
        }
        const length = std.c.lseek(self.file.handle, 0, std.c.SEEK.END);
        if (length < 0) return error.Unexpected;
        return @intCast(length);
    }

    fn deinit(self: *TestLogCapture) void {
        if (self.active) {
            _ = std.c.dup2(self.saved_stderr, std.posix.STDERR_FILENO);
            _ = std.c.close(self.saved_stderr);
        }
        self.file.close(std.testing.io);
    }
};

fn testDirectoryFootprint(dir: std.Io.Dir) !TestDirectoryFootprint {
    var iterable = try dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer iterable.close(std.testing.io);

    var result = TestDirectoryFootprint{ .file_count = 0, .byte_count = 0, .content_hash = 0 };
    var iterator = iterable.iterate();
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try iterable.statFile(std.testing.io, entry.name, .{});
        const content = try iterable.readFileAlloc(std.testing.io, entry.name, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(content);
        result.file_count += 1;
        result.byte_count += stat.size;
        result.content_hash ^= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, entry.name), content);
    }
    return result;
}

fn testDataDir(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const length = try tmp.dir.realPathFile(std.testing.io, ".", buffer);
    return buffer[0..length];
}

test "atomic memory transaction owns and releases callback values" {
    var transaction_id = [_]u8{ 'r', 'e', 'n', 'a', 'm', 'e', '-', 'a' };
    var alpha_memory = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    var zeta_memory = [_]u8{ 'z', 'e', 't', 'a' };
    var alpha_before_clause = [_]u8{ 'f', 'a', 'c', 't', '(', 'a', ')', '.' };
    var alpha_after_clause = [_]u8{ 'f', 'a', 'c', 't', '(', 'b', ')', '.' };
    var zeta_before_clause = [_]u8{ 'r', 'u', 'l', 'e', '(', 'a', ')', '.' };
    var zeta_after_clause = [_]u8{ 'r', 'u', 'l', 'e', '(', 'b', ')', '.' };

    var alpha_before = [_]JournalEntry{.{ .timestamp = 41, .clause = &alpha_before_clause }};
    var alpha_after = [_]JournalEntry{.{ .timestamp = 42, .clause = &alpha_after_clause }};
    var zeta_before = [_]JournalEntry{.{ .timestamp = 43, .clause = &zeta_before_clause }};
    var zeta_after = [_]JournalEntry{.{ .timestamp = 44, .clause = &zeta_after_clause }};
    var borrowed = [_]TransactionParticipant{
        .{ .memory = &zeta_memory, .before_image = &zeta_before, .after_image = &zeta_after },
        .{ .memory = &alpha_memory, .before_image = &alpha_before, .after_image = &alpha_after },
    };

    var ownership_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const transaction = try AtomicMemoryTransaction.init(ownership_allocator.allocator(), &transaction_id, &borrowed);

    @memset(&transaction_id, 'x');
    @memset(&alpha_memory, 'x');
    @memset(&zeta_memory, 'x');
    @memset(&alpha_before_clause, 'x');
    @memset(&alpha_after_clause, 'x');
    @memset(&zeta_before_clause, 'x');
    @memset(&zeta_after_clause, 'x');
    alpha_before[0].timestamp = 99;
    alpha_after[0].timestamp = 99;
    zeta_before[0].timestamp = 99;
    zeta_after[0].timestamp = 99;

    try std.testing.expectEqualStrings("rename-a", transaction.transaction_id);
    try std.testing.expectEqual(@as(usize, 2), transaction.participants.len);
    try std.testing.expectEqualStrings("alpha", transaction.participants[0].memory);
    try std.testing.expectEqualStrings("zeta", transaction.participants[1].memory);
    try std.testing.expectEqual(@as(i64, 41), transaction.participants[0].before_image[0].timestamp);
    try std.testing.expectEqualStrings("fact(a).", transaction.participants[0].before_image[0].clause);
    try std.testing.expectEqualStrings("fact(b).", transaction.participants[0].after_image[0].clause);
    try std.testing.expectEqualStrings("rule(a).", transaction.participants[1].before_image[0].clause);
    try std.testing.expectEqualStrings("rule(b).", transaction.participants[1].after_image[0].clause);

    var apply = TransactionPlanResult{ .apply = transaction };
    apply.deinit(ownership_allocator.allocator());
    try std.testing.expectEqual(ownership_allocator.allocated_bytes, ownership_allocator.freed_bytes);

    var no_apply: TransactionPlanResult = .no_apply;
    no_apply.deinit(ownership_allocator.allocator());
    try std.testing.expectEqual(ownership_allocator.allocated_bytes, ownership_allocator.freed_bytes);

    const allocation_count = ownership_allocator.alloc_index;
    try std.testing.expect(allocation_count > 4);
    for (0..allocation_count) |failure_point| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure_point });
        try std.testing.expectError(
            error.OutOfMemory,
            AtomicMemoryTransaction.init(failing.allocator(), &transaction_id, &borrowed),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    var pending = RecoveryResult{ .pending_unavailable = .{
        .memory = try std.testing.allocator.dupe(u8, "offline"),
        .state = .prepared,
    } };
    pending.deinit(std.testing.allocator);

    var complete = RecoveryResult{ .complete = 7 };
    complete.deinit(std.testing.allocator);
}

test "atomic memory transaction refreshes stale participants before planning" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);

    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const before = try testDirectoryFootprint(tmp.dir);
    var probe = TestCallbackProbe{};
    var observed_generation: CoordinatorGeneration = 91;
    const result = try coordinator.run(&observed_generation, probe.transactionCallbacks());

    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), result.generation);
    try std.testing.expect(!result.applied);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), observed_generation);
    try std.testing.expectEqualStrings("rp", probe.events[0..probe.event_count]);
    try std.testing.expectEqual(@as(usize, 1), probe.refresh_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.plan_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.pending_calls);
    try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
}

test "atomic memory transaction inspects under lock without durable rename state" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);

    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const before = try testDirectoryFootprint(tmp.dir);
    var probe = TestCallbackProbe{};
    var observed_generation: CoordinatorGeneration = 73;
    const result = try coordinator.inspect(&observed_generation, probe.inspectionCallbacks());

    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), result.generation);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), observed_generation);
    try std.testing.expectEqualStrings("ri", probe.events[0..probe.event_count]);
    try std.testing.expectEqual(@as(usize, 1), probe.refresh_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.inspect_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.pending_calls);
    try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
}

test "atomic memory transaction stops when refresh fails" {
    inline for (.{ false, true }) |inspect_operation| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const data_dir = try testDataDir(&tmp, &path_buffer);

        const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
        defer coordinator.deinit();

        const before = try testDirectoryFootprint(tmp.dir);
        var probe = TestCallbackProbe{ .fail_refresh = true };
        var observed_generation: CoordinatorGeneration = 55;
        if (inspect_operation) {
            try std.testing.expectError(error.RefreshFailed, coordinator.inspect(&observed_generation, probe.inspectionCallbacks()));
        } else {
            try std.testing.expectError(error.RefreshFailed, coordinator.run(&observed_generation, probe.transactionCallbacks()));
        }

        try std.testing.expectEqual(@as(CoordinatorGeneration, 55), observed_generation);
        try std.testing.expectEqualStrings("r", probe.events[0..probe.event_count]);
        try std.testing.expectEqual(@as(usize, 1), probe.refresh_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.inspect_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.plan_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.pending_calls);
        try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());
    }
}

test "atomic memory transaction reports a failed planning callback" {
    inline for (.{ false, true }) |inspect_operation| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const data_dir = try testDataDir(&tmp, &path_buffer);

        const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
        defer coordinator.deinit();

        const before = try testDirectoryFootprint(tmp.dir);
        var probe = TestCallbackProbe{
            .fail_inspect = inspect_operation,
            .fail_plan = !inspect_operation,
        };
        var observed_generation: CoordinatorGeneration = 0;
        if (inspect_operation) {
            try std.testing.expectError(error.PlanningFailed, coordinator.inspect(&observed_generation, probe.inspectionCallbacks()));
            try std.testing.expectEqualStrings("i", probe.events[0..probe.event_count]);
            try std.testing.expectEqual(@as(usize, 1), probe.inspect_calls);
            try std.testing.expectEqual(@as(usize, 0), probe.plan_calls);
        } else {
            try std.testing.expectError(error.PlanningFailed, coordinator.run(&observed_generation, probe.transactionCallbacks()));
            try std.testing.expectEqualStrings("p", probe.events[0..probe.event_count]);
            try std.testing.expectEqual(@as(usize, 0), probe.inspect_calls);
            try std.testing.expectEqual(@as(usize, 1), probe.plan_calls);
        }

        try std.testing.expect(probe.partial_state_cleaned);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), observed_generation);
        try std.testing.expectEqual(@as(usize, 0), probe.refresh_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
        try std.testing.expectEqual(@as(usize, 0), probe.pending_calls);
        try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());
    }
}

test "atomic memory transaction recovers no pending work idempotently" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);

    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const before = try testDirectoryFootprint(tmp.dir);
    var probe = TestCallbackProbe{};
    var first = try coordinator.recoverPending(probe.recoveryCallbacks());
    defer first.deinit(std.testing.allocator);
    var second = try coordinator.recoverPending(probe.recoveryCallbacks());
    defer second.deinit(std.testing.allocator);

    switch (first) {
        .complete => |generation| try std.testing.expectEqual(@as(CoordinatorGeneration, 0), generation),
        .pending_unavailable => return error.TestUnexpectedResult,
    }
    switch (second) {
        .complete => |generation| try std.testing.expectEqual(@as(CoordinatorGeneration, 0), generation),
        .pending_unavailable => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
    try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());
}

test "atomic memory transaction preserves allocation failure while reading generation" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    try coordinator.writeGeneration(0);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    coordinator.allocator = failing.allocator();
    defer coordinator.allocator = std.testing.allocator;
    var context = TestApplyContext{ .allocator = std.testing.allocator };
    defer context.deinit();
    try std.testing.expectError(error.OutOfMemory, coordinator.recoverPending(context.recoveryCallbacks()));
}

test "atomic memory transaction reports lock acquisition failure before recovery" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const before = try testDirectoryFootprint(tmp.dir);
    coordinator.faults.fail_lock = true;
    var probe = TestCallbackProbe{};
    var inspected_generation: CoordinatorGeneration = 17;
    try std.testing.expectError(
        error.LockFailed,
        coordinator.inspect(&inspected_generation, probe.inspectionCallbacks()),
    );
    var run_generation: CoordinatorGeneration = 23;
    try std.testing.expectError(
        error.LockFailed,
        coordinator.run(&run_generation, probe.transactionCallbacks()),
    );
    try std.testing.expectError(error.LockFailed, coordinator.recoverPending(probe.recoveryCallbacks()));

    try std.testing.expectEqual(@as(CoordinatorGeneration, 17), inspected_generation);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 23), run_generation);
    try std.testing.expectEqual(@as(usize, 0), probe.resolve_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.pending_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.refresh_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.inspect_calls);
    try std.testing.expectEqual(@as(usize, 0), probe.plan_calls);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try coordinator.currentGeneration());
    try std.testing.expectEqual(before, try testDirectoryFootprint(tmp.dir));
}

test "atomic memory transaction rolls back every participant when flush fails" {
    inline for (.{
        TestRollbackBoundary.before_first_flush,
        TestRollbackBoundary.after_participant_flush,
        TestRollbackBoundary.before_commit_sync,
        TestRollbackBoundary.during_compensation,
    }) |boundary| try exerciseRollbackBoundary(boundary);
    try exercisePrepareOrMutationFailure(true);
    try exercisePrepareOrMutationFailure(false);
}

test "atomic memory transaction recovers prepared rename as before image" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("status(after).");
    var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer manager.deinit();
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();

    const before_image = [_]JournalEntry{
        .{ .timestamp = 20, .op = .retractall, .clause = "status(_)" },
        .{ .timestamp = 20, .op = .assert, .clause = "status(before)." },
    };
    const after_image = [_]JournalEntry{
        .{ .timestamp = 21, .op = .retractall, .clause = "status(_)" },
        .{ .timestamp = 21, .op = .assert, .clause = "status(after)." },
    };
    const participants = [_]TransactionParticipant{.{ .memory = "default", .before_image = &before_image, .after_image = &after_image }};
    var transaction = try testTransaction(std.testing.allocator, "prepared-boundary", &participants);
    defer transaction.deinit(std.testing.allocator);
    try coordinator.writeRecord(&transaction, .prepared, 1);

    var context = TestApplyContext{ .allocator = std.testing.allocator };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "default", .engine = engine, .manager = &manager };
    context.runtime_count = 1;
    var first = try coordinator.recoverPending(context.recoveryCallbacks());
    defer first.deinit(std.testing.allocator);
    var second = try coordinator.recoverPending(context.recoveryCallbacks());
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), first.complete);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), second.complete);
    try expectQueryCount(engine, "status(before).", 1);
    try expectQueryCount(engine, "status(after).", 0);
}

test "atomic memory transaction recovers committed rename as after image" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);

    const before_image = [_]JournalEntry{
        .{ .timestamp = 30, .op = .retractall, .clause = "phase(_)" },
        .{ .timestamp = 30, .op = .assert, .clause = "phase(before)." },
        .{ .timestamp = 30, .op = .retractall, .clause = "route(_,_)" },
        .{ .timestamp = 30, .op = .assert, .clause = "route(X,old) :- phase(X)." },
        .{ .timestamp = 30, .op = .retractall, .clause = "tms_justification(_,_)" },
        .{ .timestamp = 30, .op = .assert, .clause = "tms_justification(phase(before),support_before)." },
    };
    const after_image = [_]JournalEntry{
        .{ .timestamp = 31, .op = .retractall, .clause = "phase(_)" },
        .{ .timestamp = 31, .op = .assert, .clause = "phase(after)." },
        .{ .timestamp = 31, .op = .assert, .clause = "phase(after)." },
        .{ .timestamp = 31, .op = .retractall, .clause = "route(_,_)" },
        .{ .timestamp = 31, .op = .assert, .clause = "route(X,new) :- phase(X)." },
        .{ .timestamp = 31, .op = .assert, .clause = "route(X,backup) :- phase(X)." },
        .{ .timestamp = 31, .op = .retractall, .clause = "tms_justification(_,_)" },
        .{ .timestamp = 31, .op = .assert, .clause = "tms_justification(phase(after),support_primary)." },
        .{ .timestamp = 31, .op = .assert, .clause = "tms_justification(phase(after),support_secondary)." },
    };
    const participants = [_]TransactionParticipant{.{ .memory = "default", .before_image = &before_image, .after_image = &after_image }};

    {
        const engine = try Engine.init(.{}, std.testing.io);
        defer engine.deinit();
        try engine.assertFact("phase(before).");
        try engine.assertFact("route(X,old) :- phase(X).");
        try engine.assertFact("tms_justification(phase(before),support_before).");
        var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
        defer manager.deinit();
        const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
        defer coordinator.deinit();

        var context = TestApplyContext{
            .allocator = std.testing.allocator,
            .transaction = try testTransaction(std.testing.allocator, "", &participants),
        };
        defer context.deinit();
        context.runtimes[0] = .{ .memory = "default", .engine = engine, .manager = &manager };
        context.runtime_count = 1;
        var observed: CoordinatorGeneration = 0;
        coordinator.faults.fail_generation_write = true;
        const committed = try coordinator.run(&observed, context.transactionCallbacks());
        try std.testing.expect(committed.applied);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 1), committed.generation);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 1), try coordinator.currentGeneration());
        try expectQueryCount(engine, "phase(after).", 2);
        try expectQueryCount(engine, "tms_justification(phase(after),_).", 2);
        try expectQueryCount(engine, "findall(Y,'$clause'(route(_,Y),_),Ys),Ys=[new,backup].", 1);
    }

    const restarted = try Engine.init(.{}, std.testing.io);
    defer restarted.deinit();
    var reopened_manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer reopened_manager.deinit();
    try reopened_manager.restore(restarted);
    const reopened_coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer reopened_coordinator.deinit();
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), try reopened_coordinator.currentGeneration());
    try expectQueryCount(restarted, "phase(before).", 0);
    try expectQueryCount(restarted, "phase(after).", 2);
    try expectQueryCount(restarted, "tms_justification(phase(after),_).", 2);
    try expectQueryCount(restarted, "findall(Y,'$clause'(route(_,Y),_),Ys),Ys=[new,backup].", 1);

    var recovery_context = TestApplyContext{ .allocator = std.testing.allocator };
    defer recovery_context.deinit();
    recovery_context.runtimes[0] = .{ .memory = "default", .engine = restarted, .manager = &reopened_manager };
    recovery_context.runtime_count = 1;
    var first = try reopened_coordinator.recoverPending(recovery_context.recoveryCallbacks());
    defer first.deinit(std.testing.allocator);
    var second = try reopened_coordinator.recoverPending(recovery_context.recoveryCallbacks());
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), first.complete);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), second.complete);
    try expectQueryCount(restarted, "phase(after).", 2);
}

test "atomic memory transaction flushes participants in stable order under coordinator lock" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer manager.deinit();
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    const flags: std.posix.O = .{ .ACCMODE = .RDWR };
    const probe_fd = try std.posix.openat(coordinator.dir.handle, TransactionCoordinator.lock_name, flags, 0);
    defer _ = std.c.close(probe_fd);

    var lock_attempted: std.Io.Semaphore = .{};
    coordinator.faults.lock_attempt_signal = &lock_attempted;
    var overlap_shared = TestOverlapShared{};
    var first_context = TestOverlapContext{ .shared = &overlap_shared, .block_in_plan = true };
    var second_context = TestOverlapContext{ .shared = &overlap_shared, .block_in_plan = false };
    var first_run = TestConcurrentRun{ .coordinator = coordinator, .callback_context = &first_context };
    var second_run = TestConcurrentRun{ .coordinator = coordinator, .callback_context = &second_context };
    var first_thread = try std.Thread.spawn(.{}, TestConcurrentRun.execute, .{&first_run});
    var first_joined = false;
    errdefer {
        if (!first_joined) {
            overlap_shared.release_first_plan.post(std.testing.io);
            first_thread.join();
        }
    }
    lock_attempted.waitUncancelable(std.testing.io);
    overlap_shared.first_plan_entered.waitUncancelable(std.testing.io);
    var second_thread = try std.Thread.spawn(.{}, TestConcurrentRun.execute, .{&second_run});
    lock_attempted.waitUncancelable(std.testing.io);
    const calls_before_release = overlap_shared.plan_calls.load(.monotonic);
    overlap_shared.release_first_plan.post(std.testing.io);
    first_thread.join();
    second_thread.join();
    first_joined = true;
    coordinator.faults.lock_attempt_signal = null;
    try std.testing.expectEqual(@as(usize, 1), calls_before_release);
    try std.testing.expect(first_run.run_error == null);
    try std.testing.expect(second_run.run_error == null);
    try std.testing.expect(first_run.result.?.applied == false);
    try std.testing.expect(second_run.result.?.applied == false);
    try std.testing.expectEqual(@as(usize, 2), overlap_shared.plan_calls.load(.monotonic));

    const alpha_before = [_]JournalEntry{.{ .timestamp = 40, .op = .retractall, .clause = "alpha(_)" }};
    const alpha_image = [_]JournalEntry{
        .{ .timestamp = 40, .op = .retractall, .clause = "alpha(_)" },
        .{ .timestamp = 40, .op = .assert, .clause = "alpha(done)." },
    };
    const zeta_before = [_]JournalEntry{.{ .timestamp = 41, .op = .retractall, .clause = "zeta(_)" }};
    const zeta_image = [_]JournalEntry{
        .{ .timestamp = 41, .op = .retractall, .clause = "zeta(_)" },
        .{ .timestamp = 41, .op = .assert, .clause = "zeta(done)." },
    };
    const participants = [_]TransactionParticipant{
        .{ .memory = "zeta", .before_image = &zeta_before, .after_image = &zeta_image },
        .{ .memory = "alpha", .before_image = &alpha_before, .after_image = &alpha_image },
    };
    var context = TestApplyContext{
        .allocator = std.testing.allocator,
        .transaction = try testTransaction(std.testing.allocator, "stable-order", &participants),
        .lock_probe_fd = probe_fd,
    };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "alpha", .engine = engine, .manager = &manager };
    context.runtimes[1] = .{ .memory = "zeta", .engine = engine, .manager = &manager };
    context.runtime_count = 2;
    var observed: CoordinatorGeneration = 0;
    const result = try coordinator.run(&observed, context.transactionCallbacks());
    try std.testing.expect(result.applied);
    try std.testing.expect(context.observed_lock_held);
    try std.testing.expectEqualStrings("alpha", context.resolve_order[0][0..context.resolve_lengths[0]]);
    try std.testing.expectEqualStrings("zeta", context.resolve_order[1][0..context.resolve_lengths[1]]);
}

test "atomic memory transaction keeps recovery pending when a participant is unavailable" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "alpha", .default_dir);
    try tmp.dir.createDir(std.testing.io, "zeta", .default_dir);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var alpha_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var zeta_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const alpha_dir_len = try tmp.dir.realPathFile(std.testing.io, "alpha", &alpha_path_buffer);
    const alpha_dir = alpha_path_buffer[0..alpha_dir_len];
    const zeta_dir_len = try tmp.dir.realPathFile(std.testing.io, "zeta", &zeta_path_buffer);
    const zeta_dir = zeta_path_buffer[0..zeta_dir_len];
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    const alpha_before = [_]JournalEntry{
        .{ .timestamp = 50, .op = .retractall, .clause = "missing(_)" },
        .{ .timestamp = 50, .op = .assert, .clause = "missing(before)." },
    };
    const alpha_after = [_]JournalEntry{
        .{ .timestamp = 51, .op = .retractall, .clause = "missing(_)" },
        .{ .timestamp = 51, .op = .assert, .clause = "missing(after)." },
    };
    const zeta_before = [_]JournalEntry{
        .{ .timestamp = 50, .op = .retractall, .clause = "available(_)" },
        .{ .timestamp = 50, .op = .assert, .clause = "available(before)." },
    };
    const zeta_after = [_]JournalEntry{
        .{ .timestamp = 51, .op = .retractall, .clause = "available(_)" },
        .{ .timestamp = 51, .op = .assert, .clause = "available(after)." },
    };
    const participants = [_]TransactionParticipant{
        .{ .memory = "zeta", .before_image = &zeta_before, .after_image = &zeta_after },
        .{ .memory = "alpha", .before_image = &alpha_before, .after_image = &alpha_after },
    };
    var transaction = try testTransaction(std.testing.allocator, "offline-pending", &participants);
    defer transaction.deinit(std.testing.allocator);
    try coordinator.writeRecord(&transaction, .prepared, 1);
    const original = try coordinator.dir.readFileAlloc(std.testing.io, TransactionCoordinator.journal_name, std.testing.allocator, .unlimited);
    const original_fingerprint = TestBytesFingerprint.init(original);
    std.testing.allocator.free(original);

    const zeta_engine = try Engine.init(.{}, std.testing.io);
    defer zeta_engine.deinit();
    try zeta_engine.assertFact("available(after).");
    var zeta_manager = try PersistenceManager.init(std.testing.allocator, zeta_dir, zeta_dir, std.testing.io);
    defer zeta_manager.deinit();
    var context = TestApplyContext{ .allocator = std.testing.allocator };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "zeta", .engine = zeta_engine, .manager = &zeta_manager };
    context.runtime_count = 1;
    var observed_recovery_generation: CoordinatorGeneration = std.math.maxInt(CoordinatorGeneration);
    var pending = try coordinator.recoverPendingAndObserve(
        &observed_recovery_generation,
        context.recoveryCallbacks(),
    );
    defer pending.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("alpha", pending.pending_unavailable.memory);
    try std.testing.expectEqual(TransactionState.prepared, pending.pending_unavailable.state);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), observed_recovery_generation);
    try expectQueryCount(zeta_engine, "available(before).", 1);
    try expectQueryCount(zeta_engine, "available(after).", 0);
    var observed: CoordinatorGeneration = 0;
    var log_capture = try TestLogCapture.begin(tmp.dir);
    defer log_capture.deinit();
    try std.testing.expectError(error.RecoveryPending, coordinator.inspect(&observed, context.inspectionCallbacks()));
    try std.testing.expectError(error.RecoveryPending, coordinator.run(&observed, context.transactionCallbacks()));
    try std.testing.expectEqual(@as(usize, 0), try log_capture.finish());
    try std.testing.expectEqual(@as(usize, 2), context.pending_count);
    try std.testing.expectEqual(@as(usize, 0), context.inspect_count);
    try std.testing.expectEqual(@as(usize, 0), context.plan_count);
    const unchanged = try coordinator.dir.readFileAlloc(std.testing.io, TransactionCoordinator.journal_name, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqual(original_fingerprint, TestBytesFingerprint.init(unchanged));

    const alpha_engine = try Engine.init(.{}, std.testing.io);
    defer alpha_engine.deinit();
    try alpha_engine.assertFact("missing(after).");
    var alpha_manager = try PersistenceManager.init(std.testing.allocator, alpha_dir, alpha_dir, std.testing.io);
    defer alpha_manager.deinit();
    context.runtimes[1] = .{ .memory = "alpha", .engine = alpha_engine, .manager = &alpha_manager };
    context.runtime_count = 2;
    var complete = try coordinator.recoverPending(context.recoveryCallbacks());
    defer complete.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), complete.complete);
    try expectQueryCount(alpha_engine, "missing(before).", 1);
    try expectQueryCount(alpha_engine, "missing(after).", 0);
    try expectQueryCount(zeta_engine, "available(before).", 1);
    try expectQueryCount(zeta_engine, "available(after).", 0);

    var current_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer current_tmp.cleanup();
    var current_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current_data_dir = try testDataDir(&current_tmp, &current_path_buffer);
    const current_coordinator = try TransactionCoordinator.init(std.testing.allocator, current_data_dir, std.testing.io);
    defer current_coordinator.deinit();
    const current_participants = [_]TransactionParticipant{.{
        .memory = "offline",
        .before_image = &zeta_before,
        .after_image = &zeta_after,
    }};
    var current_context = TestApplyContext{
        .allocator = std.testing.allocator,
        .transaction = try testTransaction(std.testing.allocator, "current-plan-pending", &current_participants),
    };
    defer current_context.deinit();
    var current_observed: CoordinatorGeneration = 0;
    try std.testing.expectError(
        error.RecoveryPending,
        current_coordinator.run(&current_observed, current_context.transactionCallbacks()),
    );
    try std.testing.expect(current_context.transaction == null);
    try std.testing.expectEqual(@as(usize, 1), current_context.plan_count);
    try std.testing.expectEqual(@as(usize, 1), current_context.pending_count);
    try std.testing.expectEqualStrings("offline", current_context.pending_memory.?);
    try std.testing.expectEqual(TransactionState.prepared, current_context.pending_state.?);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), current_observed);
    const retained = try current_coordinator.dir.readFileAlloc(
        std.testing.io,
        TransactionCoordinator.journal_name,
        std.testing.allocator,
        .unlimited,
    );
    defer std.testing.allocator.free(retained);
    try std.testing.expect(std.mem.indexOf(u8, retained, "\"state\":\"prepared\"") != null);

    try std.testing.expectError(
        error.RecoveryPending,
        current_coordinator.run(&current_observed, current_context.transactionCallbacks()),
    );
    try std.testing.expectEqual(@as(usize, 1), current_context.plan_count);
    try std.testing.expectEqual(@as(usize, 2), current_context.pending_count);
}

test "atomic memory transaction rejects a malformed coordinator record" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    const malformed = "{\"version\":1,\"transaction_id\":\"bad\",\"state\":\"invalid\",\"generation\":1,\"participants\":[]}\n";
    try coordinator.atomicWrite(TransactionCoordinator.journal_temp_name, TransactionCoordinator.journal_name, malformed);
    var context = TestApplyContext{ .allocator = std.testing.allocator };
    defer context.deinit();
    try std.testing.expectError(error.CorruptRecord, coordinator.recoverPending(context.recoveryCallbacks()));
    var observed: CoordinatorGeneration = 0;
    try std.testing.expectError(error.CorruptRecord, coordinator.inspect(&observed, context.inspectionCallbacks()));
    try std.testing.expectError(error.CorruptRecord, coordinator.run(&observed, context.transactionCallbacks()));
    const preserved = try coordinator.dir.readFileAlloc(std.testing.io, TransactionCoordinator.journal_name, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(preserved);
    try std.testing.expectEqual(TestBytesFingerprint.init(malformed), TestBytesFingerprint.init(preserved));
    try std.testing.expectEqual(@as(usize, 0), context.resolve_count);
    try std.testing.expectEqual(@as(usize, 0), context.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), context.plan_count);

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("generation(stable).");
    var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer manager.deinit();
    const before_image = [_]JournalEntry{
        .{ .timestamp = 70, .op = .retractall, .clause = "generation(_)" },
        .{ .timestamp = 70, .op = .assert, .clause = "generation(stable)." },
    };
    const after_image = [_]JournalEntry{
        .{ .timestamp = 71, .op = .retractall, .clause = "generation(_)" },
        .{ .timestamp = 71, .op = .assert, .clause = "generation(regressed)." },
    };
    const participants = [_]TransactionParticipant{.{
        .memory = "default",
        .before_image = &before_image,
        .after_image = &after_image,
    }};
    var regressive = try testTransaction(std.testing.allocator, "regressive-generation", &participants);
    defer regressive.deinit(std.testing.allocator);
    try coordinator.writeGeneration(5);
    try coordinator.writeRecord(&regressive, .committed, 2);
    context.runtimes[0] = .{ .memory = "default", .engine = engine, .manager = &manager };
    context.runtime_count = 1;
    try std.testing.expectError(error.CorruptRecord, coordinator.recoverPending(context.recoveryCallbacks()));
    try std.testing.expectEqual(@as(usize, 0), context.resolve_count);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 5), try coordinator.readGeneration());
    try expectQueryCount(engine, "generation(stable).", 1);
    try expectQueryCount(engine, "generation(regressed).", 0);
}

const TestRecoveryFault = enum { materialization, record_sync };
const TestRecoveryEntryPoint = enum { direct, inspect, run };

fn exerciseRetryableRecovery(fault: TestRecoveryFault, entry_point: TestRecoveryEntryPoint) !void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_dir = try testDataDir(&tmp, &path_buffer);
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("retry(after).");
    var manager = try PersistenceManager.init(std.testing.allocator, data_dir, data_dir, std.testing.io);
    defer manager.deinit();
    const before_image = [_]JournalEntry{
        .{ .timestamp = 60, .op = .retractall, .clause = "retry(_)" },
        .{ .timestamp = 60, .op = .assert, .clause = "retry(before)." },
    };
    const after_image = [_]JournalEntry{
        .{ .timestamp = 61, .op = .retractall, .clause = "retry(_)" },
        .{ .timestamp = 61, .op = .assert, .clause = "retry(after)." },
    };
    const participants = [_]TransactionParticipant{.{ .memory = "default", .before_image = &before_image, .after_image = &after_image }};
    var context = TestApplyContext{ .allocator = std.testing.allocator };
    defer context.deinit();
    context.runtimes[0] = .{ .memory = "default", .engine = engine, .manager = &manager };
    context.runtime_count = 1;

    {
        const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
        defer coordinator.deinit();
        var transaction = try testTransaction(std.testing.allocator, "retry-recovery", &participants);
        defer transaction.deinit(std.testing.allocator);
        try coordinator.writeRecord(&transaction, .prepared, 1);
        const original = try coordinator.dir.readFileAlloc(std.testing.io, TransactionCoordinator.journal_name, std.testing.allocator, .unlimited);
        const original_fingerprint = TestBytesFingerprint.init(original);
        std.testing.allocator.free(original);

        switch (fault) {
            .materialization => coordinator.faults.fail_recovery_materialization = true,
            .record_sync => coordinator.faults.fail_recovery_record_sync = true,
        }
        var observed: CoordinatorGeneration = 0;
        switch (entry_point) {
            .direct => try std.testing.expectError(error.RecoveryFailed, coordinator.recoverPending(context.recoveryCallbacks())),
            .inspect => try std.testing.expectError(error.RecoveryFailed, coordinator.inspect(&observed, context.inspectionCallbacks())),
            .run => try std.testing.expectError(error.RecoveryFailed, coordinator.run(&observed, context.transactionCallbacks())),
        }
        const retained = try coordinator.dir.readFileAlloc(std.testing.io, TransactionCoordinator.journal_name, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(retained);
        try std.testing.expectEqual(original_fingerprint, TestBytesFingerprint.init(retained));
    }

    try std.testing.expectEqual(@as(usize, 0), context.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), context.inspect_count);
    try std.testing.expectEqual(@as(usize, 0), context.plan_count);

    const reopened = try TransactionCoordinator.init(std.testing.allocator, data_dir, std.testing.io);
    defer reopened.deinit();
    var first = try reopened.recoverPending(context.recoveryCallbacks());
    defer first.deinit(std.testing.allocator);
    var second = try reopened.recoverPending(context.recoveryCallbacks());
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), first.complete);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), second.complete);
    try expectQueryCount(engine, "retry(before).", 1);
    try expectQueryCount(engine, "retry(after).", 0);
}

test "atomic memory transaction retains retryable recovery on failure" {
    inline for (.{ TestRecoveryFault.materialization, TestRecoveryFault.record_sync }) |fault| {
        inline for (.{ TestRecoveryEntryPoint.direct, TestRecoveryEntryPoint.inspect, TestRecoveryEntryPoint.run }) |entry_point| {
            try exerciseRetryableRecovery(fault, entry_point);
        }
    }
}
