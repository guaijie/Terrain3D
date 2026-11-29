#!/usr/bin/env python3
"""Localize Terrain3D class-reference XML into other languages.

Why this exists
---------------
The inspector's property tooltips come from doc/doc_classes/*.xml, which
SConstruct compiles into the binary via GodotCPPDocData. There is no runtime
hook: TranslationServer and .po files do not reach those strings (verified:
tr(description) returns the English text unchanged). So localization has to
happen at build time, by feeding GodotCPPDocData a translated copy of the XML.

What is translated
------------------
Three kinds of description text, all of which appear in the inspector or the
help panel:

    <members>/<member>                      property descriptions
    <constants>/<constant>                  enum value descriptions
    <methods>/<method>/<description>        method descriptions

Keys are namespaced so the three never collide:

    Terrain3DCollision.mode                    member
    Terrain3DCollision.CollisionMode.DISABLED  constant (enum attribute)
    Terrain3DCollision.SOME_LOOSE_CONST        constant (no enum attribute)
    Terrain3DCollision.build()                 method

Staleness tracking
------------------
Each entry records the English it was translated from, so a rebase onto a new
upstream reports translations that now describe behaviour that no longer
exists instead of silently keeping them.

Usage
-----
  python tools/localize_docs.py extract zh_CN
  python tools/localize_docs.py build zh_CN
  python tools/localize_docs.py status zh_CN

  # point at a pristine checkout of the English source, e.g. when the working
  # tree carries uncommitted feature docs that must not be translated:
  python tools/localize_docs.py extract zh_CN --source D:/tmp/upstream_doc_classes
"""

import argparse
import json
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DOC_EN = REPO / "doc" / "doc_classes"
I18N = REPO / "doc" / "i18n"


def norm(text):
    """Flatten whitespace so source comparison ignores reformatting."""
    return " ".join((text or "").split())


def iter_entries(source_dir):
    """Yield (key, element, description, setter) for every translatable item.

    `setter` writes a translated string back into the element.
    """
    for path in sorted(source_dir.glob("*.xml")):
        tree = ET.parse(path)
        root = tree.getroot()
        cls = root.get("name")

        for member in root.findall("./members/member"):
            desc = norm(member.text)
            if not desc:
                continue
            key = cls + "." + member.get("name")

            def set_member(el, value, _m=member):
                _m.text = "\n\t\t\t" + value + "\n\t\t"

            yield key, member, desc, set_member

        for const in root.findall("./constants/constant"):
            desc = norm(const.text)
            if not desc:
                continue
            enum = const.get("enum")
            if enum:
                key = "%s.%s.%s" % (cls, enum, const.get("name"))
            else:
                key = "%s.%s" % (cls, const.get("name"))

            def set_const(el, value, _c=const):
                _c.text = "\n\t\t\t" + value + "\n\t\t"

            yield key, const, desc, set_const

        for method in root.findall("./methods/method"):
            desc_el = method.find("description")
            desc = norm(desc_el.text if desc_el is not None else "")
            if not desc:
                continue
            key = "%s.%s()" % (cls, method.get("name"))

            def set_method(el, value, _m=method):
                target = _m.find("description")
                if target is not None:
                    target.text = "\n\t\t\t" + value + "\n\t\t"

            yield key, method, desc, set_method


def load_entries(json_path):
    """Load members.json, normalising the legacy flat string format."""
    if not json_path.exists():
        return {}
    raw = json.loads(json_path.read_text(encoding="utf-8"))
    entries = {}
    for key, value in raw.items():
        if isinstance(value, str):
            entries[key] = {"source": "", "translation": value}
        else:
            entries[key] = {
                "source": value.get("source", ""),
                "translation": value.get("translation", ""),
            }
    return entries


