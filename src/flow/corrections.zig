//! How a confirmed correction changes later finds.
//!
//! A find is corrected in the TUI: of the results it showed, some are taken
//! as correct, others are added from elsewhere, and the list is confirmed.
//! The next `am find` learns from every confirmed find it has not
//! learned yet (`learn`), and every find applies what was learned (`parts`).
//!
//! What is learned from one confirmed find:
//!
//!   correct topics   the topics of the confirmed list
//!   wrong topics     the results shown that were not taken and stood above
//!                    a correct topic. A correct topic that was not among
//!                    the results counts as below all of them. A result that
//!                    is nearly a copy of a correct topic (`NEAR_COPY`) is
//!                    not counted as wrong.
//!   amounts          how far each topic's final score has to move so that,
//!                    for the corrected string, every correct topic ends at
//!                    least `MARGIN` above each wrong topic that stood above
//!                    it: the pair furthest from that is taken, and the
//!                    correct topic is raised and the wrong one lowered by
//!                    half the shortfall each, until no pair is short
//!                    (`size`). The scores used are those of the find as it
//!                    would run now, corrections learned earlier included.
//!
//! Kept per correction: the vector of the string, and for each topic its
//! role, its amount and its vector as it was then. Nothing names an entry,
//! so a topic that is later edited, moved, renamed or deleted needs no
//! handling: the correction acts on whatever is close to those vectors.
//!
//! How a later find uses a correction:
//!
//!   weight       from the similarity of its string to the corrected string:
//!                0 up to `QUERY_GATE_FROM`, 1 from `QUERY_GATE_FULL`, a
//!                straight line between (`queryWeight`). At 0 the correction
//!                is not used.
//!   closeness    of a topic to a topic of the correction, from the
//!                similarity of their vectors: 0 up to `TOPIC_GATE_FROM`,
//!                1 at 1, a straight line between (`closeness`).
//!   boost        the largest amount x closeness over the correct topics,
//!                times (1 - closeness to the nearest wrong topic)
//!   penalty      the largest amount x closeness over the wrong topics,
//!                times (1 - closeness to the nearest correct topic)
//!   added        weight x (boost - penalty), added to the topic's final
//!                score. What several corrections add is summed.
//!
//! So a wrong topic takes no boost from its own correction and a correct
//! topic no penalty, and a topic far from all of them is left alone.

const std = @import("std");
const view = @import("retrieval_view.zig");
const retrieval = @import("retrieval.zig");

/// Similarity between two search strings up to which a correction made for
/// one is not used for the other.
pub const QUERY_GATE_FROM: f32 = 0.80;
/// Similarity from which it is used in full.
pub const QUERY_GATE_FULL: f32 = 0.90;
/// Similarity between two topics up to which a correction of one does not
/// reach the other.
pub const TOPIC_GATE_FROM: f32 = 0.90;
/// Similarity from which a passed-over result is a copy of a correct topic
/// and not a wrong one.
pub const NEAR_COPY: f32 = 0.985;
/// How far above a wrong topic a correct topic ends, in final score, for the
/// corrected string.
pub const MARGIN: f32 = 1.0;
/// The most topics a find adds to those sent to the reranker because they
/// are close to a correct topic of a correction it uses.
pub const EXTRA_TOPICS: usize = 7;

/// The sizing stops after this many rounds whatever is left.
const SIZING_ROUNDS = 500;
/// A pair short by no more than this is not short.
const SIZING_TOLERANCE: f32 = 0.0001;

/// 0 up to `from`, 1 from `full`, a straight line between. Not a number: 0.
fn ramp(value: f32, from: f32, full: f32) f32 {
    if (!(value > from)) return 0;
    if (value >= full) return 1;
    return (value - from) / (full - from);
}

/// How much of a correction a find uses, from the similarity of its string
/// to the corrected string.
pub fn queryWeight(similarity: f32) f32 {
    return ramp(similarity, QUERY_GATE_FROM, QUERY_GATE_FULL);
}

/// How close a topic is to a topic of a correction, from the similarity of
/// their vectors.
pub fn closeness(similarity: f32) f32 {
    return ramp(similarity, TOPIC_GATE_FROM, 1.0);
}

