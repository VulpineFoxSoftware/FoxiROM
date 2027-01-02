#!/usr/bin/env python3
"""Fills gaps in the translations of the ROM. Used by update-translation.sh and make-source.sh.

  translations.py sources <translations>                   list the repositories in rules.toml
  translations.py collect <ROM> <translations> <sources>   search translations, write generated/<language>.xml
  translations.py inject <ROM> <translations>              put those into the ROM which it still doesn't have

Which translation is used: own/<language>.xml, then the rules and the steps in rules.toml. Existing ones always win.
"""
import fnmatch
import hashlib
import json
import os
import re
import sys
import tomllib
import xml.etree.ElementTree as ET
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import lru_cache
from xml.sax.saxutils import quoteattr

XLIFF = "urn:oasis:names:tc:xliff:document:1.2"
ET.register_namespace("xliff", XLIFF)
# Folders with the texts of the ROM, and those which are not on a phone
ROOTS = ("external/seedvault", "frameworks/base", "frameworks/libs", "lineage-sdk", "packages")
IGNORED = re.compile(r"/(\.git|.*tests?|testing|samples?|examples?|demo|robotests|Car|TV|TvSettings|car_product)$", re.I)
OUTPUT = "vendor/foxirom/translations"
FILE = "foxirom_translations.xml"
CONFIG = re.compile(r"[a-z]{2,3}(-r[A-Z]{2})?|b\+[a-z]{2,3}(\+[A-Za-z0-9]+)*")
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-#+ 0,(]*\d*(?:\.\d+)?[a-zA-Z%]")


def read_strings(folder, wanted=None):
    """{name: (XML inside of the element, translatable)} of all or the wanted texts in a values folder"""
    texts = {}
    for file in sorted(os.listdir(folder)):
        if not file.endswith(".xml"):
            continue
        try:
            root = ET.parse(os.path.join(folder, file)).getroot()
        except ET.ParseError:
            continue
        for element in root:
            name = element.get("name")
            if element.tag == "string" and (wanted is None or name in wanted):
                # Those with versions for certain products (tablet, TV...) are left alone: all have the same name
                translatable = (element.get("translatable") != "false" and not element.get("product")
                                and not file.startswith("donottranslate") and texts.get(name, ("", True))[1])
                texts[name] = inner_xml(element), translatable
    return texts


def inner_xml(element):
    text = ET.tostring(element, encoding="unicode")
    text = text[text.index(">") + 1:text.rindex("</")] if "</" in text else ""
    return text.replace(f' xmlns:xliff="{XLIFF}"', "").strip()


@lru_cache(maxsize=None)
def plain(text):
    """What the user reads, to compare texts: without the markers for translators, quotes and escapes"""
    text = " ".join(re.sub(r"</?xliff:g[^>]*>", "", text).split())
    if len(text) > 1 and text[0] == text[-1] == '"':
        text = text[1:-1]
    return re.sub(r"\\(['\"@?])", r"\1", text).replace("&amp;", "&").replace("&gt;", ">").strip()


def fits(english, translation):
    """The same placeholders and formatting, otherwise the app could crash"""
    return bool(plain(translation)) and parts(english) == parts(translation)


@lru_cache(maxsize=None)
def parts(text):
    text = plain(text)
    return Counter(PLACEHOLDER.findall(text)), Counter(re.findall(r"<(\w+)", text))


def res_folders(root, starts):
    for start in starts:
        for path, folders, _ in os.walk(os.path.join(root, start)):
            folders[:] = sorted(name for name in folders if not IGNORED.search(f"/{name}"))
            if "values" in folders:
                yield os.path.relpath(path, root)
                folders[:] = []


def read_english(root, folder, names):
    return {name: text for name, (text, translatable) in
            read_strings(os.path.join(root, folder, "values"), names).items()
            if translatable and text and text[0] not in "@?"}


