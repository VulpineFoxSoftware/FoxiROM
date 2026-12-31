#!/usr/bin/env python3
"""Prints the keys of Google's APEXes, from an update (OTA) of a Pixel. Used by update-apex-keys.sh.

  google-apex-keys.py <URL of the OTA>

An OTA has several GB, but the server lets us read parts of it. So this only downloads the parts of the system
partition which have the APEXes, about 150 MB: zip -> payload.bin -> system partition (ext4) -> /system/apex.
"""
import base64
import bisect
import bz2
import hashlib
import io
import lzma
import re
import subprocess
import sys
import zipfile
from struct import unpack_from

SECTION = 65536


def protobuf(data):
    """All (field number, value) pairs of a protobuf message."""
    def varint(position):
        value = shift = 0
        while True:
            byte = data[position]
            position += 1
            value |= (byte & 127) << shift
            shift += 7
            if byte < 128:
                return value, position

    position = 0
    while position < len(data):
        tag, position = varint(position)
        kind = tag & 7
        if kind == 0:
            value, position = varint(position)
        else:
            size = {1: 8, 5: 4}.get(kind)
            if size is None:
                size, position = varint(position)
            value = data[position:position + size]
            position += size
        yield tag >> 3, value


class Reader(io.RawIOBase):
    """A seekable file, made from a function which reads some bytes at an offset."""

    def __init__(self, size, read_at):
        self.size, self.read_at, self.position = size, read_at, 0

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.position

    def seek(self, offset, whence=io.SEEK_SET):
        self.position = offset + {io.SEEK_SET: 0, io.SEEK_CUR: self.position, io.SEEK_END: self.size}[whence]
        return self.position

    def readinto(self, buffer):
        data = self.read_at(self.position, min(len(buffer), max(0, self.size - self.position)))
        buffer[:len(data)] = data
        self.position += len(data)
        return len(data)


class Download:
    def __init__(self, url):
        self.url, self.downloaded = url, 0
        header = subprocess.run(["curl", "-sSIf", "--retry", "3", url], stdout=subprocess.PIPE, text=True, check=True).stdout
        self.size = int(re.findall(r"^content-length: *(\d+)", header, re.I | re.M)[-1])

    def read_at(self, offset, size):
        if size == 0:
            return b""
        command = ["curl", "-sSf", "--retry", "3", "-r", f"{offset}-{offset + size - 1}", self.url]
        data = subprocess.run(command, stdout=subprocess.PIPE, check=True).stdout
        if len(data) != size:
            sys.exit(f"The server of {self.url} doesn't send parts of a file")
        self.downloaded += size
        return data


class Partition:
    """A partition in payload.bin. Its blocks are in compressed pieces, see update_metadata.proto of update_engine."""

    def __init__(self, payload, data_offset, operations, block_size):
        self.payload, self.data_offset, self.pieces, self.extents = payload, data_offset, {}, []
        for operation in operations:
            fields, position = {}, 0
            for number, value in protobuf(operation):
                if number == 6:  # dst_extents
                    extent = dict(protobuf(value))
                    size = extent[2] * block_size
                    self.extents.append((extent.get(1, 0) * block_size, size, fields, position))
                    position += size
                else:
                    fields[number] = value
        self.extents.sort(key=lambda extent: extent[0])
        self.starts = [extent[0] for extent in self.extents]

    def piece(self, fields):
        kind, offset, size = fields.get(1, 0), fields.get(2, 0), fields.get(3, 0)
        if offset not in self.pieces:
            data = self.payload.read_at(self.data_offset + offset, size)
            if hashlib.sha256(data).digest() != fields[8]:
                sys.exit("A part of the OTA is damaged")
            if kind == 1:
                data = bz2.decompress(data)
            elif kind == 8:
                data = lzma.decompress(data)
            elif kind != 0:
                sys.exit(f"The OTA uses a compression ({kind}) which this script doesn't know")
            self.pieces[offset] = data
        return self.pieces[offset]

    def read_at(self, offset, size):
        result = []
        while size > 0:
            start, length, fields, position = self.extents[bisect.bisect_right(self.starts, offset) - 1]
            count = min(size, start + length - offset)
            if count <= 0:
                sys.exit("The OTA doesn't have all blocks. Is it not a full one?")
            if fields.get(1, 0) in (6, 7):  # ZERO, DISCARD
                result.append(bytes(count))
            else:
                begin = position + offset - start
                result.append(self.piece(fields)[begin:begin + count])
            offset += count
            size -= count
        return b"".join(result)