/// Cosine similarity; 0 for vectors of different lengths, empty or all zero.
pub fn cosine(a: []const f32, b: []const f32) f32 {
    if (a.len != b.len or a.len == 0) return 0;
    var dot: f64 = 0;
    var aa: f64 = 0;
    var bb: f64 = 0;
    for (a, b) |x, y| {
        dot += @as(f64, x) * @as(f64, y);
        aa += @as(f64, x) * @as(f64, x);
        bb += @as(f64, y) * @as(f64, y);
    }
    if (!(aa > 0) or !(bb > 0)) return 0;
    const value = dot / (@sqrt(aa) * @sqrt(bb));
    if (!std.math.isFinite(value)) return 0;
    return @floatCast(value);
}

/// What one correction, used in full, does to one topic.
pub const Parts = struct {
    boost: f32 = 0,
    penalty: f32 = 0,

    /// What is added to the topic's final score at weight 1.
    pub fn net(self: Parts) f32 {
        return self.boost - self.penalty;
    }
};

/// What a correction with these topics does to a topic that is `close[i]`
/// to `topics[i]`.
pub fn parts(topics: []const view.LearnedTopic, close: []const f32) Parts {
    var strongest_boost: f32 = 0;
    var strongest_penalty: f32 = 0;
    var near_correct: f32 = 0;
    var near_wrong: f32 = 0;
    for (topics, close) |topic, near| {
        switch (topic.role) {
            .correct => {
                near_correct = @max(near_correct, near);
                strongest_boost = @max(strongest_boost, topic.amount * near);
            },
            .wrong => {
                near_wrong = @max(near_wrong, near);
                strongest_penalty = @max(strongest_penalty, topic.amount * near);
            },
        }
    }
    return .{
        .boost = strongest_boost * (1 - near_wrong),
        .penalty = strongest_penalty * (1 - near_correct),
    };
}

/// Topic `correct` has to end at least `MARGIN` above topic `wrong`.
pub const Pair = struct {
    correct: usize,
    wrong: usize,
};

/// The amount of each topic of a new correction. `scores[i]` is topic i's
/// final score for the corrected string before this correction, `close[i][j]`
/// how close topic i is to topic j. The result belongs to `arena`.
pub fn size(
    arena: std.mem.Allocator,
    roles: []const view.TopicRole,
    scores: []const f32,
    close: []const []const f32,
    pairs: []const Pair,
) ![]f32 {
    const topics = try arena.alloc(view.LearnedTopic, roles.len);
    for (roles, topics) |role, *topic| topic.* = .{ .role = role, .amount = 0, .vector = &.{} };
    const now = try arena.alloc(f32, roles.len);

    var round: usize = 0;
    while (round < SIZING_ROUNDS) : (round += 1) {
        for (now, scores, close) |*score, before, near| score.* = before + parts(topics, near).net();

        var short: f32 = SIZING_TOLERANCE;
        var worst: ?Pair = null;
        for (pairs) |pair| {
            const by = now[pair.wrong] + MARGIN - now[pair.correct];
            if (by > short) {
                short = by;
                worst = pair;
            }
        }
        const furthest = worst orelse break;
        topics[furthest.correct].amount += short / 2;
        topics[furthest.wrong].amount += short / 2;
    }

    const amounts = try arena.alloc(f32, roles.len);
    for (topics, amounts) |topic, *amount| amount.* = topic.amount;
    return amounts;
}

/// The models a correction is learned with.
pub const Models = struct {
    embedder: view.Embedder,
    reranker: view.Reranker,
    /// Set from outside to stop between two texts.
    stop: ?*const std.atomic.Value(bool) = null,
};

/// A topic of the correction being learned.
const Involved = struct {
    role: view.TopicRole,
    /// What the models read for it.
    text: []const u8,
    /// Its place among the results shown, counted from 0; the number of
    /// results for a correct topic that was not among them.
    place: usize,
    vector: []f32 = &.{},
};

