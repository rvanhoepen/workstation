"""Inspect an extensions.gnome.org zip before anything is extracted.

    python3 -I check_extension_zip.py ZIP UUID SHELL_MAJOR

Exit 0 and print the metadata version if the archive is safe and matches; otherwise
exit 1 with the reason. Rejects absolute paths, '..', symlinks and special files, a
missing or mismatched metadata.json, and releases that don't list SHELL_MAJOR.
"""
import json
import stat
import sys
import zipfile


def main(path, uuid, major):
    try:
        zf = zipfile.ZipFile(path)
    except (zipfile.BadZipFile, OSError) as e:
        return f"not a valid zip archive ({e})"
    with zf:
        names = zf.namelist()
        if not names:
            return "empty archive"
        for info in zf.infolist():
            name = info.filename
            if name.startswith("/") or "\\" in name or any(part == ".." for part in name.split("/")):
                return f"unsafe path in archive: {name!r}"
            # Only the file-TYPE bits matter. Many zip writers store permissions
            # without a type (0o644 -> type 0): that's a regular file. Symlinks,
            # devices, FIFOs and sockets carry their type and are rejected.
            ftype = stat.S_IFMT(info.external_attr >> 16)
            if ftype not in (0, stat.S_IFREG, stat.S_IFDIR):
                return f"link or special file in archive: {name!r}"
        if "metadata.json" not in names:
            return "no metadata.json at the top of the archive"
        try:
            meta = json.loads(zf.read("metadata.json"))
        except ValueError:
            return "metadata.json is not valid JSON"
    if meta.get("uuid") != uuid:
        return f"metadata.json uuid {meta.get('uuid')!r} != {uuid!r}"
    shells = [str(v).split(".")[0] for v in meta.get("shell-version", [])]
    if str(major) not in shells:
        return f"release does not support GNOME Shell {major} (supports {shells})"
    print(meta.get("version", 0))
    return None


if __name__ == "__main__":
    reason = main(*sys.argv[1:4])
    if reason:
        print(reason)
        sys.exit(1)
