import hashlib
import json
import os
import re

repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

COMPONENTS = [
    ("OmniTrace", "prekernel/OmniTrace.lua"),
    ("KernelTaskManager", "kernel/KernelTaskManager.lua"),
    ("KernelPacketLogger", "kernel/KernelPacketLogger.lua"),
    ("RemoteExecute", "preinit/RemoteExecute.lua"),
    ("OmniEnhancementSuite", "gameloaded/OmniEnhancementSuite.lua"),
    ("OmniLoadstringManager", "gameloaded/OmniLoadstringManager.lua"),
]


def compute_hash(rel_path: str) -> str:
    full_path = os.path.join(repo_root, rel_path)
    with open(full_path, "rb") as f:
        content = f.read().replace(b"\r\n", b"\n")
    return hashlib.sha256(content).hexdigest()


hashes = {}
for name, rel_path in COMPONENTS:
    digest = compute_hash(rel_path)
    hashes[name] = digest
    print(f"{name:22s} SHA256: {digest}")

# 1. Update manifest.json
manifest_path = os.path.join(repo_root, "manifest.json")
with open(manifest_path, "r", encoding="utf-8") as f:
    manifest = json.load(f)

for stage in manifest.get("stages", []):
    st_name = stage.get("name")
    if st_name in hashes:
        stage["sha256"] = hashes[st_name]

with open(manifest_path, "w", encoding="utf-8", newline="\n") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
print("Updated manifest.json")

# 2. Update Bootloader.lua
bootloader_path = os.path.join(repo_root, "Bootloader.lua")
with open(bootloader_path, "r", encoding="utf-8") as f:
    bootloader_src = f.read()

for name, digest in hashes.items():
    bootloader_src, count = re.subn(
        rf'(name\s*=\s*"{re.escape(name)}",\s*sha256\s*=\s*")[a-f0-9]{{64}}(")',
        rf"\g<1>{digest}\2",
        bootloader_src,
    )
    if count == 0:
        raise RuntimeError(f"Failed to sync SHA-256 for {name} inside Bootloader.lua")

with open(bootloader_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(bootloader_src)
print("Updated Bootloader.lua")
