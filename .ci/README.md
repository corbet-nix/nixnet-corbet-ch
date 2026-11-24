Checks are selected through `.ci/ccid.toml` and run by the pinned shared ccid runner on a trusted worker.

The default selection is `native,package` (the Rust checks run in cnwk, the repository of the daemon code). Native Linux success does not certify a foreign architecture, a separately selected image or hardware gate, or publication. Use `list` to inspect available native Nix checks, and select existing results or affected checks before scheduling more work.

Additional coverage limits:

- The package build (the daemon from the cnwk input) runs alongside the Nix module and VM checks; rustfmt, clippy and the Rust tests run in cnwk.

Hosted Actions keeps the full portable workflow available for manual fallback.
