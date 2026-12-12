import Foundation

/// The one check for display labels a herdr host hands out: folder names (owner folders, the
/// folder of a guest invite or hello), machine labels, owner and agent names.
///
/// herdr's own folder-name contract (`persist/agent_groups.rs` `check_name`) is: not blank
/// once trimmed, at most `MAX_NAME_CHARS` Unicode scalar values (Rust `char`s). The app adds
/// one rule for display safety: no actual control character (general category Cc, Rust
/// `char::is_control`). Format characters (Cf) stay allowed, because emoji are built from them:
/// the zero-width joiner U+200D in "👩‍💻", tag characters in subdivision flags; so do variation
/// selectors (U+FE0F). Foundation's `CharacterSet.controlCharacters` is Cc plus Cf and must not
/// be used for labels: it rejects every joined emoji.
public enum DisplayLabel {
    /// True when `value` contains an actual control character (Cc): C0, DEL and C1.
    public static func containsControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// `raw` trimmed of surrounding whitespace, when it is a valid label: not blank, at most
    /// `maxScalars` Unicode scalars after trimming (herdr counts `char`s, not graphemes), and
    /// without control characters. Nil otherwise.
    public static func validated(_ raw: String, maxScalars: Int) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= maxScalars,
              !containsControl(raw) else { return nil }
        return trimmed
    }
}
