#!/usr/bin/env python3
"""Add a repository to ~/.m2/settings.xml, keeping whatever is already there.

A core extension in .mvn/extensions.xml is resolved before any pom is read, so the
repository holding it has to be named here. Only that route needs this file.

actions/setup-java writes settings.xml too, with credentials in it, so this merges into
what it finds and creates a file only when there is none.
"""

import os
import sys
import xml.etree.ElementTree as ET

PROFILE_ID = "m2ssh"
SETTINGS_NS = "http://maven.apache.org/SETTINGS/1.0.0"

EMPTY = """<?xml version="1.0" encoding="UTF-8"?>
<settings xmlns="{ns}"/>
""".format(ns=SETTINGS_NS)


def namespace(root):
    """The namespace this file already uses, since 1.0.0 and 1.2.0 are both current."""
    if root.tag.startswith("{"):
        return root.tag[1:].split("}", 1)[0]
    return ""


def tag(ns, name):
    return "{%s}%s" % (ns, name) if ns else name


def child(parent, ns, name):
    """The named child, appended when it is not there yet."""
    found = parent.find(tag(ns, name))
    if found is None:
        found = ET.SubElement(parent, tag(ns, name))
    return found


def repository(ns, name, url):
    """A repository element that takes both releases and snapshots."""
    element = ET.Element(tag(ns, name))
    ET.SubElement(element, tag(ns, "id")).text = PROFILE_ID
    ET.SubElement(element, tag(ns, "url")).text = url
    for policy in ("releases", "snapshots"):
        block = ET.SubElement(element, tag(ns, policy))
        ET.SubElement(block, tag(ns, "enabled")).text = "true"
    return element


def main(url, path):
    if os.path.exists(path):
        # ElementTree drops comments and processing instructions unless asked to keep them.
        keep = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True, insert_pis=True))
        tree = ET.parse(path, keep)
        root = tree.getroot()
    else:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        root = ET.fromstring(EMPTY)
        tree = ET.ElementTree(root)

    ns = namespace(root)
    ET.register_namespace("", ns or SETTINGS_NS)

    profiles = child(root, ns, "profiles")
    # Rerunning the action replaces this profile rather than adding a second one.
    for existing in profiles.findall(tag(ns, "profile")):
        name = existing.find(tag(ns, "id"))
        if name is not None and name.text == PROFILE_ID:
            profiles.remove(existing)

    profile = ET.SubElement(profiles, tag(ns, "profile"))
    ET.SubElement(profile, tag(ns, "id")).text = PROFILE_ID
    plugins = ET.SubElement(profile, tag(ns, "pluginRepositories"))
    # A core extension is resolved the way a plugin is. Do not make this repository
    # participate in ordinary project dependency resolution as well.
    plugins.append(repository(ns, "pluginRepository", url))

    active = child(root, ns, "activeProfiles")
    if not [a for a in active.findall(tag(ns, "activeProfile")) if a.text == PROFILE_ID]:
        ET.SubElement(active, tag(ns, "activeProfile")).text = PROFILE_ID

    ET.indent(tree, space="  ")
    tree.write(path, encoding="UTF-8", xml_declaration=True)
    print("Added %s to %s as profile '%s'" % (url, path, PROFILE_ID))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: settings.py URL [SETTINGS_FILE]")
    default = os.path.join(os.path.expanduser("~"), ".m2", "settings.xml")
    main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else default)