class Ext4:
    def __init__(self, partition):
        self.partition = partition
        superblock = partition.read_at(1024, 1024)
        if unpack_from("<H", superblock, 56)[0] != 0xEF53:
            sys.exit("The system partition of this Pixel is not ext4")
        self.first_block, log_size = unpack_from("<II", superblock, 20)
        self.block_size = 1024 << log_size
        self.inodes_per_group, = unpack_from("<I", superblock, 40)
        self.inode_size, = unpack_from("<H", superblock, 88)
        is_64bit = unpack_from("<I", superblock, 96)[0] & 0x80
        self.group_size = unpack_from("<H", superblock, 254)[0] if is_64bit else 32

    def extents(self, node):
        magic, count, _, depth = unpack_from("<HHHH", node)
        if magic != 0xF30A:
            sys.exit("Unknown kind of file in the system partition")
        for entry in range(12, 12 + 12 * count, 12):
            if depth:
                _, low, high = unpack_from("<IIH", node, entry)
                yield from self.extents(self.partition.read_at((high << 32 | low) * self.block_size, self.block_size))
            else:
                block, length, high, low = unpack_from("<IHHI", node, entry)
                yield block * self.block_size, length * self.block_size, (high << 32 | low) * self.block_size

    def open(self, inode):
        group, index = divmod(inode - 1, self.inodes_per_group)
        descriptor = self.partition.read_at((self.first_block + 1) * self.block_size + group * self.group_size, self.group_size)
        table = unpack_from("<I", descriptor, 8)[0] | (unpack_from("<I", descriptor, 40)[0] << 32 if self.group_size > 32 else 0)
        data = self.partition.read_at(table * self.block_size + index * self.inode_size, self.inode_size)
        size = unpack_from("<I", data, 4)[0] | unpack_from("<I", data, 108)[0] << 32
        extents = list(self.extents(data[40:100]))

        def read_at(offset, count):
            result = []
            while count > 0:
                extent = next((e for e in extents if e[0] <= offset < e[0] + e[1]), None)
                if extent:
                    start, length, where = extent
                    part = min(count, start + length - offset)
                    result.append(self.partition.read_at(where + offset - start, part))
                else:  # a hole: this block has only zeros
                    part = min(count, self.block_size - offset % self.block_size)
                    result.append(bytes(part))
                offset += part
                count -= part
            return b"".join(result)

        return Reader(size, read_at)

    def list(self, path):
        entries = {"": 2}  # root folder
        for name in ("", *path.split("/")):
            folder = self.open(entries[name])
            data, entries, position = folder.read(folder.size), {}, 0
            while position < len(data):
                inode, length, name_length = unpack_from("<IHB", data, position)
                if inode:
                    entries[data[position + 8:position + 8 + name_length].decode()] = inode
                position += length
        return entries


def open_system(url):
    download = Download(url)
    with zipfile.ZipFile(io.BufferedReader(Reader(download.size, download.read_at), SECTION)) as archive:
        info = archive.getinfo("payload.bin")
    if info.compress_type != zipfile.ZIP_STORED:
        sys.exit("payload.bin is compressed")
    start = info.header_offset + 30 + sum(unpack_from("<HH", download.read_at(info.header_offset, 30), 26))
    magic, _, manifest_size, signature_size = unpack_from(">4sQQI", download.read_at(start, 24))
    if magic != b"CrAU":
        sys.exit("payload.bin is not an update")
    block_size = 4096
    for number, value in protobuf(download.read_at(start + 24, manifest_size)):
        if number == 3:
            block_size = value
        elif number == 13:  # partitions
            fields = list(protobuf(value))
            if dict(fields)[1] == b"system":
                system = Partition(download, start + 24 + manifest_size + signature_size,
                                   [operation for number, operation in fields if number == 8], block_size)
    return download, Ext4(system)