/// Learn from one confirmed find. `earlier` are the corrections learned
/// before it, which the scores it is sized on include. A confirmed find that
/// gives nothing to move (no result was passed over above a correct topic)
/// is learned as a correction that changes nothing. Everything returned
/// belongs to `arena`.
pub fn learn(
    arena: std.mem.Allocator,
    models: Models,
    confirmed: view.ConfirmedFind,
    earlier: []const view.LearnedCorrection,
) !view.LearnedCorrection {
    const nothing = view.LearnedCorrection{
        .find_id = confirmed.find_id,
        .query = confirmed.query,
        .query_vector = &.{},
        .topics = &.{},
    };

    // The correct topics, then the results passed over above one of them.
    var involved = std.ArrayList(Involved).init(arena);
    for (confirmed.correct) |copy| {
        const text = (try textOf(arena, copy)) orelse continue;
        try involved.append(.{
            .role = .correct,
            .text = text,
            .place = placeAmong(confirmed.shown, copy) orelse confirmed.shown.len,
        });
    }
    const correct_count = involved.items.len;
    if (correct_count == 0) return nothing;

    var lowest_correct: usize = 0;
    for (involved.items) |topic| lowest_correct = @max(lowest_correct, topic.place);
    for (confirmed.shown, 0..) |copy, place| {
        if (place >= lowest_correct) break;
        if (placeAmong(confirmed.correct, copy) != null) continue;
        const text = (try textOf(arena, copy)) orelse continue;
        try involved.append(.{ .role = .wrong, .text = text, .place = place });
    }
    if (involved.items.len == correct_count) return nothing;

    const query_vector = try unitVector(arena, models, confirmed.query, .query);
    for (involved.items) |*topic| topic.vector = try unitVector(arena, models, topic.text, .entry);

    // A result that is nearly a copy of a correct topic is not wrong.
    var kept = std.ArrayList(Involved).init(arena);
    try kept.appendSlice(involved.items[0..correct_count]);
    for (involved.items[correct_count..]) |topic| {
        var copy_of_correct = false;
        for (involved.items[0..correct_count]) |correct| {
            if (cosine(topic.vector, correct.vector) >= NEAR_COPY) copy_of_correct = true;
        }
        if (!copy_of_correct) try kept.append(topic);
    }
    const topics = kept.items;

    var pairs = std.ArrayList(Pair).init(arena);
    for (topics[0..correct_count], 0..) |correct, c| {
        for (topics[correct_count..], correct_count..) |wrong, w| {
            if (wrong.place < correct.place) try pairs.append(.{ .correct = c, .wrong = w });
        }
    }
    if (pairs.items.len == 0) return nothing;

    // Each topic's final score for the corrected string, as a find run now
    // would give it.
    const texts = try arena.alloc([]const u8, topics.len);
    for (topics, texts) |topic, *text| text.* = topic.text;
    const rerank_scores = try models.reranker.score(arena, confirmed.query, texts);
    if (rerank_scores.len != topics.len) return view.Error.InferenceFailed;

    const roles = try arena.alloc(view.TopicRole, topics.len);
    const scores = try arena.alloc(f32, topics.len);
    const close = try arena.alloc([]const f32, topics.len);
    for (topics, 0..) |topic, i| {
        if (!std.math.isFinite(rerank_scores[i])) return view.Error.InferenceFailed;
        roles[i] = topic.role;
        scores[i] = rerank_scores[i] +
            retrieval.SIMILARITY_WEIGHT * cosine(query_vector, topic.vector) +
            try addedByEarlier(arena, earlier, query_vector, topic.vector);
        const row = try arena.alloc(f32, topics.len);
        for (topics, row) |other, *near| near.* = closeness(cosine(topic.vector, other.vector));
        close[i] = row;
    }

    const amounts = try size(arena, roles, scores, close, pairs.items);
    const learned = try arena.alloc(view.LearnedTopic, topics.len);
    for (topics, amounts, learned) |topic, amount, *out| {
        out.* = .{ .role = topic.role, .amount = amount, .vector = topic.vector };
    }
    return .{
        .find_id = confirmed.find_id,
        .query = confirmed.query,
        .query_vector = query_vector,
        .topics = learned,
    };
}

/// What the corrections learned earlier add to the final score of a topic
/// with vector `topic_vector`, for a string with vector `query_vector`.
fn addedByEarlier(
    arena: std.mem.Allocator,
    earlier: []const view.LearnedCorrection,
    query_vector: []const f32,
    topic_vector: []const f32,
) !f32 {
    var added: f32 = 0;
    for (earlier) |correction| {
        if (correction.topics.len == 0) continue;
        const weight = queryWeight(cosine(query_vector, correction.query_vector));
        if (weight == 0) continue;
        const close = try arena.alloc(f32, correction.topics.len);
        for (correction.topics, close) |topic, *near| near.* = closeness(cosine(topic_vector, topic.vector));
        added += weight * parts(correction.topics, close).net();
    }
    return added;
}

