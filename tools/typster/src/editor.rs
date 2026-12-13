//! Opening a place of a source file in the editor.

use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};

use anyhow::{Context as _, Result, bail};

/// A command line where `%f` stands for the file, `%l` for the line and
/// `%c` for the column, both from 1, the column in characters.
pub struct Editor {
    words: Vec<String>,
}

impl Editor {
    /// Zed's command-line launcher opens `FILE:LINE:COLUMN` in the running
    /// Zed, counting the column in characters.
    pub const DEFAULT: &str = "zeditor %f:%l:%c";

    /// Parses a command line. Words are separated by spaces; a command
    /// without `%f` gets `FILE:LINE:COLUMN` as its last argument.
    pub fn new(template: &str) -> Result<Self> {
        let words: Vec<String> = template.split_whitespace().map(str::to_owned).collect();
        if words.is_empty() {
            bail!("the editor command is empty");
        }
        Ok(Self { words })
    }

    fn command_line(&self, path: &Path, line: usize, column: usize) -> Vec<String> {
        let file = path.to_string_lossy();
        let (line, column) = (line.to_string(), column.to_string());
        let mut words: Vec<String> = self
            .words
            .iter()
            .map(|word| substitute(word, &file, &line, &column))
            .collect();
        if !self.words.iter().any(|word| word.contains("%f")) {
            words.push(format!("{file}:{line}:{column}"));
        }
        words
    }

    /// Starts the editor and returns without waiting for it.
    pub fn open(&self, path: &Path, line: usize, column: usize) -> Result<()> {
        let words = self.command_line(path, line, column);
        log::debug!("opening the editor: {words:?}");
        let mut child = Command::new(&words[0])
            .args(&words[1..])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            // Closing the viewer must not close an editor it started.
            .process_group(0)
            .spawn()
            .with_context(|| format!("cannot start {}", words[0]))?;
        // Reap it when it exits rather than leave a zombie behind.
        std::thread::spawn(move || child.wait());
        Ok(())
    }
}

/// Replaces `%f`, `%l`, `%c` and `%%` in one pass, so a file name containing
/// `%l` stays as it is.
fn substitute(word: &str, file: &str, line: &str, column: &str) -> String {
    let mut result = String::with_capacity(word.len() + file.len());
    let mut chars = word.chars();
    while let Some(c) = chars.next() {
        if c != '%' {
            result.push(c);
            continue;
        }
        match chars.next() {
            Some('f') => result.push_str(file),
            Some('l') => result.push_str(line),
            Some('c') => result.push_str(column),
            Some('%') => result.push('%'),
            Some(other) => {
                result.push('%');
                result.push(other);
            }
            None => result.push('%'),
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_opens_file_line_and_column() {
        let editor = Editor::new(Editor::DEFAULT).unwrap();
        assert_eq!(
            editor.command_line(Path::new("/project/my thesis/main.typ"), 42, 7),
            vec!["zeditor", "/project/my thesis/main.typ:42:7"]
        );
    }

    #[test]
    fn placeholders_are_replaced_once() {
        let editor = Editor::new("nvim +%l %f 100%%").unwrap();
        assert_eq!(
            editor.command_line(Path::new("/p/%l.typ"), 7, 1),
            vec!["nvim", "+7", "/p/%l.typ", "100%"]
        );
    }

    #[test]
    fn a_bare_program_gets_file_line_and_column() {
        let editor = Editor::new("code --goto").unwrap();
        assert_eq!(
            editor.command_line(Path::new("/p/a.typ"), 3, 2),
            vec!["code", "--goto", "/p/a.typ:3:2"]
        );
        assert!(Editor::new("  ").is_err());
    }
}
