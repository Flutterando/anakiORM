//! Cypher scripts, as the embedded graph connectors (Ladybug, Grafeo) take
//! them: several statements in one text, separated by `;`.
//!
//! Both engines read the same lexical rules here: strings in single or
//! double quotes with backslash escapes, names in backticks, `//` and
//! `/* */` comments.

/// Splits a script into its statements, at each `;` that is not inside a
/// string, a quoted name or a comment. Pieces holding nothing but blanks and
/// comments are dropped.
///
/// Neither embedded engine can be handed a whole script. Ladybug takes one
/// but reports only the outcome of its first statement: a later one that
/// fails stops the script without a word. Grafeo refuses several statements
/// in one call. Running them one by one serves both.
pub(crate) fn split_statements(script: &str) -> Vec<&str> {
    let bytes = script.as_bytes();
    let mut statements = Vec::new();
    let mut start = 0;
    let mut has_code = false;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            quote @ (b'\'' | b'"' | b'`') => {
                has_code = true;
                i += 1;
                while i < bytes.len() && bytes[i] != quote {
                    // A backslash escapes the next character of a string.
                    if bytes[i] == b'\\' && quote != b'`' {
                        i += 1;
                    }
                    i += 1;
                }
                i += 1;
            }
            b'/' if bytes.get(i + 1) == Some(&b'/') => i = skip_line_comment(bytes, i),
            b'/' if bytes.get(i + 1) == Some(&b'*') => i = skip_block_comment(bytes, i),
            b';' => {
                if has_code {
                    statements.push(script[start..i].trim());
                }
                start = i + 1;
                has_code = false;
                i += 1;
            }
            b if b.is_ascii_whitespace() => i += 1,
            _ => {
                has_code = true;
                i += 1;
            }
        }
    }
    if has_code {
        statements.push(script[start..].trim());
    }
    statements
}

/// Index of the line break that ends the `//` comment starting at `i`.
pub(crate) fn skip_line_comment(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && bytes[i] != b'\n' {
        i += 1;
    }
    i
}

/// Index just past the `*/` that ends the comment starting at `i`.
pub(crate) fn skip_block_comment(bytes: &[u8], mut i: usize) -> usize {
    i += 2;
    while i < bytes.len() && !(bytes[i] == b'*' && bytes.get(i + 1) == Some(&b'/')) {
        i += 1;
    }
    (i + 2).min(bytes.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_split_at_statement_ends_only() {
        assert_eq!(split_statements("RETURN 1"), vec!["RETURN 1"]);
        assert_eq!(split_statements("RETURN 1;"), vec!["RETURN 1"]);
        assert_eq!(split_statements(" RETURN 1 ;\n RETURN 2 "), vec!["RETURN 1", "RETURN 2"]);
        assert_eq!(split_statements(";;  ;"), Vec::<&str>::new());
        assert_eq!(split_statements(""), Vec::<&str>::new());

        // Strings, in either quote, with escapes.
        assert_eq!(
            split_statements(r#"RETURN 'a;b', "c;d"; RETURN 'it\'s; ok'; RETURN "x\";y""#),
            vec![r#"RETURN 'a;b', "c;d""#, r"RETURN 'it\'s; ok'", r#"RETURN "x\";y""#]
        );
        // A backslash is an ordinary character in a quoted name.
        assert_eq!(
            split_statements(r"MATCH (n:`odd;name\`) RETURN n; RETURN 2"),
            vec![r"MATCH (n:`odd;name\`) RETURN n", "RETURN 2"]
        );
        // Comments hide their semicolons and are not statements.
        assert_eq!(
            split_statements("// a; b\nRETURN 1; /* c; d */ RETURN 2; // end;"),
            vec!["// a; b\nRETURN 1", "/* c; d */ RETURN 2"]
        );
        assert_eq!(split_statements("// only this"), Vec::<&str>::new());
        assert_eq!(split_statements("/* never closed ; RETURN 1"), Vec::<&str>::new());
        // An unterminated string swallows the rest instead of panicking.
        assert_eq!(split_statements("RETURN 'open; RETURN 2"), vec!["RETURN 'open; RETURN 2"]);
        assert_eq!(split_statements("RETURN 'é;ü'; RETURN 'ç'"), vec!["RETURN 'é;ü'", "RETURN 'ç'"]);
    }
}
