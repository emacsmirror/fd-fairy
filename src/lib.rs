// SPDX-License-Identifier: GPL-3.0-or-later

use emacs::{Env, Result};

pub mod transport;

emacs::plugin_is_GPL_compatible!();

// `defun_prefix` and `separator` are empty because the Rust functions carry
// the explicit `fd_fairy_up_*` prefix.  The emacs crate maps underscores to
// hyphens, exporting names such as `fd-fairy-up-connect`; the public process
// API lives in fd-fairy.el.
#[emacs::module(
    name = "fd-fairy",
    mod_in_name = false,
    defun_prefix = "",
    separator = ""
)]
fn init(_: &Env) -> Result<()> {
    Ok(())
}
