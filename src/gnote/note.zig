//! Opening an entry's note.

const gterminal = @import("gterminal");
const gtext = @import("gtext");
const sqlite = @import("sqlite");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

/// Open the note of `gid` under the header `title`, and save it on the way
/// out. `correct` is the `::correct` sink while a find is corrected.
pub fn open(screen: *Screen, term: *Terminal, gid: []const u8, title: []const u8, info_dir: []const u8, correct: ?gtext.Correct) !void {
    try screen.clear();
    try screen.moveTo(1, 1);
    _ = try gtext.run(screen, term, gid, title, info_dir, correct);
    // Checkpoint after leaving gtext to ensure data is persisted
    sqlite.checkpointDb();
}
