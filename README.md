# AM Notes

Local-first CLI and terminal note-taking app written in Zig and C11. Built so both humans and LLMs can organize, search, and refine structured notes over one shared data store. Semantic embedding and reranking run locally on CPU in C11 with no Python or external APIs, search performance improves automatically from user or agent corrections, and every nested topic node is indexed individually. Capturing granular editing data for future training or fine-tuning implementations.

```mermaid
flowchart LR
  UI["Raw-Mode TUI & CLI<br/>Humans + LLMs · src/gtext · src/gfind · src/cli"] --> Parser["Outline Grammar & Auto-Fix<br/>src/gtext/parser · autofix.zig"]
  Parser --> DB["SQLite WAL Entry & Log Store<br/>src/upa/sqlite · trace · snapshot"]
  Parser --> Nodes["Per-Node Topic Extraction<br/>outline.zig"]
  Nodes --> Enc["C11 ModernBERT Encoder / Reranker<br/>src/upa/encoder/native (GGML CPU)"]
  Enc --> Vec["SQLite Int8 Vector Index<br/>src/upa/vectors"]
  Vec --> Flow["Two-Stage Search & Auto-Learning Corrections<br/>src/flow/retrieval · corrections"]
  DB --> Hist["Granular Edit & Trace Store (WIP)<br/>handleEvent · trace · snapshot"]
```

---

## Standout Features

- **Runs local semantic embedding and reranking with zero Python, background servers, or external APIs**
  - [enc_forward.c](src/upa/encoder/native/enc_forward.c), [enc_tokenizer.c](src/upa/encoder/native/enc_tokenizer.c), [enc_unicode.c](src/upa/encoder/native/enc_unicode.c), [enc_package.c](src/upa/encoder/native/enc_package.c), [safetensors.c](src/upa/encoder/native/safetensors.c), and [encoder/g.zig](src/upa/encoder/g.zig) run ModernBERT embedder and cross-encoder reranker models directly on CPU in C11 on top of GGML. Per-token layers run in 256-token chunks so memory stays flat, global and local-window RoPE attention scores one row at a time over pthreads without allocating an N×N attention matrix, the last layer computes only the first token's row, and weights bind zero-copy to the SHA-256 verified package buffer. The C tokenizer reproduces Hugging Face NFC normalization and GPT-2 byte-level BPE using generated Unicode 16 tables ([gen_unicode_tables.zig](model-dev/unicode/gen_unicode_tables.zig)).
  - Shipping Python, PyTorch, or a background model daemon turns a fast terminal note tool into a heavy stack. Compiling a minimal C11 forward pass and tokenizer into the Zig binary keeps startup instant, holds memory flat on 8,192-token nodes, and loads models only on demand so regular editing never waits on ML weights.

- **Automatically improves search performance based on corrections**
  - [corrections.zig](src/flow/corrections.zig), [retrieval.zig](src/flow/retrieval.zig), and [correct_page.zig](src/gfind/correct_page.zig) learn automatically whenever a search is corrected from the TUI (`/correction`, `/confirm`) or CLI (`am find correct --id <id> -cn <path>`). The solver iterates over violated pairs, raising confirmed topics and lowering passed-over higher results until every correct topic scores at least `1.0` above each wrong one (ignoring near-duplicates at `0.985` similarity or higher). Each learned correction stores only query vectors, topic vectors, and margin amounts (no note IDs), gating future searches by query similarity (`0.80` to `0.90`) and topic closeness (`0.90` to `1.0`) while injecting up to 7 correction-recalled topics into the reranker pool beyond the top 43.
  - Hardcoded ID overrides break as soon as notes are reworded, split, or moved, and fine-tuning model weights on single feedback events is slow and unstable. Vector-space margin learning improves future searches right away across similar queries and edited notes while keeping every adjustment auditable in SQLite ([finds.zig](src/upa/sqlite/finds.zig)).

  ![Local C11 semantic search, hybrid score weighting, and automatic correction learning](docs/screenshots/01-local-search-and-learning.png)

- **Indexes every nested topic node as its own entry with custom hybrid score weighting**
  - [outline.zig](src/gtext/parser/outline.zig) splits each note into one self-contained text per nested topic node (`upa`) carrying its ancestor chain, and [vectors/g.zig](src/upa/vectors/g.zig) stores L2-normalized vectors in a separate derived SQLite index (`am.index.db`) packed as `int8` signed bytes plus one scale factor per row, keyed by `(gid, node)`, content SHA-256, and model `weights_sha256`. [retrieval.zig](src/flow/retrieval.zig) embeds only new or changed nodes, fetches the 43 nearest nodes by cosine similarity, scores them with the cross-encoder reranker, and ranks the top 7 using a weighted blend (`reranker + 30 × similarity + corrections`) with every score component inspectable via `am find -dg`.
  - Embedding an entire document blurs unrelated subtopics into one vector and forces full re-embedding after small edits, while blindly trusting raw reranker logits lets small local rerankers over-score narrow keyword traps. Indexing per node with content hashing keeps search sharp and incremental, blending embedder similarity with the reranker anchors ranking across both global semantics and fine-grained relevance, and isolating `am.index.db` from `am.db` lets you rebuild the index cleanly at any time.

