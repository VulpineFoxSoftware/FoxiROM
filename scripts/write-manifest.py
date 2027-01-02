import os
import sys
import xml.etree.ElementTree as ET

merged = ET.Element("manifest")
seen = {}
for file in sys.argv[2:]:
    for element in ET.parse(file).getroot():
        element.tail = None
        key = (element.tag, element.get("path") or element.get("name"))
        content = ET.tostring(element)
        if key not in seen:
            seen[key] = (content, file)
            merged.append(element)
        elif seen[key][0] != content:
            sys.exit(f"{file} and {seen[key][1]} want different versions of {key[1]}. "
                     "Delete the files of the device which you don't need.")

# repo refuses a manifest with the same path twice. LineageOS had that in a list of a kernel once. Then use a copy
# of the list with only the first one, until it's fixed there.
for include in merged.findall("include"):
    name = include.get("name")
    file = os.path.join(sys.argv[1], name)
    projects = list(ET.parse(file).getroot()) if os.path.isfile(file) else []
    first = {}
    for project in projects:
        first.setdefault((project.tag, project.get("path") or project.get("name")), project)
    if len(first) != len(projects):
        for project in projects:
            path = project.get("path") or project.get("name")
            if first[project.tag, path] is not project:
                print(f"{name} has {path} twice, not using {project.get('name')}", file=sys.stderr)
        merged.remove(include)
        merged.extend(first.values())
ET.indent(merged)
print(ET.tostring(merged, encoding="unicode"))