def read_languages(paths, english, names):
    """Some languages of a folder: {name: {language: text}}, and [(name, language, plain text)] of the translations
    which can be used. paths: [(language, values folder)], a later one of the same language wins."""
    texts, usable = defaultdict(dict), []
    for config, path in paths:
        for name, (text, _) in read_strings(path, names).items():
            texts[name][config] = text
    for name, text in english.items():
        for config, translation in texts.get(name, {}).items():
            if plain(translation) != plain(text) and fits(text, translation):
                usable.append((name, config, plain(translation)))
    return dict(texts), usable


class Texts:
    """All texts of the ROM or of another project"""

    def __init__(self, root, folders, more=(), wanted=None):
        folders = list(folders)
        names = {folder: wanted and wanted[folder] for folder in folders}
        self.translations = {folder: defaultdict(dict) for folder in folders}
        self.usable = {folder: [] for folder in folders}
        # Uses all cores. Big apps have more than 100 languages, so they are split.
        with ProcessPoolExecutor() as pool:
            english = [pool.submit(read_english, root, folder, names[folder]) for folder in folders]
            self.english = {folder: job.result() for folder, job in zip(folders, english)}
            jobs = []
            for folder in folders:
                languages = defaultdict(list)
                for base in ("", *more):
                    path = os.path.join(root, base, folder)
                    for values in sorted(os.listdir(path)) if os.path.isdir(path) else ():
                        config = values.removeprefix("values-")
                        if config != values and CONFIG.fullmatch(config):
                            languages[config].append((config, os.path.join(path, values)))
                languages = list(languages.values())
                for start in range(0, len(languages), 16):
                    paths = [path for language in languages[start:start + 16] for path in language]
                    jobs.append((folder, pool.submit(read_languages, paths, self.english[folder], names[folder])))
            for folder, job in jobs:
                texts, usable = job.result()
                for name, languages in texts.items():
                    self.translations[folder][name].update(languages)
                self.usable[folder] += usable

    def index(self):
        """Needed to search in it"""
        self.by_name, self.by_text = (defaultdict(lambda: defaultdict(dict)) for _ in range(2))
        for folder, usable in self.usable.items():
            for name, config, text in usable:
                english = plain(self.english[folder][name])
                origin = self.translations[folder][name][config], f"{folder}:{name}"
                self.by_name[name, english][config].setdefault(text, origin)
                self.by_text[english][config].setdefault(text, origin)
        return self

    def is_missing(self, folder, name, config):
        """Would the user see English? Android also uses other regions of a language, except for Chinese and
        languages with several alphabets."""
        there = self.translations[folder].get(name, {})
        language = re.split(r"[-+]", config.removeprefix("b+"))[0]
        if config in there or language == "en":
            return False
        if language == "zh" or config.startswith("b+"):
            return True
        return language not in there if "-" in config else not any(
            other.startswith(f"{language}-") for other in there)


def overlays(rom):
    """More translations of the same folders. Ours are not in this list."""
    lineage = "vendor/lineage/overlay"
    return ["vendor/crowdin/overlay", *(f"{lineage}/{name}" for name in sorted(os.listdir(os.path.join(rom, lineage))))]


def read_list(folder):
    """{(folder, name, config): (text, English)} of all <language>.xml files in our own format"""
    result = {}
    for file in sorted(os.listdir(folder)) if os.path.isdir(folder) else ():
        config = file.removesuffix(".xml")
        if config == file:
            continue
        if not CONFIG.fullmatch(config):
            sys.exit(f"{folder}/{file}: the name must be a language like fr.xml or pt-rBR.xml")
        try:
            root = ET.parse(os.path.join(folder, file)).getroot()
        except ET.ParseError as error:
            sys.exit(f"{folder}/{file}: {error}")
        for group in root:
            for element in group:
                result[group.get("path"), element.get("name"), config] = inner_xml(element), element.get("english")
    return result


