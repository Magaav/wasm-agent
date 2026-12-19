# Separate fleet after signer loss

For new, never-pinned installations only. Existing installations require the pinned signer's authorization or authenticated local recovery (MESH.md). Never clear pins, reuse a state directory or remove the existing fleet to make this check pass. This tool does not enroll machines.

Have local administrators authenticate the fresh identities independently. Each spec is NAME:ID:PUBLIC (lowercase hex ID and public key). Verify the new fleet public key through a separate trusted channel. Keep a tested independent backup of the signing authority. From a private empty staging directory with the checkout path in REPO:

```bash
set -euC
kit="$REPO/scripts/fleet-bootstrap.py"
set -- new-fleet --commander "$COMMANDER_SPEC" --guest "$GUEST_SPEC"
python3 "$kit" "$@" > draft.json
# Inspect draft.json, including every identity and role, before signing.
wa fleet sign draft.json --key vault:fleet --expires-days 90 --out signed.json
python3 "$kit" "$@" --check signed.json "$EXPECTED_PUBLIC"
```

The check validates signed membership, signer, fleet name and finite validity via wa fleet show. It does not check chain history, local pins, reachability or operator authorization. Use the supported first-enrollment procedure under local administrator control. Verify the installed roster on each machine, then run a read-only hostname call and check services. Keep old nodes online until their replacements are independently verified.

Offline Linux drill: `python3 scripts/test-fleet-bootstrap.py` with `wa` on PATH. Uses disposable keys in a private temporary directory.
