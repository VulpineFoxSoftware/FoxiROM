#!/usr/bin/env python3
"""What LineageOS knows about its devices. Used by list-devices.sh and make-source.sh.

  lineage-devices.py list <branch> <rom folder> <patch folder> <list of supported devices> [filter]
  lineage-devices.py resolve <branch> <rom folder> <device> <output without extension>
  lineage-devices.py kernels <branch> <rom folder> <output>

resolve writes <output>.xml, a manifest with all repositories of the device, and <output>.sh, its kernel.
kernels writes the core kernels of all devices, one "<version>|<name>|<URL>|<branch>" per line.
"""
import json
import re
import shlex
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

LINEAGE = "https://raw.githubusercontent.com/LineageOS"
MUPPETS = "https://raw.githubusercontent.com/TheMuppets/manifests"


def fetch(url):
    """Returns None if the file doesn't exist."""
    # curl, because Python waits a long time for each connection if IPv6 is set up but doesn't work
    command = ["curl", "-sSL", "--retry", "3", "--retry-all-errors", "--max-time", "30", "-w", "\n%{http_code}", url]
    result = subprocess.run(command, stdout=subprocess.PIPE, text=True)
    text, _, code = result.stdout.rpartition("\n")
    if result.returncode == 0 and code == "404":
        return None
    if result.returncode != 0 or code != "200":
        sys.exit(f"Can't download {url} (HTTP {code})")
    return text


def fetch_required(url):
    return fetch(url) or sys.exit(f"{url} doesn't exist")


def build_targets(branch):
    """Devices which LineageOS builds from this branch."""
    lines = fetch_required(f"{LINEAGE}/hudson/main/lineage-build-targets").splitlines()
    fields = [line.split() for line in lines if not line.startswith("#")]
    return [field[0] for field in fields if len(field) > 2 and field[2] == branch]


def wiki_kernel(page):
    """(repository, version) of the kernel on a wiki page, each can be None."""
    block = re.search(r"^kernel:.*(?:\n[ -].*)*", page or "", re.M)
    text = block.group() if block else ""
    repository = re.search(r"\brepo: *['\"]?([\w.-]+)", text)
    version = re.search(r"\bversion: *['\"]?(\d+\.\d+)", text)
    return repository and repository.group(1), version and version.group(1)


def wiki_page(rom, device):
    """The page in the source of the ROM. Downloading 248 pages would take too long."""
    pages = Path(rom, "lineage/wiki/_data/devices")
    page = next((p for p in (pages / f"{device}.yml", pages / f"{device}_variant1.yml") if p.is_file()), None)
    return page and page.read_text()


def emulator_kernel_version():
    emulator = Path(__file__).with_name("emulator.sh").read_text()
    return re.search(r'^KERNEL_VERSION="(.*)"', emulator, re.M).group(1)


def list_devices(branch, rom, patches, supported, wanted=""):
    names = {
        entry["model"]: f"{entry['oem']} {entry['name']}"
        for entry in json.loads(fetch_required(f"{LINEAGE}/hudson/main/updater/devices.json"))
    }
    # One codename per line, # starts a comment
    lines = Path(supported).read_text().splitlines()
    supported_devices = {line.partition("#")[0].strip() for line in lines} - {""}

    def status(device, version):
        """Without our kernel patches a device is never supported, whatever the list says."""
        if not version or not any(Path(patches, "kernel", version, "common").glob("*.patch")):
            return "-"
        return "supported" if device in supported_devices else "has patches"

    emulator_kernel = emulator_kernel_version()
    rows = []
    for device in build_targets(branch):
        version = wiki_kernel(wiki_page(rom, device))[1]
        rows.append((names.get(device, "?"), device, version or "?", status(device, version)))
    rows.sort(key=lambda row: row[0].lower())
    emulator_device = "sdk_phone_x86_64"
    rows.insert(0, ("Android emulator (default)", emulator_device, emulator_kernel, status(emulator_device, emulator_kernel)))
    for device in sorted(supported_devices - {row[1] for row in rows}):
        print(f"{supported}: LineageOS doesn't build '{device}' from {branch}", file=sys.stderr)
    rows = [row for row in rows if wanted.lower() in " ".join(row).lower()]
    if not rows:
        sys.exit(f"No device for {branch} matches '{wanted}'")
    print(f"{'DEVICE':<18}{'KERNEL':<8}{'STATUS':<13}NAME")
    for name, device, version, state in rows:
        print(f"{device:<18}{version:<8}{state:<13}{name}")
    print(f"\n{len(rows)} devices")
    if not Path(rom, "lineage/wiki/_data/devices").is_dir():
        print("The kernel versions are shown after the first ./make-source.sh")