def write_list(folder, entries):
    os.makedirs(folder, exist_ok=True)
    configs = defaultdict(lambda: defaultdict(list))
    for (path, name, config), (text, english, origin) in sorted(entries.items()):
        configs[config][path].append(f"        <!-- {origin.replace('--', '- -')} -->\n"
                                     f"        <string name={quoteattr(name)} english={quoteattr(english)}>{text}</string>\n")
    for config, paths in configs.items():
        content = (f'<?xml version="1.0" encoding="utf-8"?>\n<!-- Made by update-translation.sh, changes get lost. '
                   f'Your own translations belong into own/{config}.xml -->\n<resources xmlns:xliff="{XLIFF}">\n')
        for path, strings in paths.items():
            content += f"    <res path={quoteattr(path)}>\n{''.join(strings)}    </res>\n"
        write(os.path.join(folder, f"{config}.xml"), content + "</resources>\n")
    for file in os.listdir(folder):
        if file.endswith(".xml") and file.removesuffix(".xml") not in configs:
            os.remove(os.path.join(folder, file))


def write(file, content):
    """Leaves files alone which don't change, or Android would build the app again"""
    if os.path.exists(file):
        with open(file, encoding="utf-8") as old:
            if old.read() == content:
                return
    os.makedirs(os.path.dirname(file), exist_ok=True)
    with open(file, "w", encoding="utf-8") as new:
        new.write(content)


def replace(translations, names):
    """Other names inside of the translations. Those which don't contain the old name are left out."""
    for old, new in names.items():
        translations = {config: text.replace(old, new) for config, text in translations.items() if old in text}
    return translations


class Rules:
    def __init__(self, file, rom, sources):
        rules = load_rules(file)
        self.file, self.used = file, Counter()
        self.sources = {"rom": [rom]}
        for name, source in rules.get("sources", {}).items():
            paths = [os.path.join(sources, name, str(number)) for number in range(len(source["urls"]))]
            self.sources[name] = [Texts(path, res_folders(path, [""])).index() for path in paths]
        self.rules, self.steps = rules.get("rule", []), rules.get("step", [])
        for number, rule in enumerate(self.rules, 1):
            if ("text" in rule) == ("name" in rule) or ("from" in rule) == bool(rule.get("skip")):
                sys.exit(f"{file}: rule {number} needs text or name, and from or skip")
            if "replace" in rule and "from" not in rule:
                sys.exit(f"{file}: rule {number} has replace, but no from")
            if "from" in rule:
                rule["found"] = [(text, replace(translations, rule.get("replace", {})), origin)
                                 for text, translations, origin in self.find(rule["from"], number)]
        for number, step in enumerate(self.steps, 1):
            if step.get("source") not in self.sources or step.get("match") not in ("name", "text"):
                sys.exit(f"{file}: step {number} needs a known source, and match = \"name\" or \"text\"")

    def find(self, reference, number):
        """A text by <source>:<folder>:<name>, the folder can be left out: <source>::<name>"""
        source, folder, name = (reference.split(":") + ["", ""])[:3]
        # Some projects also have the English text in languages where nobody has translated it yet
        found = [(texts.english[path][name],
                  {config: text for config, text in texts.translations[path][name].items()
                   if plain(text) != plain(texts.english[path][name])}, f"{source}:{path}:{name}")
                 for texts in self.sources.get(source, ()) for path in texts.english
                 if name in texts.english[path] and folder in ("", path)]
        if len({plain(english) for english, _, _ in found}) != 1:
            sys.exit(f"{self.file}: rule {number}: {reference} " +
                     ("means several texts, add the folder: " + ", ".join(origin for _, _, origin in found)
                      if found else "doesn't exist"))
        return found

    def configs(self):
        return sorted({config for texts in self.sources.values() for text in texts
                       for names in text.translations.values() for name in names.values() for config in name})

    def prepare(self, folder, name, english):
        """What is the same for all languages: the rules for this text, and what the sources have for the steps"""
        rules = [(number, rule) for number, rule in enumerate(self.rules, 1)
                 if (plain(english) == rule["text"] if "text" in rule
                     else fnmatch.fnmatchcase(f"{folder}:{name}", rule["name"]))]
        steps = []
        words = len(re.findall(r"[^\W\d_]{2,}", plain(english)))
        for number, step in enumerate(self.steps, 1):
            if step["match"] == "text" and words < step.get("min_words", 2):
                continue
            found = [index for texts in self.sources[step["source"]] if (
                index := texts.by_text.get(plain(english)) if step["match"] == "text" else
                texts.by_name.get((name, plain(english))))]
            if found:
                steps.append((number, step, found))
        return rules, steps

    def search(self, prepared, english, config):
        """The translation and where it's from, or None"""
        rules, steps = prepared
        for number, rule in rules:
            if "languages" in rule and config not in rule["languages"]:
                continue
            if rule.get("skip"):
                self.used[f"rule {number}"] += 1
                return None
            for _, translations, origin in rule["found"]:
                if config in translations and fits(english, translations[config]):
                    self.used[f"rule {number}"] += 1
                    return translations[config], f"rule {number}, {origin}"
        for number, step, indexes in steps:
            if "languages" in step and config not in step["languages"]:
                continue
            found = {}
            for index in indexes:
                found |= index.get(config, {})
            # Several translations: the text has several meanings, and we don't know which is right
            if len(found) == 1:
                text, origin = next(iter(found.values()))
                if fits(english, text):
                    self.used[f"step {number}"] += 1
                    return text, f"step {number}, {step['source']}:{origin}"
        return None