/// The vector of `text`, scaled to unit length.
fn unitVector(arena: std.mem.Allocator, models: Models, text: []const u8, role: view.Role) ![]f32 {
    if (models.stop) |stop| {
        if (stop.load(.seq_cst)) return view.Error.Interrupted;
    }
    const embedding = try models.embedder.embed(arena, text, role);
    var sum_squares: f64 = 0;
    for (embedding.values) |x| sum_squares += @as(f64, x) * @as(f64, x);
    const norm = @sqrt(sum_squares);
    if (!(norm > 0) or !std.math.isFinite(norm)) return view.Error.InferenceFailed;
    for (embedding.values) |*x| x.* = @floatCast(@as(f64, x.*) / norm);
    return embedding.values;
}

/// What the models read for a copied topic: the text of that topic among
/// the texts its copied lines make. Null when the copy holds no such topic.
fn textOf(arena: std.mem.Allocator, copy: view.TopicCopy) !?[]const u8 {
    for (try retrieval.nodeTexts(arena, copy.title, copy.excerpt)) |node_text| {
        if (std.mem.eql(u8, node_text.path, copy.path)) return node_text.text;
    }
    return null;
}

/// The place of the same topic (same entry, same place among its topics,
/// same path) among `copies`.
fn placeAmong(copies: []const view.TopicCopy, wanted: view.TopicCopy) ?usize {
    for (copies, 0..) |copy, place| {
        if (copy.node == wanted.node and
            std.mem.eql(u8, copy.gid, wanted.gid) and
            std.mem.eql(u8, copy.path, wanted.path)) return place;
    }
    return null;
}

// ============================================================================
// Tests (no models, no database)
// ============================================================================

const testing = std.testing;

test "a correction is not used up to 0.80, used in full from 0.90, a straight line between" {
    try testing.expectEqual(@as(f32, 0), queryWeight(0.5));
    try testing.expectEqual(@as(f32, 0), queryWeight(0.80));
    try testing.expectApproxEqAbs(@as(f32, 0.5), queryWeight(0.85), 0.0001);
    try testing.expectEqual(@as(f32, 1), queryWeight(0.90));
    try testing.expectEqual(@as(f32, 1), queryWeight(1.0));
    try testing.expectEqual(@as(f32, 0), queryWeight(std.math.nan(f32)));
}

test "a topic is reached from similarity 0.90, fully at 1" {
    try testing.expectEqual(@as(f32, 0), closeness(0.90));
    try testing.expectApproxEqAbs(@as(f32, 0.5), closeness(0.95), 0.0001);
    try testing.expectEqual(@as(f32, 1), closeness(1.0));
}

test "cosine of equal directions is 1, of vectors that cannot be compared 0" {
    try testing.expectApproxEqAbs(@as(f32, 1), cosine(&[_]f32{ 1, 2, 3 }, &[_]f32{ 2, 4, 6 }), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0), cosine(&[_]f32{ 1, 0 }, &[_]f32{ 0, 1 }), 0.0001);
    try testing.expectEqual(@as(f32, 0), cosine(&[_]f32{ 1, 2 }, &[_]f32{ 1, 2, 3 }));
    try testing.expectEqual(@as(f32, 0), cosine(&[_]f32{}, &[_]f32{}));
    try testing.expectEqual(@as(f32, 0), cosine(&[_]f32{ 0, 0 }, &[_]f32{ 1, 1 }));
}

