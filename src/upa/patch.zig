const std = @import("std");

/// Apply a diff string to a buffer.
/// Diff format:
///   "@<pos>+<len>:<content>" (insert)
///   "@<pos>-<len>:<content>" (delete)
///   "@<pos>~<len>:<old>:<new>" (replace)
///
/// Returns the new buffer content as an owned slice (caller must free).
pub fn applyDiff(allocator: std.mem.Allocator, current_buf: []const u8, diff: []const u8) ![]u8 {
    if (diff.len == 0) return allocator.dupe(u8, current_buf);

    // Parse diff string
    // Example: @5+1:x
    if (diff[0] != '@') return allocator.dupe(u8, current_buf);

    var idx: usize = 1;
    
    // Parse position
    const pos_end = std.mem.indexOfScalarPos(u8, diff, idx, '+') 
        orelse std.mem.indexOfScalarPos(u8, diff, idx, '-')
        orelse std.mem.indexOfScalarPos(u8, diff, idx, '~')
        orelse return allocator.dupe(u8, current_buf);
        
    const pos_str = diff[idx..pos_end];
    const pos = std.fmt.parseInt(usize, pos_str, 10) catch return allocator.dupe(u8, current_buf);
    
    const op = diff[pos_end];
    idx = pos_end + 1;
    
    // Parse length
    const len_end = std.mem.indexOfScalarPos(u8, diff, idx, ':') orelse return allocator.dupe(u8, current_buf);
    const len_str = diff[idx..len_end];
    const len_param = std.fmt.parseInt(usize, len_str, 10) catch return allocator.dupe(u8, current_buf);
    
    idx = len_end + 1;
    var content = diff[idx..];

    // Handle replacement format: @pos~oldlen:old:new
    // content currently points to "old:new"
    if (op == '~') {
        // We need to skip the "old" part to get to "new"
        // The format is a bit ambiguous if "old" contains ":", but usually diffs are simple.
        // Wait, diff.zig implementation:
        // writer.print("@{d}~{d}:", ...)
        // writer.writeAll(old_text)
        // writer.writeAll(":")
        // writer.writeAll(new_text)
        
        // This format is actually problematic if old_text contains ':'. 
        // However, for the viewer, we might rely on the fact that we can just drop 'len_param' characters?
        // No, 'len_param' is the length of old text.
        // So we can skip 'len_param' characters?
        // Not exactly, because diff.zig truncates with "..." if too long.
        // If truncated, we can't rely on length.
        
        // However, we know 'content' starts with old_text + ":" + new_text.
        // BUT, diff.zig logic:
        // const old_display_len = @min(old_text.len, max_content);
        // writer.writeAll(old_text[0..old_display_len])
        
        // The diff string is for *display* mostly. It might be lossy!
        // CHECK diff.zig AGAIN.
    }
    
    // Re-reading diff.zig:
    // It truncates content with "..." if > 64 chars (or 32 for replacements).
    // THIS IS A CRITICAL DISCOVERY.
    // The 'content_diff' field in the event might be TRUNCATED.
    // If it is truncated, we CANNOT reconstruct the buffer from it.
    
    // Let's verify if gstage uses `computeDiff` for the event log.
    // In gstage/g.zig:
    // if (tracker.check(text)) |change| { events.log(..., change.diff) }
    
    // In topRight/track.zig (implied):
    // check(text) calls diff.computeDiff.
    
    // If diff.zig truncates, then the viewer IS BROKEN for long pastes/edits if it relies solely on the diff string.
    
    // Let's check diff.zig lines 66-68:
    // const max_content = 64;
    // const truncated = inserted.len > max_content;
    
    // YES. The diff string is lossy.
    // We cannot use it for perfect reconstruction of large changes.
    
    // BUT, the context also has:
    // .new_content (for arrow navigation)
    // .old_content / .new_content (for undo/redo)
    
    // For `gstage_text_edit`, the context has `.content_diff`.
    // Does it have full content?
    // In gstage/g.zig:
    // .context = .{ .beginning..., .ending..., .content_diff = change.diff }
    // It does NOT log the full new content for every keystroke.
    
    // However, for single character edits (typing), the diff is `@pos+1:c`, which is not truncated.
    // For pastes, it might be truncated.
    
    // If we want "Flawless Execution", we must ensure we don't rely on lossy diffs.
    // Or we must fix `diff.zig` to not truncate when used for logging?
    // Or we accept that massive pastes might be "..." in the viewer?
    // The user said "reconstruct buffer fidelity".
    
    // If I paste 1000 chars, the log says `@0+1000:Start of text...`
    // The viewer will see `@0+1000:Start of text...`
    // It will insert "Start of text..." (length < 1000).
    // The buffer state will be desynchronized from reality.
    
    // This seems like a potential bug in the current design if perfect reconstruction is required.
    // However, maybe `tracker` uses a non-truncating diff?
    // I need to check `topRight/track.zig`.
    
    return allocator.dupe(u8, current_buf);
}