def collect(rom_path, translations, sources):
    rom = Texts(rom_path, res_folders(rom_path, ROOTS), overlays(rom_path)).index()
    rules = Rules(os.path.join(translations, "rules.toml"), rom, sources)
    own, result = read_list(os.path.join(translations, "own")), {}
    configs = rules.configs()
    for folder, names in rom.english.items():
        # Without any translation it is a tool for developers, or not a part of the ROM
        if not any(rom.translations[folder].values()):
            continue
        for name, english in names.items():
            prepared = rules.prepare(folder, name, english)
            # Nobody has a translation of most texts
            if not any(prepared):
                continue
            for config in configs:
                if (folder, name, config) not in own and rom.is_missing(folder, name, config):
                    found = rules.search(prepared, english, config)
                    if found:
                        result[folder, name, config] = found[0], plain(english), found[1]
    write_list(os.path.join(translations, "generated"), result)
    for number, rule in enumerate(rules.rules, 1):
        print(f"  Rule {number}: {rules.used[f'rule {number}']:6}  {rule.get('text') or rule['name']}")
    for number, step in enumerate(rules.steps, 1):
        print(f"  Step {number}: {rules.used[f'step {number}']:6}  {step['source']}, same {step['match']}")
    print(f"Found {len(result)} translations in {len({config for _, _, config in result})} languages")


def _inject_stamp(rom_path, translations, folders, more, output):
    """Hash of all inputs and outputs of inject(), so unchanged trees skip XML parsing."""
    h = hashlib.sha256()
    st_self = os.stat(__file__)
    h.update(f"self:{st_self.st_mtime_ns}:{st_self.st_size}\n".encode())
    for sub in ("generated", "own"):
        sub_dir = os.path.join(translations, sub)
        entries = sorted(os.listdir(sub_dir)) if os.path.isdir(sub_dir) else ()
        h.update(f"list:{sub}:{','.join(entries)}\n".encode())
        for file in entries:
            if file.endswith(".xml"):
                st = os.stat(os.path.join(sub_dir, file))
                h.update(f"{sub}/{file}:{st.st_mtime_ns}:{st.st_size}\n".encode())
    for folder in folders:
        for base in ("", *more):
            path = os.path.join(rom_path, base, folder)
            if not os.path.isdir(path):
                continue
            for values in sorted(os.listdir(path)):
                if values != "values" and not (values.startswith("values-") and CONFIG.fullmatch(values[7:])):
                    continue
                vdir = os.path.join(path, values)
                if not os.path.isdir(vdir):
                    continue
                for xfile in sorted(os.listdir(vdir)):
                    if xfile.endswith(".xml"):
                        st = os.stat(os.path.join(vdir, xfile))
                        h.update(f"in:{base}/{folder}/{values}/{xfile}:{st.st_mtime_ns}:{st.st_size}\n".encode())
    if os.path.isdir(output):
        for path, dirs, files in os.walk(output):
            dirs.sort()
            for name in sorted(files):
                full = os.path.join(path, name)
                st = os.stat(full)
                rel = os.path.relpath(full, output)
                h.update(f"out:{rel}:{st.st_mtime_ns}:{st.st_size}\n".encode())
    else:
        h.update(b"no-output\n")
    return h.hexdigest()


