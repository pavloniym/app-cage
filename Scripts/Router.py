"""Assemble the arm64 router without mounting or running the foreign image."""
import gzip
import hashlib
import io
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import zipfile
import zlib

cache = Path(".build/router")
cache.mkdir(exist_ok=True, parents=True)
resources = Path(sys.argv[1]) / "Router"
resources.mkdir(exist_ok=True, parents=True)


def asset(name, url, expected):
    target = cache / name
    if not target.exists():
        temp = target.with_suffix(".part")
        subprocess.run(["curl", "-fsSL", "--proto", "=https", "--retry", "3", "-o", str(temp), url], check=True)
        temp.replace(target)
    with target.open("rb") as f:
        digest = hashlib.sha256()
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != expected:
        raise SystemExit(f"Checksum mismatch: {target}. Remove this cache entry and rebuild.")
    return target


iso = asset("alpine.iso", "https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/aarch64/alpine-virt-3.25.1-aarch64.iso",
            "cf1d3e11b10a910f56c09f5c72209f895ad568cc1bf05518958c3d1675bd4ebd")
xray = asset("xray.zip", "https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-arm64-v8a.zip",
             "8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6")
gpl = Path("Resources/Linux-GPL-2.0.txt")


def extract(source, path):
    return subprocess.check_output(["/usr/bin/bsdtar", "-xOf", str(source), path])


# Alpine ships a gzip EFI zboot wrapper. VZ requires the uncompressed Image.
wrapper = extract(iso, "boot/vmlinuz-virt")
if wrapper[4:8] != b"zimg" or wrapper[24:28] != b"gzip":
    raise ValueError("Unexpected EFI kernel format")
offset, length = struct.unpack_from("<II", wrapper, 8)
kernel = zlib.decompress(wrapper[offset:offset+length], 31)
if kernel[56:60] != b"ARMd":
    raise ValueError("Not a Linux arm64 Image")
(resources / "Image").write_bytes(kernel)
(resources / "Linux-GPL-2.0.txt").write_bytes(gpl.read_bytes())
(resources / "Linux.config").write_bytes(extract(iso, "boot/config-7.3.9-0-virt"))
(resources / "Sources.txt").write_text(
    "Alpine Linux 3.25.1 virt aarch64, linux-virt 7.3.9-0, GPL-2.0-only\n"
    "https://gitlab.alpinelinux.org/alpine/aports/-/tree/3.25-stable/main/linux-lts\n"
    "https://www.kernel.org/\n"
    "Alpine ca-certificates-bundle 20261020-r0 (Mozilla CA certificates)\n"
    "https://gitlab.alpinelinux.org/alpine/aports/-/tree/3.25-stable/main/ca-certificates\n"
    "Xray-core v26.12.22, MPL-2.0\nhttps://github.com/XTLS/Xray-core/tree/v26.12.22\n")

initrd = cache / "initramfs-virt"
initrd.write_bytes(extract(iso, "boot/initramfs-virt"))
ca = gzip.decompress(extract(iso, "apks/aarch64/ca-certificates-bundle-*.apk"))
with tarfile.open(fileobj=io.BytesIO(ca), ignore_zeros=True) as archive:
    certs = archive.extractfile("etc/ssl/certs/ca-certificates.crt").read()
if b"BEGIN CERTIFICATE" not in certs:
    raise ValueError("Invalid CA data")

# A minimal newc archive with a fixed set of root-owned files.
cpio = io.BytesIO()


def put(name, data=b"", mode=0o100644, device=(0, 0)):
    fields = [cpio.tell() + 1, mode, 0, 0, 1, 0, len(data), 0, 0, *device, len(name)+1, 0]
    cpio.write(b"070701" + b"".join(b"%08x" % i for i in fields))
    cpio.write(name.encode("ascii") + b"\0")
    cpio.write(bytes(-cpio.tell() % 4))
    cpio.write(data)
    cpio.write(bytes(-cpio.tell() % 4))


for directory in ("dev", "proc", "sys", "run", "etc", "etc/ssl", "etc/ssl/certs", "modules"):
    put(directory, mode=0o40755)
put("dev/console", mode=0o20600, device=(5, 1))
put("etc/ssl/certs/ca-certificates.crt", certs)
for module in ("rng-core", "virtio-rng", "failover", "net_failover", "virtio_net"):
    put(f"modules/{module}.ko", extract(initrd, f"*/{module}.ko"))
with zipfile.ZipFile(xray) as archive:
    (resources / "Xray-LICENSE.txt").write_bytes(archive.read("LICENSE"))
    put("xray", archive.read("xray"), 0o100755)
put("init", (cache / "init").read_bytes(), 0o100755)
put("TRAILER!!!", mode=0)
initrd.unlink()
(resources / "initrd.gz").write_bytes(gzip.compress(cpio.getvalue(), compresslevel=6, mtime=0))
