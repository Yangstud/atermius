"""Preview bidirectional changes to linked SSH/Telnet host metadata.

Input is a normalized snapshot from each authorized Vault plus the last
acknowledged common snapshot, all in one JSON document on stdin. Output is a
plan of IDs and field names only. This command never changes a Vault.
"""

import json
import platform
import sys

FIELDS = ("label", "address", "port", "username", "tags")
PROTOCOLS = {"ssh", "telnet"}


def device_report(device_id, version):
    """Metadata for this Linux connector. The identifier belongs to this device."""
    if platform.system() != "Linux" or not device_id or not version:
        raise ValueError("Linux device identity and connector version required")
    return {
        "token": device_id,
        "app_version": version,
        "os_version": platform.release(),
        "name": "Atermius Vault Sync",
        "sub_name": "",
        "mobile_type": "Desktop",
    }


def projection(row):
    if row is None or row["protocol"] not in PROTOCOLS:
        return None
    result = {field: row[field] for field in FIELDS}
    if type(result["port"]) is not int or not 1 <= result["port"] <= 65535:
        raise ValueError("Invalid host port")
    if not all(isinstance(result[field], str) for field in ("address", "username", "label")):
        raise ValueError("Invalid host metadata")
    if not result["address"].strip() or not isinstance(result["tags"], list):
        raise ValueError("Invalid address or tag list")
    if not all(isinstance(tag, str) for tag in result["tags"]):
        raise ValueError("Invalid host tag")
    result["tags"] = sorted(set(result["tags"]))
    return result


def plan(snapshot):
    # IDs are stable link IDs, never inferred from a name, IP or username.
    # The caller must explicitly identify both ends of the pairing to avoid
    # comparing a baseline with a different user's Vault.
    if not isinstance(snapshot, dict) or snapshot.get("schema") != 1:
        raise ValueError("Unsupported snapshot schema")
    scopes = snapshot["scope"]
    if not isinstance(scopes, dict) or not all(isinstance(scopes.get(k), str) and scopes[k]
               for k in ("termius_vault", "atermius_vault")):
        raise ValueError("Vault pairing missing")
    tables = []
    for side in ("base", "termius", "atermius"):
        section = snapshot[side]
        if section["scope"] != scopes or not isinstance(section["hosts"], dict):
            raise ValueError("Vault pairing or host table mismatch")
        tables.append(section["hosts"])
    changes = []
    for link in sorted(set().union(*tables)):
        if not isinstance(link, str) or not link:
            raise ValueError("Invalid link identifier")
        original, remote, local = (table.get(link) for table in tables)
        present = [row for row in (original, remote, local) if row is not None]
        if not present:
            continue
        # Conversion to an unsupported protocol removes the link from this
        # pass, not the object from the opposite Vault.
        if any(row["protocol"] not in PROTOCOLS for row in present):
            continue
        if len({row["protocol"] for row in present}) != 1:
            changes.append({"link": link, "action": "conflict", "fields": ["protocol"]})
            continue
        base, theirs, ours = map(projection, (original, remote, local))
        if theirs is None or ours is None:
            if base is None:
                action = "create_in_termius" if theirs is None else "create_in_atermius"
            else:
                # Absence from a snapshot is not an authenticated tombstone.
                action = "review_missing"
            changes.append({"link": link, "action": action})
            continue
        push, pull, conflict = [], [], []
        for field in FIELDS:
            if theirs[field] == ours[field]:
                continue
            if base is None or (theirs[field] != base[field] and ours[field] != base[field]):
                conflict.append(field)
            elif theirs[field] != base[field]:
                pull.append(field)
            else:
                push.append(field)
        if conflict:
            changes.append({"link": link, "action": "conflict", "fields": conflict})
        else:
            for action, fields in (("update_termius", push), ("update_atermius", pull)):
                if fields:
                    changes.append({"link": link, "action": action, "fields": fields})
    return changes


if __name__ == "__main__":
    try:
        # Fixed size prevents an accidental dump of a large Vault into memory.
        data = sys.stdin.buffer.read(8 * 1024 * 1024 + 1)
        if len(data) > 8 * 1024 * 1024:
            raise ValueError("Snapshot too large")
        result = plan(json.loads(data))
    except (TypeError, UnicodeError, ValueError, KeyError):
        sys.exit("Invalid snapshot. Check the pairing, schema and host field types.")
    json.dump(result, sys.stdout, ensure_ascii=False)
    print()
