//! The fixed texts of the find screens. Messages go on the shared message
//! line (second row from the bottom, right-aligned).

/// Header of the page where the search string is typed (shown as `find|`).
pub const FIND_HEADER = "find";
/// Header of the results list and of the findings view after `/confirm`.
pub const RESULTS_HEADER = "results";
/// Header of the corrections page.
pub const CORRECTIONS_HEADER = "corrections";
/// Header of the list `/corrections` opens.
pub const RECENT_HEADER = "recent finds";

/// `/corrections` with no find recorded yet.
pub const NO_FINDS = "no findings yet: /find records one";
/// Enter on a find that did not finish (it has no results to correct).
pub const FIND_NOT_DONE = "this find did not finish; it has nothing to correct";

/// The line between the findings and the correct list.
pub const SEPARATOR = "===correct===";

/// While a search runs.
pub const EMBEDDING = "embedding\u{2026}";
pub const SEARCHING = "searching\u{2026}";
/// Enter while a search runs.
pub const WAIT = "wait until the current find is done";
/// A search that returned nothing.
pub const NO_RESULTS = "no results";
/// A search that failed without saying why.
pub const SEARCH_FAILED = "the search failed";
/// The search process could not be started.
pub const SEARCH_NOT_STARTED = "the search could not be started";

/// `/correction` after the corrections were confirmed.
pub const NO_MORE_CORRECTIONS = "confirmed; /corrections in a menu changes them";

/// Corrections page.
pub const CHOOSE_FINDING = "/correct works on a finding";
pub const CHOOSE_CORRECT_ITEM = "works only on the correct list";
pub const ALREADY_IN_LIST = "already in the list";
pub const LIST_EMPTY = "the correct list is empty";
pub const CONFIRM_QUESTION = "confirm the corrections? g/n";
pub const LEAVE_QUESTION = "leave without saving the corrections? g/n";
pub const ENTRY_DELETED = "the entry was deleted";

/// `::correct` in a note.
pub const NODE_SELECTED = "node selected";
pub const NODE_REPLACED = "node replaced";
pub const NOT_ON_A_NODE = "the cursor is not on a node";
