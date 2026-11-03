use emacs::{Env, Result};

pub mod transport;

emacs::plugin_is_GPL_compatible!();

// `defun_prefix` and `separator` are empty so that the internal functions are
// exported as `up-connect`, `up-send`, ... rather than being prefixed with the
// crate name.  The public API lives in unix-domain-process.el.
#[emacs::module(
    name = "process-send-message",
    mod_in_name = false,
    defun_prefix = "",
    separator = ""
)]
fn init(_: &Env) -> Result<()> {
    Ok(())
}