def package_name(manifest):
    """The package in a compiled AndroidManifest.xml"""
    strings, position = [], 8
    while position < len(manifest):
        kind, header_size, size = unpack_from("<HHI", manifest, position)
        if kind == 0x0001:  # string pool
            count, _, flags, start = unpack_from("<IIII", manifest, position + 8)
            for offset in unpack_from(f"<{count}I", manifest, position + header_size):
                offset += position + start
                if flags & 0x100:  # UTF-8: length in characters, length in bytes, text. Long ones have two bytes.
                    offset += 2 if manifest[offset] & 0x80 else 1
                    length = manifest[offset]
                    if length & 0x80:
                        offset += 1
                        length = (length & 0x7F) << 8 | manifest[offset]
                    strings.append(manifest[offset + 1:offset + 1 + length].decode())
                else:
                    length, = unpack_from("<H", manifest, offset)
                    strings.append(manifest[offset + 2:offset + 2 + 2 * length].decode("utf-16le"))
        elif kind == 0x0102:  # start of an element
            start, attribute_size, count = unpack_from("<HHH", manifest, position + 24)
            for index in range(count):
                _, name, value = unpack_from("<iii", manifest, position + 16 + start + index * attribute_size)
                if strings[name] == "package":
                    return strings[value]
        position += size
    return None


def certificate(apex):
    """The certificate which signed the APEX. Doesn't check the signature: the hashes in the OTA were checked."""
    def split(data):
        size, = unpack_from("<I", data)
        return data[4:4 + size], data[4 + size:]

    with zipfile.ZipFile(apex) as archive:
        end = archive.start_dir
    apex.seek(end - 24)
    size, magic = unpack_from("<Q16s", apex.read(24))
    if magic != b"APK Sig Block 42":
        return None
    apex.seek(end - size)
    block, certificates = apex.read(size - 24), set()
    while block:
        length, kind = unpack_from("<QI", block)
        if kind in (0x7109871A, 0xF05368C0, 0x1B93AD61):  # v2, v3, v3.1
            signers, _ = split(block[12:8 + length])
            while signers:
                signer, signers = split(signers)
                _, rest = split(split(signer)[0])  # skip the digests
                certificates.add(split(split(rest)[0])[0])
        block = block[8 + length:]
    return certificates.pop() if len(certificates) == 1 else None


def main(url):
    download, system = open_system(url)
    lines = []
    for file, inode in sorted(system.list("system/apex").items()):
        if not file.endswith((".apex", ".capex")):
            continue
        apex = io.BufferedReader(system.open(inode), 4096)
        with zipfile.ZipFile(apex) as archive:
            manifest = dict(protobuf(archive.read("apex_manifest.pb")))
            package = package_name(archive.read("AndroidManifest.xml"))
            public_key = archive.read("apex_pubkey")
        name, version = manifest[1].decode(), manifest.get(2, 0)
        # Only what Google updates. The others are a part of the Pixel's ROM: version 1, or ending with 99999.
        if not package.startswith("com.google.android.") or version == 1 or version % 100000 == 99999:
            continue
        signer = certificate(apex)
        if signer is None or b"Google Inc." not in signer:
            sys.exit(f"{file} is not signed by Google, or has several certificates")
        lines.append(f"{name} {package} {hashlib.sha256(public_key).hexdigest()} {hashlib.sha256(signer).hexdigest()} "
                     f"{base64.b64encode(signer).decode()}")
    if not lines:
        sys.exit("No APEXes found")
    print("\n".join(sorted(lines)))
    print(f"Downloaded {download.downloaded / 1e6:.0f} MB of {download.size / 1e6:.0f} MB", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
