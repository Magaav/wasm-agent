# Omni bundle — include the opt-in web view in real package inventories

Carry ui/omni.js and ui/terminal/{display.wasm,profile.json,WA-Mono-Regular.ttf,LICENSE.txt} through Unix UI upgrades, Termux bundles, Windows candidate packaging and their inventory checks. Preserve rollback and verification of older layouts, fail closed for incomplete new ones. Use fixtures and synthetic snapshots only. No live upgrades, profile edits, publication or restarts. Keep the native terminal, web defaults and release trust boundary unchanged. Depends on omni-surface, omni-face and omni-win; submit only after those inputs reach main. Keep the factory experience check separate from production packaging.

## Verification on Linux

- A disposable snapshot combined the Windows adapter, Termux profile and browser assets. `scripts/test-release-tools.ps1` passed 31 checks in PowerShell; `scripts/test-termux-bundle.sh` and `scripts/test-termux-update.sh` passed 46 and 94. These are installer fixtures, not native OS proof.
- The release parts packer staged all five actual files and unpacked identical bytes. It refused a tree missing `display.wasm`. The upgrade inventory rejected each individual omission and the whole group missing from a page importing it, and accepted the previous layout.
- `scripts/test-sentinel-install-proof.sh` reproduced a false pass on a partial commit with leftover installed files. `scripts/verify-deployed.sh` now checks the commit's page and directory too. Complete and older layouts passed; partial and import-only layouts failed as expected. The JS install predicate passed 39 checks.
- `scripts/test-release-install-target-installer.sh` passed 31 checks on a disposable combined snapshot. The real stager compared the five files against Git; a recorder stood in for the swap. No live upgrade or publication was performed.
- A consistent ZIP manifest did not prevent an incomplete view. The new `scripts/test-linux-channel.sh` cases exercise both Windows staging and final ZIP validation. Both now reject a missing asset or an importing page without its payload, and accept complete and pre-view layouts. The 16 checks also passed with the actual web assets in scratch.
- Leave `scripts/test-upgrade-ui-fonts.sh` to an external runner: the in-turn guard refused the upgrade entry point here.
