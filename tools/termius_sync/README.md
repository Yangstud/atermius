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
