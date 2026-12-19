#!/usr/bin/env python3
"""Gate typed Glaze routes against the Booklight application API contract.

The application contract preserves DTOs and public signatures independently
of the transport. Production dispatch lives in app/direct-api.rkt.

Boundary conventions:
  * Bytes arguments/results ride base64 strings  -> glaze scalar String
  * enums project as record kinds in the schema  -> glaze scalar String
  * Void / record / list / Any                   -> glaze scalar Value

Run after any schema/route change:

    python scripts/check-rpc-surface.py
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def camel(name: str) -> str:
    parts = name.split("-")
    return parts[0] + "".join(p[:1].upper() + p[1:] for p in parts[1:])


def main() -> int:
    contract = json.loads((ROOT / "api-contract.json").read_text(encoding="utf-8"))
    glaze = json.loads((ROOT / "glaze-schema.json").read_text(encoding="utf-8"))
    errors: list[str] = []
    enum_names = {e["name"] for e in contract.get("enums", [])}

    def type_ok(api_t: dict, glaze_t: dict, where: str) -> None:
        rk = api_t["kind"]
        gk = glaze_t.get("kind")
        if rk == "scalar" and api_t["name"] in ("String", "Int64", "Bool"):
            if gk != "scalar" or glaze_t.get("name") != api_t["name"]:
                errors.append(f"{where}: expected scalar {api_t['name']}, got {glaze_t}")
            return
        if rk == "scalar" and api_t["name"] == "Bytes":
            if gk != "scalar" or glaze_t.get("name") != "String":
                errors.append(f"{where}: Bytes must ride base64 String, got {glaze_t}")
            return
        if rk == "record" and api_t["name"] in enum_names:
            if gk != "scalar" or glaze_t.get("name") != "String":
                errors.append(f"{where}: enum must ride String, got {glaze_t}")
            return
        if rk == "optional":
            if gk != "optional":
                errors.append(f"{where}: expected optional, got {glaze_t}")
                return
            type_ok(api_t["element"], glaze_t["element"], where + ".element")
            return
        # record / list / Any / Void ride GValue at the boundary.
        if gk != "scalar" or glaze_t.get("name") != "Value":
            errors.append(f"{where}: expected Value boundary for {api_t}, got {glaze_t}")

    rpc_names = {r["name"] for r in contract["rpcs"]}
    source = (ROOT / "app/direct-api.rkt").read_text(encoding="utf-8")
    handlers = re.findall(r"(?m)^  '([a-z0-9-]+) \(lambda \(args\)", source)
    if len(handlers) != len(set(handlers)):
        errors.append("duplicate application API handler")
    for missing in sorted(rpc_names - set(handlers)):
        errors.append(f"missing application API handler: {missing}")
    for extra in sorted(set(handlers) - rpc_names):
        errors.append(f"unexpected application API handler: {extra}")
    route_paths = {
        r["path"].lstrip("/")
        for r in glaze["routes"]
        if r["method"] == "POST" and r["path"].startswith("/api/rpc/")
    }
    expected_paths = {f"api/rpc/{n}" for n in rpc_names}
    for missing in sorted(expected_paths - route_paths):
        errors.append(f"missing glaze route: {missing}")
    for extra in sorted(route_paths - expected_paths):
        errors.append(f"glaze route not in api-contract.json: {extra}")

    commands = {c["name"]: c for c in glaze["schema"]["commands"]}
    for rpc in contract["rpcs"]:
        name = rpc["name"]
        joined = camel(name)
        binding = "rpc" + joined[:1].upper() + joined[1:]
        cmd = commands.get(binding)
        if cmd is None:
            errors.append(f"{name}: no glaze command binding {binding}")
            continue
        params = cmd["parameters"]
        args = rpc["arguments"]
        if len(params) != len(args):
            errors.append(f"{name}: arity {len(params)} != schema {len(args)}")
            continue
        for a, p in zip(args, params):
            want = camel(a["name"])
            if p["name"] != want:
                errors.append(f"{name}: parameter {p['name']} != {want}")
            type_ok(a["type"], p["type"], f"{name}.{want}")
        type_ok(rpc["result"], cmd["result"], f"{name} result")

    if errors:
        print("RPC SURFACE GATE FAILED:")
        for e in errors:
            print(" -", e)
        return 1
    print(f"RPC surface gate PASS: {len(rpc_names)} RPCs aligned (routes + typed commands)")
    return 0


if __name__ == "__main__":
    sys.exit(main())