test "a correct topic is boosted, a wrong one lowered, and each fades towards the other" {
    const topics = [_]view.LearnedTopic{
        .{ .role = .correct, .amount = 2, .vector = &.{} },
        .{ .role = .wrong, .amount = 3, .vector = &.{} },
    };
    // The correct topic itself, far from the wrong one.
    const at_correct = parts(&topics, &[_]f32{ 1, 0 });
    try testing.expectEqual(@as(f32, 2), at_correct.boost);
    try testing.expectEqual(@as(f32, 0), at_correct.penalty);
    try testing.expectEqual(@as(f32, 2), at_correct.net());

    // The wrong topic itself, half as close to the correct one: no boost.
    const at_wrong = parts(&topics, &[_]f32{ 0.5, 1 });
    try testing.expectEqual(@as(f32, 0), at_wrong.boost);
    try testing.expectApproxEqAbs(@as(f32, 1.5), at_wrong.penalty, 0.0001);

    // A topic far from both is left alone.
    const elsewhere = parts(&topics, &[_]f32{ 0, 0 });
    try testing.expectEqual(@as(f32, 0), elsewhere.net());
}

test "sizing moves a correct topic and the wrong one above it by half the shortfall each" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The wrong topic scores 10, the correct one 8; they are not close.
    const roles = [_]view.TopicRole{ .correct, .wrong };
    const scores = [_]f32{ 8, 10 };
    const close = [_][]const f32{ &.{ 1, 0 }, &.{ 0, 1 } };
    const pairs = [_]Pair{.{ .correct = 0, .wrong = 1 }};
    const amounts = try size(arena, &roles, &scores, &close, &pairs);
    // Short by 10 + 1 - 8 = 3: 1.5 each, so 9.5 against 8.5.
    try testing.expectApproxEqAbs(@as(f32, 1.5), amounts[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.5), amounts[1], 0.001);
}

test "sizing leaves alone a pair that already stands a margin apart" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const roles = [_]view.TopicRole{ .correct, .wrong };
    const scores = [_]f32{ 12, 10 };
    const close = [_][]const f32{ &.{ 1, 0 }, &.{ 0, 1 } };
    const pairs = [_]Pair{.{ .correct = 0, .wrong = 1 }};
    const amounts = try size(arena_state.allocator(), &roles, &scores, &close, &pairs);
    try testing.expectEqual(@as(f32, 0), amounts[0]);
    try testing.expectEqual(@as(f32, 0), amounts[1]);
}

test "sizing two wrong topics ends the correct one a margin above both" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const roles = [_]view.TopicRole{ .correct, .wrong, .wrong };
    const scores = [_]f32{ 8, 10, 9.5 };
    const close = [_][]const f32{ &.{ 1, 0, 0 }, &.{ 0, 1, 0 }, &.{ 0, 0, 1 } };
    const pairs = [_]Pair{ .{ .correct = 0, .wrong = 1 }, .{ .correct = 0, .wrong = 2 } };
    const amounts = try size(arena_state.allocator(), &roles, &scores, &close, &pairs);
    const correct_now = scores[0] + amounts[0];
    try testing.expect(correct_now + 0.001 >= scores[1] - amounts[1] + MARGIN);
    try testing.expect(correct_now + 0.001 >= scores[2] - amounts[2] + MARGIN);
}

test "the same topic is the same entry, place and path" {
    const copies = [_]view.TopicCopy{
        .{ .gid = "g1", .node = 0, .path = "a:", .title = "t", .excerpt = "a:" },
        .{ .gid = "g2", .node = 1, .path = "b:", .title = "t", .excerpt = "b:" },
    };
    try testing.expectEqual(@as(?usize, 1), placeAmong(&copies, .{ .gid = "g2", .node = 1, .path = "b:", .title = "other", .excerpt = "" }));
    try testing.expectEqual(@as(?usize, null), placeAmong(&copies, .{ .gid = "g2", .node = 0, .path = "b:", .title = "t", .excerpt = "" }));
    try testing.expectEqual(@as(?usize, null), placeAmong(&copies, .{ .gid = "g3", .node = 0, .path = "a:", .title = "t", .excerpt = "" }));
}

test "the text of a copied topic is what the models read for it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try textOf(arena, .{
        .gid = "g1",
        .node = 1,
        .path = "cause:/|see|/cassette:",
        .title = "bike chain",
        .excerpt = "cause:\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]",
    });
    try testing.expectEqualStrings("# bike chain\n\n## cause\n- see\n  - cassette\n    - worn teeth", text.?);

    // A copy whose lines do not hold the topic it names has no text.
    const none = try textOf(arena, .{ .gid = "g1", .node = 0, .path = "fix:", .title = "bike chain", .excerpt = "cause:" });
    try testing.expect(none == null);
}