def main_manifest_paths(rom):
    """Repositories which are always there."""
    paths = set()
    for file in ("default.xml", "snippets/lineage.xml"):
        path = Path(rom, ".repo/manifests", file)
        if path.is_file():
            paths.update(project.get("path") for project in ET.parse(path).getroot().iter("project"))
    return paths


def resolve(branch, rom, device, output):
    dependencies = json.loads(fetch_required(f"{LINEAGE}/hudson/main/updater/device_deps.json")).get(device, [])
    found = [re.fullmatch(rf"android_device_([^_]+)_{re.escape(device)}", name) for name in dependencies]
    found = [match for match in found if match]
    if device not in build_targets(branch) or len(found) != 1:
        sys.exit(f"LineageOS doesn't build '{device}' from {branch}. ./list-devices.sh shows all devices.")

    manifest = ET.Element("manifest")
    present = main_manifest_paths(rom)
    kernels = {}  # repository: path
    kernel_output = platform = None

    # The same as vendor/lineage/build/tools/roomservice.py does during a build. Doing it here means
    # that the repositories exist before the patches are applied.
    todo = [{"repository": found[0].group(), "target_path": f"device/{found[0].group(1)}/{device}"}]
    seen = set()
    while todo:
        dependency = todo.pop(0)
        if dependency.get("type", "project") == "kernel":
            platform = dependency["version"]
            include = f"manifests/snippets/kernel-{platform}.xml"
            if not Path(rom, ".repo", include).is_file():
                sys.exit(f"{device} needs kernel {platform}, but {include} doesn't exist")
            if include not in seen:
                seen.add(include)
                ET.SubElement(manifest, "include", name=include)
            continue
        repository, path = dependency["repository"], dependency["target_path"]
        if path in seen:
            continue
        seen.add(path)
        if repository.startswith("android_kernel_"):
            kernels[repository] = path
        if repository.startswith("android_device_") and repository.endswith("-kernels"):
            kernel_output = path
        remote = dependency.get("remote", "github")
        if path not in present:
            if remote.startswith("aosp-"):
                attributes = {"path": path, "name": repository, "remote": remote, "clone-depth": "1"}
            else:
                attributes = {"path": path, "name": f"LineageOS/{repository}"}
                if dependency.get("branch", branch) != branch:
                    attributes["revision"] = dependency["branch"]
            ET.SubElement(manifest, "project", attributes)
        if remote == "github":
            revision = dependency.get("branch", branch)
            todo += json.loads(fetch(f"{LINEAGE}/{repository}/{revision}/lineage.dependencies") or "[]")

    # Proprietary files, from a third party. LineageOS itself doesn't publish them.
    blobs = 0
    for project in ET.fromstring(fetch_required(f"{MUPPETS}/{branch}/muppets.xml")).iter("project"):
        # muppets_<device>
        groups = [group.partition("_")[2] for group in re.split(r"[ ,]+", project.get("groups", ""))]
        if device in groups:
            ET.SubElement(manifest, "project", path=project.get("path"), name=project.get("name"), **{"clone-depth": "1"})
            blobs += 1
    if not blobs:
        print(f"Warning: TheMuppets has no proprietary files for {device}", file=sys.stderr)

    wiki = f"{LINEAGE}/lineage_wiki/main/_data/devices/{device}"
    # Before the first download of the ROM there is no local one
    page = wiki_page(rom, device) or fetch(f"{wiki}.yml") or fetch(f"{wiki}_variant1.yml")
    repository, version = wiki_kernel(page)
    kernel = {"KERNEL_VERSION": version or ""}
    source = re.fullmatch(r"android_kernel_([^_]+)_(.+)_manifest", repository or "")
    if source:
        # Its own checkout. The finished kernel is copied into a repository of the device.
        if not kernel_output:
            sys.exit(f"{device} has no repository for its finished kernel")
        kernel |= {"KERNEL_KIND": "workspace", "KERNEL_SOURCE": "/".join(source.groups()),
                   "KERNEL_OUTPUT_REPO": kernel_output}
    elif repository in kernels:
        # The kernel of the manufacturer. Amlogic also has Google's next to it, but only builds its own.
        kernel |= {"KERNEL_KIND": "inline", "KERNEL_COMMON": kernels[repository]}
    elif platform:
        # Google's core kernel, with the parts of the manufacturer next to it
        kernel |= {"KERNEL_KIND": "inline", "KERNEL_VERSION": platform,
                   "KERNEL_COMMON": f"kernel/platform/kernel-{platform}/common"}
    else:
        sys.exit(f"Can't find the kernel of {device}: the wiki says {repository}, its repositories are {list(kernels)}")
    if not kernel["KERNEL_VERSION"]:
        sys.exit(f"The wiki doesn't know the kernel version of {device}")

    ET.indent(manifest)
    Path(f"{output}.xml").write_text(ET.tostring(manifest, encoding="unicode") + "\n")
    Path(f"{output}.sh").write_text("".join(f"{key}={shlex.quote(value)}\n" for key, value in kernel.items()))