def inject(rom_path, translations):
    more = overlays(rom_path)
    output = os.path.join(rom_path, OUTPUT)
    stamp_file = os.path.join(os.path.dirname(os.path.abspath(translations)), "build", "translations.stamp")
    try:
        if os.path.isfile(stamp_file):
            with open(stamp_file, encoding="utf-8") as f:
                cached = json.load(f)
            cached_folders = cached.get("folders")
            if isinstance(cached_folders, list) and cached.get("stamp") == _inject_stamp(
                    rom_path, translations, cached_folders, more, output):
                for line in cached.get("lines", ()):
                    print(line)
                return
    except (OSError, ValueError):
        pass
    generated = read_list(os.path.join(translations, "generated"))
    own = read_list(os.path.join(translations, "own"))
    wanted = generated | own
    names = defaultdict(set)
    for folder, name, _ in wanted:
        if os.path.isdir(os.path.join(rom_path, folder, "values")):
            names[folder].add(name)
    sorted_folders = sorted(names)
    rom = Texts(rom_path, sorted_folders, more, names)
    files, outdated, lines = defaultdict(list), 0, []
    for (folder, name, config), (text, english) in sorted(wanted.items()):
        current = rom.english.get(folder, {}).get(name)
        if current is None or not rom.is_missing(folder, name, config):
            continue
        is_own = (folder, name, config) in own
        if english is not None and plain(current) != plain(english):
            outdated += 1
            if is_own:
                msg = f"  Outdated: own/{config}.xml: {name}, the English text is now: {plain(current)}"
                print(msg)
                lines.append(msg)
            continue
        if not fits(current, text) or re.search(r"(?<!\\)'", text) and not text.startswith('"'):
            sys.exit(f"{'own' if is_own else 'generated'}/{config}.xml: {name}: needs the same %s and <b> as the English "
                     "text, and \\' instead of '")
        files[f"{folder}/values-{config}/{FILE}"].append(f"    <string name={quoteattr(name)}>{text}</string>\n")
    for file, strings in files.items():
        write(os.path.join(output, file), f'<?xml version="1.0" encoding="utf-8"?>\n<!-- Made by make-source.sh from '
              f'translations/ -->\n<resources xmlns:xliff="{XLIFF}">\n{"".join(strings)}</resources>\n')
    if os.path.isdir(output):
        for path, _, fnames in os.walk(output, topdown=False):
            for name in fnames:
                if os.path.relpath(os.path.join(path, name), output) not in files:
                    os.remove(os.path.join(path, name))
            if not os.listdir(path):
                os.rmdir(path)
    summary = f"{sum(map(len, files.values()))} translations added" + (
        f", {outdated} are outdated: run ./update-translation.sh" if outdated else "")
    print(summary)
    lines.append(summary)
    try:
        os.makedirs(os.path.dirname(stamp_file), exist_ok=True)
        new_stamp = _inject_stamp(rom_path, translations, sorted_folders, more, output)
        with open(stamp_file, "w", encoding="utf-8") as f:
            json.dump({"stamp": new_stamp, "folders": sorted_folders, "lines": lines}, f)
    except OSError:
        pass


def load_rules(file):
    with open(file, "rb") as config:
        try:
            return tomllib.load(config)
        except tomllib.TOMLDecodeError as error:
            sys.exit(f"{file}: {error}")


def print_sources(translations):
    for name, source in load_rules(os.path.join(translations, "rules.toml")).get("sources", {}).items():
        if name == "rom" or not re.fullmatch(r"[\w-]+", name):
            sys.exit(f"rules.toml: a source can't have the name {name}")
        for number, url in enumerate(source["urls"]):
            print(f"{name}/{number} {url}")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "sources":
        print_sources(sys.argv[2])
    elif len(sys.argv) == 5 and sys.argv[1] == "collect":
        collect(*sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "inject":
        inject(*sys.argv[2:])
    else:
        sys.exit(__doc__)