- **Lets both humans and LLMs search, edit, and correct notes from one shared CLI and TUI**
  - [dispatch.zig](src/cli/dispatch.zig), [flow_retrieval.zig](src/cli/flow_retrieval.zig), [log.zig](src/cli/log.zig), [gfind/g.zig](src/gfind/g.zig), and [browse.zig](src/gfind/browse.zig) expose full parity between the interactive terminal UI and deterministic non-interactive CLI commands (`am project`, `am entry`, `am find`, `am find correct`, `am embed`, `am log`). Both interfaces share the same grammar validator, node-path addressing (`<gid>/<path>`), `--dry-run` checks, structured exit codes, and SQLite find and correction logs. In the TUI, `/corrections` splits findings above `===correct===` and confirmed nodes below (adding directly via `/correct` or walking projects and entries via `/browse` + `::correct`), while `::np` appends node paths to a nodepad file ready for CLI `-cn` flags.
  - Humans work best in a keyboard-driven interactive editor, while LLMs and scripts need predictable non-interactive commands, exact node addresses, and score diagnostics (`am find -dg`). Sharing one data model and correction loop lets a person and an AI assistant organize, search, and refine the same knowledge base together without conflicts.

  ![Interactive TUI /corrections screen showing search findings above ===correct=== and confirmed nodes below](docs/screenshots/02-tui-semantic-find.png)

- **Enforces clean outline structure while typing, with folding, scoping, and automatic undoable repair**
  - [lexer.zig](src/gtext/parser/lexer.zig), [structure.zig](src/gtext/parser/structure.zig), and [tree.zig](src/gtext/parser/tree.zig) enforce a three-type recursive grammar (`topic:`, `[sentence]`, `|connection|`) shared across both the CLI and TUI. [raw_mode.zig](src/gterminal/raw_mode.zig), [screen.zig](src/gterminal/screen.zig), [topRight/g.zig](src/upa/topRight/g.zig), and [folds.zig](src/gtext/folds.zig) build the entire TUI directly over POSIX termios and ANSI codes (no ncurses) with right-aligned indentation (8 columns per level), keystroke guards, subtree folding (`::no`/`::ni`) that auto-expands before adjacent edits, topic scoping (`::gi`/`::go`), a fixed 256 KB common-prefix/suffix diff undo pool ([undo.zig](src/upa/topRight/input/undo.zig)), and 5-minute Wyhash auto-repair timers ([autofix.zig](src/gtext/autofix.zig)) that fix invalid lines as normal `Ctrl+Z` steps.
  - Unstructured notes drift into inconsistent nesting that breaks node-level indexing and path-based CLI writes, while harsh validation errors interrupt fast thought capture. Soft real-time guards, delayed undoable auto-repair, and a grammar-aware terminal editor keep deep outlines valid and easy to navigate.

  ![Raw-mode right-aligned outline editor with ::vv delimiter coloring and ::no subtree folding](docs/screenshots/03-tui-outline-editor.png)

- **Captures granular edit and interaction history as structured data for future model training (work in progress)**
  - [handleEvent/g.zig](src/upa/handleEvent/g.zig), [gtext/events.zig](src/gtext/events.zig), [topRight/track.zig](src/upa/topRight/track.zig), [trace/g.zig](src/upa/trace/g.zig), [snapshot/g.zig](src/upa/snapshot/g.zig), and [sqlite/g.zig](src/upa/sqlite/g.zig) record session-anchored granular edit trajectories in WAL-mode SQLite, including keystroke-level edits, cursor movements, raw `key_trace` and `screen_trace` streams, optional hash-deduplicated 300×100 virtual terminal cell-grid snapshots, and full search and correction runs ([finds.zig](src/upa/sqlite/finds.zig), [embeds.zig](src/upa/sqlite/embeds.zig)).
  - Final saved notes lose the process of how thoughts were drafted, reorganized, and searched. Saving intermediate edits, terminal frames, and search corrections locally captures real human and agent editing trajectories for future training, though the downstream training side is still a work in progress.

  ![WAL-mode SQLite tables capturing granular edit events, key traces, and learned corrections](docs/screenshots/04-edit-history-sqlite.png)

---

## Build Notes

Third-party C/C++ build dependencies (SQLite 3 amalgamation and GGML 0.28.0 CPU source) are intentionally not vendored in this source repository. Pass their local paths to `zig build`:

```sh
zig build -Dsqlite-root=/path/to/sqlite3-amalgamation -Dggml-root=/path/to/ggml-0.28.0
zig build test -Dsqlite-root=/path/to/sqlite3-amalgamation -Dggml-root=/path/to/ggml-0.28.0
```