def platform_kernel(rom, version):
    """Google's core kernel in the source of the ROM."""
    snippet = ET.parse(Path(rom, f".repo/manifests/snippets/kernel-{version}.xml"))
    return next(p for p in snippet.iter("project") if p.get("name") == "kernel/common")


def describe_kernel(version, project, branch):
    repository = project.get("name")
    # Follow the branch of a tag, like make-source.sh does
    revision = re.sub(r"^refs/tags/(android.*)_r\d+$", r"\1", project.get("revision", branch)).removeprefix("refs/heads/")
    if repository == "kernel/common":
        return version, f"google_{revision}", "https://android.googlesource.com/kernel/common", revision
    name = repository.rpartition("/")[2].removeprefix("android_kernel_")
    if revision != branch:
        name += f"_{revision.replace('/', '_')}"
    return version, name, f"https://github.com/{repository}", revision


def workspace_kernel(branch, manifest, version):
    """The core kernel in the manifest of a kernel with its own checkout."""
    projects = list(ET.fromstring(fetch_required(f"{LINEAGE}/{manifest}/{branch}/default.xml")).iter("project"))
    # Most use Google's, some have their own at the same place
    for key, value in (("name", "kernel/common"), ("path", f"kernel-{version}")):
        for project in projects:
            if project.get(key) == value:
                return project
    sys.exit(f"Can't find the core kernel in {manifest}")


def list_kernels(branch, rom, output):
    """Almost everything is in the local wiki. resolve would need hundreds of downloads for all devices."""
    dependencies = json.loads(fetch_required(f"{LINEAGE}/hudson/main/updater/device_deps.json"))
    found = {(None, emulator_kernel_version())}
    for device in build_targets(branch):
        repository, version = wiki_kernel(wiki_page(rom, device))
        if not version:
            print(f"Warning: the wiki doesn't know the kernel version of {device}", file=sys.stderr)
            continue
        # The same decision as in resolve
        if not (repository or "").endswith("_manifest") and repository not in dependencies.get(device, []):
            repository = None
        found.add((repository, version))

    kernels = set()
    for repository, version in found:
        if not repository:
            project = platform_kernel(rom, version)
        elif repository.endswith("_manifest"):
            project = workspace_kernel(branch, repository, version)
        else:
            project = ET.Element("project", name=f"LineageOS/{repository}")
        kernels.add(describe_kernel(version, project, branch))
    order = sorted(kernels, key=lambda kernel: ([int(part) for part in kernel[0].split(".")], kernel[1]))
    Path(output).write_text("".join("|".join(kernel) + "\n" for kernel in order))


if __name__ == "__main__":
    if len(sys.argv) in (6, 7) and sys.argv[1] == "list":
        list_devices(*sys.argv[2:])
    elif len(sys.argv) == 6 and sys.argv[1] == "resolve":
        resolve(*sys.argv[2:])
    elif len(sys.argv) == 5 and sys.argv[1] == "kernels":
        list_kernels(*sys.argv[2:])
    else:
        sys.exit(__doc__)