def save_entries(json_path, entries):
    ordered = {k: entries[k] for k in sorted(entries)}
    with open(json_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(ordered, f, ensure_ascii=False, indent="\t")
        f.write("\n")


def report(entries, english):
    translated = stale = missing = 0
    stale_keys = []
    for key, desc in english.items():
        entry = entries.get(key)
        if entry is None or not entry["translation"].strip():
            missing += 1
            continue
        translated += 1
        if entry["source"] and entry["source"] != desc:
            stale += 1
            stale_keys.append(key)
    return translated, stale, missing, stale_keys


def collect_english(source_dir):
    """Return {key: description} for the given English source directory."""
    english = {}
    for key, _el, desc, _setter in iter_entries(source_dir):
        english[key] = desc
    return english


def extract(locale, source_dir):
    out_dir = I18N / locale
    out_dir.mkdir(parents=True, exist_ok=True)
    json_path = out_dir / "members.json"

    entries = load_entries(json_path)
    english = collect_english(source_dir)

    added = 0
    for key, desc in english.items():
        if key not in entries:
            entries[key] = {"source": desc, "translation": ""}
            added += 1

    for key, entry in entries.items():
        if key in english and not entry["source"]:
            entry["source"] = english[key]

    removed = [k for k in entries if k not in english]
    for key in removed:
        del entries[key]

    save_entries(json_path, entries)

    translated, stale, missing, stale_keys = report(entries, english)
    print("%s: %d keys (%d new, %d removed)" % (json_path, len(entries), added, len(removed)))
    print("  translated %d, missing %d, stale %d" % (translated, missing, stale))
    if stale_keys:
        print("  English changed under these translations - review them:")
        for key in sorted(stale_keys):
            print("    " + key)
    return 0


def status(locale, source_dir):
    json_path = I18N / locale / "members.json"
    if not json_path.exists():
        print("error: %s not found" % json_path)
        return 1
    entries = load_entries(json_path)
    english = collect_english(source_dir)

    translated, stale, missing, stale_keys = report(entries, english)
    print("%s" % json_path)
    print("  total %d, translated %d, missing %d, stale %d"
          % (len(english), translated, missing, stale))
    if stale_keys:
        print("  stale entries:")
        for key in sorted(stale_keys):
            print("    " + key)
    return 0


def build(locale, source_dir):
    out_dir = I18N / locale / "xml"
    json_path = I18N / locale / "members.json"

    if not json_path.exists():
        print("error: %s not found; run 'extract %s' first" % (json_path, locale))
        return 1

    entries = load_entries(json_path)
    out_dir.mkdir(parents=True, exist_ok=True)

    for stale_file in out_dir.glob("*.xml"):
        stale_file.unlink()

    total = translated = stale_used = 0
    for path in sorted(source_dir.glob("*.xml")):
        tree = ET.parse(path)
        root = tree.getroot()
        # Re-walk the same generator, but this time mutate the tree it belongs to.
        for key, element, desc, setter in _iter_for_tree(tree, root):
            total += 1
            entry = entries.get(key)
            if entry is None:
                continue
            value = entry["translation"].strip()
            if not value:
                continue
            if entry["source"] and entry["source"] != desc:
                stale_used += 1
            setter(element, value)
            translated += 1
        tree.write(out_dir / path.name, encoding="utf-8", xml_declaration=True)

    print("%s: %d/%d entries translated" % (out_dir, translated, total))
    if translated < total:
        print("  %d entry/entries fall back to English" % (total - translated))
    if stale_used:
        print("  warning: %d translation(s) are stale; run 'extract %s' to list them"
              % (stale_used, locale))
    return 0


def _iter_for_tree(tree, root):
    """Same yields as iter_entries but for an already-parsed tree."""
    cls = root.get("name")
    for member in root.findall("./members/member"):
        desc = norm(member.text)
        if not desc:
            continue
        key = cls + "." + member.get("name")

        def set_member(el, value, _m=member):
            _m.text = "\n\t\t\t" + value + "\n\t\t"

        yield key, member, desc, set_member

    for const in root.findall("./constants/constant"):
        desc = norm(const.text)
        if not desc:
            continue
        enum = const.get("enum")
        key = ("%s.%s.%s" % (cls, enum, const.get("name"))) if enum \
            else ("%s.%s" % (cls, const.get("name")))

        def set_const(el, value, _c=const):
            _c.text = "\n\t\t\t" + value + "\n\t\t"

        yield key, const, desc, set_const

    for method in root.findall("./methods/method"):
        desc_el = method.find("description")
        desc = norm(desc_el.text if desc_el is not None else "")
        if not desc:
            continue
        key = "%s.%s()" % (cls, method.get("name"))

        def set_method(el, value, _m=method):
            target = _m.find("description")
            if target is not None:
                target.text = "\n\t\t\t" + value + "\n\t\t"

        yield key, method, desc, set_method


def main():
    parser = argparse.ArgumentParser(description="Localize Terrain3D class docs")
    parser.add_argument("action", choices=["extract", "build", "status"])
    parser.add_argument("locale", help="locale directory name, e.g. zh_CN")
    parser.add_argument("--source", default=None,
                        help="English doc_classes directory (default: doc/doc_classes)")
    args = parser.parse_args()

    source_dir = Path(args.source) if args.source else DOC_EN
    if not source_dir.is_dir():
        print("error: %s not found" % source_dir)
        return 1

    if args.action == "extract":
        return extract(args.locale, source_dir)
    if args.action == "status":
        return status(args.locale, source_dir)
    return build(args.locale, source_dir)


if __name__ == "__main__":
    sys.exit(main())