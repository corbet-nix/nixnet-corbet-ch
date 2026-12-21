Checks are selected through `.ci/ccid.toml` and run by the pinned shared ccid runner on a trusted worker.

The default selection is `native,package` (the Rust checks run in `corbet-infra/chqt` (`cnwk/`), the repository of the daemon code). Native Linux success does not certify a foreign architecture, a separately selected image or hardware gate, or publication. Use `list` to inspect available native Nix checks, and select existing results or affected checks before scheduling more work.

Additional coverage limits:

- The package check (fetching the released daemon) runs alongside the Nix module and VM checks; rustfmt, clippy and the Rust tests run in `corbet-infra/chqt` (`cnwk/`). The package check now builds all five release packages (`nixnet`, `cygg`, `yggdrasil-ng`, `dnsreconcile`, `stunnel-image`), and the boundary check also builds the `stunnel-image` and `net-events` checks.

Hosted Actions keeps the full portable workflow available for manual fallback.
