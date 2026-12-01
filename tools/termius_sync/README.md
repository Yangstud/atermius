# SSH and Telnet sync preview

Run `python3 tools/termius_sync/plan.py < snapshot.json` to compare host metadata from two already unlocked Vaults. This offline diagnostic previews the changes and conflicts. It does not connect to either service. A cloud transport and an authenticated round trip are still needed before enabling synchronization on a server.

The input has a schema version of 1 and an explicit scope identifying the Termius Vault and the Atermius Vault. All three snapshots repeat the scope. The base is the last successfully acknowledged common state. Index records by a stable link identifier, not by hostname. For example:

```json
{
  "schema": 1,
  "scope": {"termius_vault": "sandbox-1", "atermius_vault": "sandbox-2"},
  "base": {"scope": {"termius_vault": "sandbox-1", "atermius_vault": "sandbox-2"}, "hosts": {}},
  "termius": {"scope": {"termius_vault": "sandbox-1", "atermius_vault": "sandbox-2"}, "hosts": {}},
  "atermius": {
    "scope": {"termius_vault": "sandbox-1", "atermius_vault": "sandbox-2"},
    "hosts": {
      "link-1": {"protocol": "ssh", "label": "Lab", "address": "lab.example", "port": 22, "username": "operator", "tags": ["lab"]},
      "link-2": {"protocol": "rdp"}
    }
  }
}
```

This example reports one create in Termius and ignores the RDP record. Changes to different fields can flow in opposite directions. Divergent edits to a single field require review. A missing record in a listing never authorizes deletion. The preview handles no SSH passwords, private keys, or Termius session credentials.

The device metadata shape was checked against the official Termius Linux amd64 10.4.1 package (SHA-256 `0bae28fa4e89b8824ea7901331457f313927f0ceaa16523c5732657db8f40df5`). A Linux connector must use its own identifier, name and version when enrolling. The metadata alone grants no access to either account.

Run the local fixture tests with `python3 -m unittest tools.termius_sync.test_plan`.

## Live sandbox check

The opt-in test in `apps/client/test/termius_sandbox_roundtrip_test.dart` starts a temporary Atermius server with an encrypted database. Set `ATERMIUS_TEST_SERVER_BINARY` to a built server binary and `ATERMIUS_TERMIUS_TEST_EXCHANGE` to an empty private directory, then run `flutter test --no-pub test/termius_sandbox_roundtrip_test.dart` from `apps/client`.

The test saves a randomly named SSH host ending in `.invalid` to the sandbox Vault. Using the official Termius client, create that address in the designated private test Vault. In a second, independently signed-in client, verify the address and change its port from 22 to 2222. Read the address and port back from the first client and place those observed values in `inbound.json` in the exchange directory. The test saves and reopens the updated record in Atermius, checks the port and that the encrypted write was acknowledged. Remove only the generated test host and discard the temporary profiles after the test.

This exercise passed with two fresh official Linux 10.4.1 client profiles on 2026-12-01. It exercises the actual Vaults, with the operator moving the synthetic record through the Termius UI. The preview command does not yet perform this transport automatically.
