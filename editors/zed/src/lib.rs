use zed_extension_api::{self as zed};

struct ZiglintExtension;

impl zed::Extension for ZiglintExtension {
    fn new() -> Self {
        Self
    }

    fn language_server_command(
        &mut self,
        _language_server_id: &zed::LanguageServerId,
        worktree: &zed::Worktree,
    ) -> Result<zed::Command, String> {
        let command = worktree.which("ziglint").ok_or_else(|| {
            "ziglint was not found in PATH. Install ziglint on this host, or set `lsp.ziglint.binary.path` in your Zed settings.".to_string()
        })?;
        Ok(zed::Command {
            command,
            args: vec!["lsp".to_string()],
            env: Vec::new(),
        })
    }
}

zed::register_extension!(ZiglintExtension);
